import Darwin
import Foundation
import Network

public struct DiagnosticsService: Sendable {
    /// A caller can supply an isolated local HTTP proxy for the requested node.
    public typealias NodeProxy = @Sendable (ProxyProfile) async throws -> UInt16

    private let nodeProxy: NodeProxy?
    private let ipInfoURL: URL
    private let traceURL: URL
    private let bandwidthURL: URL

    public init(nodeProxy: NodeProxy? = nil,
                ipInfoURL: URL = URL(string: "https://ipwho.is/")!,
                traceURL: URL = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!,
                bandwidthURL: URL = URL(string: "https://speed.cloudflare.com/__down")!) {
        self.nodeProxy = nodeProxy
        self.ipInfoURL = ipInfoURL
        self.traceURL = traceURL
        self.bandwidthURL = bandwidthURL
    }

    public func testNodeLatency(profile: ProxyProfile, delayTestURL: URL = DelayTestPreset.gstatic.url!,
                                timeout: TimeInterval = 8) async -> NodeLatencyResult {
        let start = ContinuousClock.now
        do {
            let profile = try profile.normalized()
            if ["http", "https", "socks", "socks5"].contains(profile.protocolName) || nodeProxy != nil {
                let config = try await configuration(for: profile, timeout: timeout)
                let response = try await fetch(delayTestURL, configuration: config, limit: .prefix(4096))
                guard response.response.statusCode == 204 else {
                    return NodeLatencyResult(profileID: profile.id, latencyMS: elapsedMS(start),
                                             error: "预期 HTTP 204，实际收到 HTTP \(response.response.statusCode)")
                }
                return NodeLatencyResult(profileID: profile.id, latencyMS: elapsedMS(start), error: nil)
            }
            guard !["hysteria2", "hy2", "tuic", "wireguard"].contains(profile.protocolName) else {
                throw FlyxMeshError.unavailable("This node needs a sing-box runtime for latency testing")
            }
            try await EndpointLatencyProbe(profile: profile).run(timeout: timeout)
            return NodeLatencyResult(profileID: profile.id, latencyMS: elapsedMS(start),
                                     error: "仅验证 TCP/TLS 可达性，HTTP 204 检测需要 sing-box。")
        } catch {
            return NodeLatencyResult(profileID: profile.id, latencyMS: nil, error: diagnosticError(error))
        }
    }

    public func probeSite(target: SiteTarget, viaLocalProxyPort port: UInt16? = nil,
                          ruleEngine: RuleEngine? = nil, activeNodeName: String? = nil) async -> SiteProbeResult {
        await probe(target, configuration: configuration(proxyPort: port, timeout: 8),
                    route: port == nil ? RouteDecision(action: .direct, matchedRuleDescription: "Direct probe", layer: .mode) :
                        target.url.host.flatMap { ruleEngine?.evaluate(host: $0) }, nodeName: activeNodeName)
    }

    public func traceDomain(_ rawInput: String, config: AppConfig, localProxyPort: UInt16?,
                            liveMembers: [String: String]) async -> DomainTraceResult {
        let start = ContinuousClock.now
        guard let (domain, url) = Self.traceURL(rawInput) else {
            var result = DomainTraceResult(domain: "", url: nil, engine: config.engine, mode: config.mode)
            result.dns = .init(status: .failed, message: "请输入有效的域名或 HTTP(S) 地址")
            result.failedStage = .dns
            result.totalMS = elapsedMS(start)
            return result
        }
        var result = DomainTraceResult(domain: domain, url: url, engine: config.engine, mode: config.mode)
        let dnsStart = ContinuousClock.now
        let addresses = await SystemDNS.lookup(domain, timeout: .milliseconds(1500), limit: 4)
        if Task.isCancelled {
            result.dns = .init(status: .skipped, message: "诊断已取消")
            result.failedStage = .dns
            return result
        }
        result.dns = .init(status: .ok, addresses: addresses ?? [], latencyMS: elapsedMS(dnsStart))
        if config.mode == .direct, addresses?.isEmpty != false {
            result.dns.status = .failed
            result.dns.message = addresses == nil ? "DNS 解析超时" : "DNS 未返回 IP 地址"
            result.failedStage = .dns
        } else {
            if config.mode != .direct, !(addresses ?? []).contains(where: Self.isPublicAddress) {
                result.dns.status = .warning
                result.dns.message = "本地未返回公网 IP，代理模式下交由节点/内核解析"
            }
            let decision = RuleEngine(config: config).evaluate(host: domain, resolvedAddresses: addresses ?? [])
            let estimated = config.engine != .https && config.mode != .direct
            result.rule = .init(status: estimated ? .warning : decision.action == .reject ? .failed : .ok,
                                label: decision.matchedRuleDescription, layer: decision.layer, action: decision.action,
                                target: decision.target, estimated: estimated)
            if decision.action == .reject && !estimated {
                result.failedStage = .rule
                result.handshake.message = "规则已拦截"
            } else {
                result.route = Self.traceRoute(decision, config: config, liveMembers: liveMembers)
                let terminal = result.route.exitNode == nil ? result.route.chain.last.map(feedAction) ?? decision.action : .proxy
                let useTunnel = config.mode != .direct && decision.layer != .protection
                if !estimated && result.route.status == .failed {
                    result.failedStage = .route
                } else if !estimated && terminal == .reject {
                    result.route.status = .failed
                    result.route.message = "策略链选择了拒绝出口"
                    result.failedStage = .route
                } else if useTunnel && localProxyPort == nil {
                    result.route.status = .failed
                    result.route.message = "代理未连接，无法验证此分流路径"
                    result.failedStage = .route
                } else {
                    if estimated {
                        result.route.status = .warning
                        if result.route.message == nil { result.route.message = "出口按配置和可用策略组状态推算" }
                    }
                    result.handshake = await traceHandshake(url, proxyPort: useTunnel ? localProxyPort : nil)
                    if result.handshake.status == .failed { result.failedStage = .handshake }
                }
            }
        }
        result.totalMS = elapsedMS(start)
        return result
    }

    private static func traceURL(_ rawInput: String) -> (String, URL)? {
        let input = rawInput.trimmed
        guard !input.isEmpty, !input.contains("\\") else { return nil }
        let address = !input.contains("://") && IPAddress(input)?.bytes.count == 16 ? "[\(input)]" : input
        let rawURL = address.contains("://") ? address : "https://\(address)"
        guard var parts = URLComponents(string: rawURL), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), parts.user == nil, parts.password == nil,
              parts.port.map(validPort) ?? true, let host = parts.url?.host else { return nil }
        let domain = canonicalHost(host)
        guard validHost(domain) else { return nil }
        parts.host = IPAddress(domain)?.bytes.count == 16 ? "[\(domain)]" : domain
        parts.fragment = nil
        return parts.url.map { (domain, $0) }
    }

    private static let nonPublicNetworks = [
        "0.0.0.0/8", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24",
        "203.0.113.0/24", "224.0.0.0/3", "100::/64", "2001:db8::/32", "ff00::/8"
    ].compactMap(IPPrefix.init)

    private static func isPublicAddress(_ input: String) -> Bool {
        guard let address = IPAddress(input)?.unmapped else { return false }
        return !RuleEngine.isPrivate(address) && !nonPublicNetworks.contains { $0.contains(address) }
    }

    static func traceRoute(_ decision: RouteDecision, config: AppConfig,
                           liveMembers: [String: String]) -> DomainTraceResult.Route {
        if decision.action == .direct {
            return .init(status: .ok, chain: ["DIRECT"])
        }
        if decision.action == .reject {
            return .init(status: .warning, chain: ["REJECT"])
        }
        let groups = config.activeFeed.map { config.groups(for: config.engine, feed: $0) } ?? []
        let nodes = config.activeProfiles
        guard var name = decision.target ?? config.activeProfile?.name else {
            return .init(status: .warning, message: "没有可用的出口节点")
        }
        var route = DomainTraceResult.Route(status: .ok)
        var visited = Set<String>()
        while let group = groups.first(where: { $0.name == name }) {
            route.chain.append(name)
            guard visited.insert(name).inserted else {
                route.status = .failed
                route.message = "策略组存在循环引用"
                return route
            }
            let live = liveMembers[name].flatMap { config.validLiveMember($0, in: group) ? $0 : nil }
            guard let member = (group.type == .direct ? "DIRECT" : nil)
                ?? live ?? config.selectedMember(in: group) ?? group.members.first else {
                route.status = .warning
                route.message = "策略组没有可用成员"
                return route
            }
            if live == nil, config.selectedMember(in: group) == nil {
                route.status = .warning
                route.message = "尚未读取自动策略的实时出口，按订阅顺序显示"
            }
            if name == "DIRECT", member == name { return route }
            name = member
        }
        route.chain.append(name)
        if let node = (config.activeProfile?.name == name ? config.activeProfile : nil) ?? nodes.first(where: { $0.name == name }) {
            route.exitNode = node.name
            route.exitProtocol = node.protocolName
        } else if !NodeExclusionMatcher.builtins.contains(name.uppercased()) {
            route.status = .warning
            route.message = "当前出口不在订阅节点列表中"
        }
        return route
    }

    private func traceHandshake(_ url: URL, proxyPort: UInt16?) async -> DomainTraceResult.Handshake {
        let start = ContinuousClock.now
        do {
            let response = try await fetch(url, configuration: configuration(proxyPort: proxyPort, timeout: 8),
                                           limit: .headers)
            let status = response.response.statusCode
            let failure = status == 407 || status >= 500
            return .init(status: failure ? .failed : .ok, latencyMS: elapsedMS(start), httpStatus: status,
                         viaLocalProxy: proxyPort != nil, message: failure ? "HTTP 响应异常" : nil)
        } catch {
            return .init(status: .failed, latencyMS: elapsedMS(start), viaLocalProxy: proxyPort != nil,
                         message: Self.traceHandshakeError(error))
        }
    }

    private static func traceHandshakeError(_ error: Error) -> String {
        if error is CancellationError { return "诊断已取消" }
        switch (error as? URLError)?.code {
        case .timedOut: return "超时"
        case .cannotConnectToHost: return "连接被拒绝"
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired: return "TLS 握手失败"
        case .cannotFindHost, .dnsLookupFailed: return "无法解析目标域名"
        case .cancelled: return "诊断已取消"
        default: return "连接失败"
        }
    }

    public func checkExitInfo(viaLocalProxyPort port: UInt16? = nil) async throws -> ExitInfo {
        try await exitInfo(configuration(proxyPort: port, timeout: 8))
    }

    public func runBandwidthTest(profile: ProxyProfile, localProxyPort: UInt16? = nil, maxBytes: Int = 8 << 20,
                                 maxSeconds: TimeInterval = 15,
                                 onProgress: @escaping @Sendable (BandwidthTestResult) -> Void = { _ in }) async throws -> BandwidthTestResult {
        guard maxBytes > 0, maxSeconds.isFinite, maxSeconds > 0 else {
            throw FlyxMeshError.invalid("Bandwidth test requires positive byte and time limits")
        }
        let config: URLSessionConfiguration
        if let localProxyPort {
            config = configuration(proxyPort: localProxyPort, timeout: maxSeconds)
        } else {
            config = try await configuration(for: profile, timeout: maxSeconds)
        }
        guard var url = URLComponents(url: bandwidthURL, resolvingAgainstBaseURL: false) else {
            throw FlyxMeshError.invalid("Invalid bandwidth endpoint")
        }
        url.queryItems = (url.queryItems ?? []).filter { $0.name != "bytes" } + [URLQueryItem(name: "bytes", value: String(maxBytes))]
        guard let endpoint = url.url else { throw FlyxMeshError.invalid("Invalid bandwidth endpoint") }

        let start = ContinuousClock.now
        let result = try await fetch(endpoint, configuration: config, limit: .measure(maxBytes), progress: { bytes in
            onProgress(BandwidthTestResult(bytes: Int64(bytes), seconds: elapsedSeconds(start)))
        })
        try Task.checkCancellation()
        guard result.bytes > 0 else { throw FlyxMeshError.invalid("Bandwidth endpoint returned an empty body") }
        return BandwidthTestResult(bytes: Int64(result.bytes), seconds: elapsedSeconds(start))
    }

    public func runNodeMatrix(profiles: [ProxyProfile], onUpdate: @escaping @Sendable (NodeMatrixRow) -> Void = { _ in }) async -> [NodeMatrixRow] {
        await withTaskGroup(of: (Int, NodeMatrixRow).self) { group in
            for (index, profile) in profiles.prefix(NodeMatrixRow.limit).enumerated() {
                group.addTask { (index, await matrixRow(profile)) }
            }
            var results: [(Int, NodeMatrixRow)] = []
            for await result in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                results.append(result)
                onUpdate(result.1)
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func matrixRow(_ profile: ProxyProfile) async -> NodeMatrixRow {
        do {
            let config = try await configuration(for: profile, timeout: 8)
            async let exit = try? exitInfo(config)
            let targets = SiteTarget.comparison
            let route = RouteDecision(action: .proxy, matchedRuleDescription: "Selected node", layer: .mode)
            var results: [SiteProbeResult] = []
            for target in targets {
                if Task.isCancelled { break }
                results.append(await probe(target, configuration: config, route: route, nodeName: profile.name))
            }
            return await NodeMatrixRow(profileID: profile.id, nodeName: profile.name, exit: exit, results: results, error: nil)
        } catch {
            return NodeMatrixRow(profileID: profile.id, nodeName: profile.name, exit: nil, results: [], error: diagnosticError(error))
        }
    }

    private func probe(_ target: SiteTarget, configuration: URLSessionConfiguration,
                       route: RouteDecision?, nodeName: String?) async -> SiteProbeResult {
        let start = ContinuousClock.now
        let exitNode = route?.action == .proxy ? nodeName : nil
        do {
            let result = try await fetch(target.url, configuration: configuration, limit: .prefix(64 * 1024))
            let status = result.response.statusCode
            let (state, reason) = classify(target: target, response: result.response, body: result.body)
            return SiteProbeResult(target: target, state: state, statusCode: status, latencyMS: elapsedMS(start),
                                   reason: reason, route: route, exitNode: exitNode)
        } catch {
            let timeout = (error as? URLError)?.code == .timedOut
            let state: SiteProbeState = route?.action == .reject ? .blocked : timeout ? .timeout : .error
            return SiteProbeResult(target: target, state: state, statusCode: nil, latencyMS: elapsedMS(start),
                                   reason: diagnosticError(error), route: route, exitNode: exitNode)
        }
    }

    private func classify(target: SiteTarget, response: HTTPURLResponse, body: Data) -> (SiteProbeState, String) {
        let code = response.statusCode
        let redirect = (300..<400).contains(code)
            ? response.value(forHTTPHeaderField: "Location").flatMap { URLComponents(string: $0) }
            : nil
        let path = redirect?.path.lowercased() ?? ""
        let location = path + "?" + (redirect?.query?.lowercased() ?? "")
        let text = String(decoding: body, as: UTF8.self).lowercased()
        let regionMarkers = ["unsupported_country", "country_not_supported", "region_not_supported", "unsupported_region",
                             "unsupported region", "not available in your country", "not available in your region", "geo-block"]
        if code == 407 { return (.blocked, "代理要求身份验证") }
        if code == 451 || regionMarkers.contains(where: { location.contains($0) || text.contains($0) }) ||
            ["gemini", "claude", "netflix", "disney"].contains(target.id) &&
            ["unavailable", "unsupported", "/faq", "not available"].contains(where: location.contains) {
            return (.blocked, "当前地区访问受限")
        }
        let mitigation = response.value(forHTTPHeaderField: "cf-mitigated")?.split(separator: ";").first
        if mitigation?.trimmingCharacters(in: .whitespaces).lowercased() == "challenge" ||
            (code == 403 || code == 503) && text.contains("just a moment") {
            return (.challenge, "站点要求完成 Cloudflare 验证")
        }
        if code == 429 { return (.blocked, "请求过于频繁，请稍后重试") }
        if target.id == "openai", code == 401 { return (.ok, "API 可达，访问需要登录凭据") }
        if target.id == "netflix", code == 404 { return (.blocked, "当前地区无法访问测试影片") }
        if (400..<500).contains(code) || ["blocked", "unsupported", "unavailable"].contains(where: location.contains) {
            return (.blocked, "站点限制访问")
        }
        if ["google", "youtube"].contains(target.id), ![200, 204].contains(code) {
            return code < 400 ? (.blocked, "连通检测返回了非预期响应") : (.error, "HTTP \(code)")
        }
        if (300..<400).contains(code), ["netflix", "disney"].contains(target.id) {
            let domain = target.id == "netflix" ? "netflix.com" : "disneyplus.com"
            let host = redirect?.host?.lowercased() ?? ""
            guard let redirect, redirect.scheme == nil || redirect.scheme?.lowercased() == "https",
                  host.isEmpty || host == domain || host.hasSuffix("." + domain),
                  target.id != "netflix" || path.contains("/title/") || path.contains("/watch/") else {
                return (.blocked, "站点跳转到了其他页面")
            }
        }
        if (200..<400).contains(code) { return (.ok, "站点可达") }
        return (.error, "HTTP \(code)")
    }

    private func exitInfo(_ config: URLSessionConfiguration) async throws -> ExitInfo {
        do {
            let result = try await fetch(ipInfoURL, configuration: config, limit: .reject(32 * 1024))
            if result.response.statusCode == 200 {
                let fields = try jsonObject(result.body)
                if fields["success"] as? Bool != false, let ip = fields["ip"] as? String, IPAddress(ip) != nil {
                    let connection = fields["connection"] as? [String: Any] ?? [:]
                    let asn = (connection["asn"] as? Int).map { "AS\($0)" } ?? connection["asn"] as? String ?? ""
                    let region = (fields["region"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fields["country"] as? String ?? ""
                    return ExitInfo(ip: ip, region: region, city: fields["city"] as? String ?? "",
                                    isp: connection["isp"] as? String ?? "", asn: asn,
                                    country: fields["country"] as? String, countryCode: fields["country_code"] as? String)
                }
            }
        } catch {
            try Task.checkCancellation()
        }
        let trace = try await fetch(traceURL, configuration: config, limit: .reject(32 * 1024))
        guard trace.response.statusCode == 200 else { throw FlyxMeshError.httpStatus(trace.response.statusCode) }
        var fields: [String: String] = [:]
        for line in String(decoding: trace.body, as: UTF8.self).components(separatedBy: .newlines) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { fields[String(parts[0])] = String(parts[1]).trimmed }
        }
        guard let ip = fields["ip"], IPAddress(ip) != nil else {
            throw FlyxMeshError.invalid("Exit service did not report an IP")
        }
        return ExitInfo(ip: ip, region: fields["loc"] ?? "", countryCode: fields["loc"])
    }

    private func configuration(proxyPort: UInt16? = nil, timeout: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        let deadline = timeout.isFinite && timeout > 0 ? timeout : 8
        config.timeoutIntervalForRequest = deadline
        config.timeoutIntervalForResource = deadline
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        config.proxyConfigurations = []
        if let proxyPort, let port = NWEndpoint.Port(rawValue: proxyPort) {
            var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port), tlsOptions: nil)
            proxy.allowFailover = false
            config.proxyConfigurations = [proxy]
        }
        return config
    }

    private func configuration(for input: ProxyProfile, timeout: TimeInterval) async throws -> URLSessionConfiguration {
        let profile = try input.normalized()
        let type = profile.protocolName
        if let nodeProxy {
            return configuration(proxyPort: try await nodeProxy(profile), timeout: timeout)
        }
        guard FailoverPlan.directlyTestable(profile) else {
            throw FlyxMeshError.unavailable("此节点需要通过对应的代理内核检测。")
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(profile.port)) else {
            throw FlyxMeshError.invalid("Invalid proxy port")
        }
        let host = profile.upstreamIP.isEmpty ? profile.host : profile.upstreamIP
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
        var proxy = type.hasPrefix("socks") ? ProxyConfiguration(socksv5Proxy: endpoint) :
            ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: type == "https" ? proxyTLSOptions(profile) : nil)
        proxy.allowFailover = false
        if !profile.username.isEmpty { proxy.applyCredential(username: profile.username, password: profile.password) }
        let config = configuration(timeout: timeout)
        config.proxyConfigurations = [proxy]
        return config
    }

    private func fetch(_ url: URL, configuration: URLSessionConfiguration, limit: StreamingHTTP.Limit,
                       progress: (@Sendable (Int) -> Void)? = nil) async throws -> StreamingHTTP.Response {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host != nil, url.user == nil, url.password == nil else {
            throw FlyxMeshError.invalid("请使用 HTTP 或 HTTPS 检测地址")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: configuration.timeoutIntervalForRequest)
        request.setValue("FlyxMesh/1", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return try await StreamingHTTP(limit: limit, progress: progress).run(request, configuration: configuration)
    }

    private func diagnosticError(_ error: Error) -> String {
        if error is CancellationError { return "已取消" }
        if let urlError = error as? URLError {
            return LogStore.redact("\(urlError.localizedDescription) (\(urlError.code.rawValue))")
        }
        if let error = error as? FlyxMeshError { return error.localizedDescription }
        return "网络请求失败"
    }
}

enum SystemDNS {
    private static let queue = DispatchQueue(label: "io.flyxmesh.diagnostics.dns", qos: .userInitiated, attributes: .concurrent)

    static func lookup(_ host: String, timeout: DispatchTimeInterval, limit: Int) async -> [String]? {
        let (stream, continuation) = AsyncStream<[String]?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        queue.async {
            continuation.yield(addresses(for: host, limit: limit))
            continuation.finish()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            continuation.yield(nil)
            continuation.finish()
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next() ?? nil
    }

    static func addresses(for host: String, limit: Int = .max) -> [String] {
        if let address = IPAddress(host) { return [address.unmapped.description] }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &head) == 0, let head else { return [] }
        defer { freeaddrinfo(head) }
        var current: UnsafeMutablePointer<addrinfo>? = head
        var seen = Set<String>()
        var result: [String] = []
        while let entry = current?.pointee, result.count < limit {
            var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(entry.ai_addr, entry.ai_addrlen, &numeric, socklen_t(numeric.count), nil, 0, NI_NUMERICHOST) == 0 {
                let host = String(cString: numeric)
                let address = IPAddress(host)?.unmapped.description ?? host
                if seen.insert(address).inserted { result.append(address) }
            }
            current = entry.ai_next
        }
        return result
    }
}

private func elapsedSeconds(_ start: ContinuousClock.Instant) -> Double {
    let interval = start.duration(to: .now).components
    return Double(interval.seconds) + Double(interval.attoseconds) / 1e18
}

private func elapsedMS(_ start: ContinuousClock.Instant) -> Int { max(1, Int((elapsedSeconds(start) * 1000).rounded())) }

private final class EndpointLatencyProbe: @unchecked Sendable {
    private let profile: ProxyProfile
    private let queue = DispatchQueue(label: "io.flyxmesh.endpoint-probe")
    private var connection: NWConnection?
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false
    private var deadline: DispatchWorkItem?

    init(profile: ProxyProfile) { self.profile = profile }

    func run(timeout: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    guard !cancelled, let port = NWEndpoint.Port(rawValue: UInt16(profile.port)) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    let out = profile.outboundJSON.flatMap { try? jsonObject($0) }
                    let tls = out?["tls"] as? [String: Any]
                    let requiresTLS = tls?["enabled"] as? Bool == true && tls?["reality"] == nil
                    let host = profile.upstreamIP.isEmpty ? profile.host : profile.upstreamIP
                    let connection = NWConnection(host: NWEndpoint.Host(host), port: port,
                                                  using: requiresTLS ? NWParameters(tls: proxyTLSOptions(profile)) : .tcp)
                    self.connection = connection
                    connection.stateUpdateHandler = { [weak self] state in
                        switch state {
                        case .ready: self?.finish(.success(()))
                        case let .failed(error): self?.finish(.failure(error))
                        default: break
                        }
                    }
                    let deadline = DispatchWorkItem { [weak self] in self?.finish(.failure(URLError(.timedOut))) }
                    self.deadline = deadline
                    queue.asyncAfter(deadline: .now() + (timeout.isFinite && timeout > 0 ? timeout : 8), execute: deadline)
                    connection.start(queue: queue)
                }
            }
        } onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        deadline?.cancel()
        deadline = nil
        connection?.cancel()
        connection = nil
        continuation?.resume(with: result)
        continuation = nil
    }
}
