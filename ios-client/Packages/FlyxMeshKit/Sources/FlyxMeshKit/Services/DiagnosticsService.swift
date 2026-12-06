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
                                             error: "Expected HTTP 204, received \(response.response.statusCode)")
                }
                return NodeLatencyResult(profileID: profile.id, latencyMS: elapsedMS(start), error: nil)
            }
            guard !["hysteria2", "hy2", "tuic", "wireguard"].contains(profile.protocolName) else {
                throw FlyxMeshError.unavailable("This node needs a sing-box runtime for latency testing")
            }
            try await EndpointLatencyProbe(profile: profile).run(timeout: timeout)
            return NodeLatencyResult(profileID: profile.id, latencyMS: elapsedMS(start),
                                     error: "TCP/TLS reachability only. An HTTP 204 check requires sing-box.")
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
            for (index, profile) in profiles.prefix(8).enumerated() {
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
            let targets = SiteTarget.presets.filter { ["google", "chatgpt", "gemini", "claude", "netflix"].contains($0.id) }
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
        let location = response.value(forHTTPHeaderField: "Location")?.lowercased() ?? ""
        let text = String(decoding: body, as: UTF8.self).lowercased()
        let regionMarkers = ["unsupported_country", "country_not_supported", "region_not_supported", "unsupported_region",
                             "unsupported region", "not available in your country", "not available in your region"]
        if regionMarkers.contains(where: (location + text).contains) ||
            ["gemini", "claude", "netflix", "disney"].contains(target.id) &&
            ["unavailable", "unsupported", "/faq", "not%20available", "geo-block"].contains(where: location.contains) {
            return (.blocked, "Region restricted")
        }
        if response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge" ||
            (code == 403 || code == 503) && text.contains("just a moment") {
            return (.challenge, "Cloudflare challenge")
        }
        if target.id == "openai", code == 401 { return (.ok, "API reachable and requires authentication") }
        if target.id == "netflix", code == 404 { return (.blocked, "Test title unavailable in this region") }
        if (400..<500).contains(code) || location.contains("blocked") || location.contains("unsupported") {
            return (.blocked, "Access restricted (HTTP \(code))")
        }
        if ["google", "youtube"].contains(target.id), ![200, 204].contains(code) {
            return code < 400 ? (.blocked, "Unexpected connectivity-check response") : (.error, "HTTP \(code)")
        }
        if target.id == "netflix", (300..<400).contains(code),
           !location.contains("/title/"), !location.contains("/watch/") {
            return (.blocked, "Unexpected Netflix redirect")
        }
        if (200..<400).contains(code) { return (.ok, "Reachable") }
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
        guard ["http", "https", "socks", "socks5"].contains(type) else {
            guard let nodeProxy else { throw FlyxMeshError.unavailable("This node requires a sing-box runtime") }
            return configuration(proxyPort: try await nodeProxy(profile), timeout: timeout)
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
            throw FlyxMeshError.invalid("Expected an HTTP(S) diagnostic URL")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: configuration.timeoutIntervalForRequest)
        request.setValue("FlyxMesh/1", forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return try await StreamingHTTP(limit: limit, progress: progress).run(request, configuration: configuration)
    }

    private func diagnosticError(_ error: Error) -> String {
        if error is CancellationError { return "Cancelled" }
        if let urlError = error as? URLError {
            return LogStore.redact("\(urlError.localizedDescription) (\(urlError.code.rawValue))")
        }
        if let error = error as? FlyxMeshError { return error.localizedDescription }
        return "Network request failed"
    }
}

private func elapsedSeconds(_ start: ContinuousClock.Instant) -> Double {
    let interval = start.duration(to: .now).components
    return Double(interval.seconds) + Double(interval.attoseconds) / 1e18
}

private func elapsedMS(_ start: ContinuousClock.Instant) -> Int { Int((elapsedSeconds(start) * 1000).rounded()) }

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
