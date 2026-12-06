import FlyxMeshKit
import Foundation
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let runtime = PacketTunnelRuntime()

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        Task { [runtime, weak self] in
            await runtime.enqueue { [runtime, weak self] in
                guard let self else { completionHandler(CancellationError()); return }
                do {
                    try await runtime.start(provider: self)
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        Task {
            await runtime.enqueue { [runtime] in
                await runtime.stop(reason: reason.rawValue)
                completionHandler()
            }
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        Task {
            await runtime.enqueue { [runtime] in
                completionHandler?(await runtime.handle(messageData))
            }
        }
    }

    #if canImport(Libbox)
    func requestCoreReload() {
        Task {
            await runtime.enqueue { [runtime] in await runtime.reloadFromCore() }
        }
    }
    #endif
}

private actor PacketTunnelRuntime {
    private weak var provider: PacketTunnelProvider?
    private var shared: SharedStore?
    private var config = AppConfig()
    private var snapshot = TunnelSnapshot()
    private let logs = LogStore()
    private var proxy: LocalHTTPSProxyServer?
    private var core: (any TunnelCoreRuntime)?
    private var clash: ClashTelemetry?
    private var connections: [ConnectionRecord] = []
    private var userNodeBeforeFailover: String?
    private var healthTask: Task<Void, Never>?
    private var samplingTask: Task<Void, Never>?
    private var queued: Task<Void, Never>?

    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        let previous = queued
        queued = Task {
            await previous?.value
            await operation()
        }
    }

    func start(provider: PacketTunnelProvider) async throws {
        self.provider = provider
        do {
            guard SharedStore.resolvedAppGroup() != nil else {
                throw FlyxMeshError.unavailable("隧道扩展无法访问 FlyxMesh App Group。")
            }
            let shared = try SharedStore()
            self.shared = shared
            config = try shared.loadConfig()
            userNodeBeforeFailover = nil
            snapshot = TunnelSnapshot(state: .starting, engine: config.engine, mode: config.mode)
            persist()
            try await activate(config)
            snapshot.startedAt = Date()
            snapshot.state = .running
            persist()
            logs.log(.info, "隧道已连接 · \(config.engine.rawValue)")
            startMonitoring()
        } catch {
            await deactivate()
            snapshot.state = .failed
            snapshot.lastError = LogStore.redact(error.localizedDescription)
            persist()
            logs.log(.error, "隧道启动失败 · \(error.localizedDescription)")
            throw error
        }
    }

    func stop(reason: Int) async {
        samplingTask?.cancel()
        healthTask?.cancel()
        samplingTask = nil
        healthTask = nil
        snapshot.state = .stopping
        persist()
        await deactivate()
        snapshot.state = .stopped
        persist()
        logs.log(.info, "隧道已停止 · \(reason)")
    }

    func handle(_ data: Data) async -> Data? {
        guard let request = try? TunnelIPC.Request.decode(data) else { return nil }
        var response = TunnelIPC.Response(id: request.id)
        do {
            switch request.command {
            case .status: break
            case .recentConnections:
                response.connections = Array(connections.prefix(min(request.limit ?? 80, 100)))
            case .logs:
                response.logs = Array(logs.entries.suffix(min(request.limit ?? 100, 150)))
            case .reloadConfig, .switchNode, .setMode:
                guard let shared, snapshot.state == .running else {
                    throw FlyxMeshError.unavailable("隧道尚未连接。")
                }
                var next = try shared.loadConfig()
                if request.command != .switchNode, next.active == userNodeBeforeFailover, next.engine == config.engine,
                   next.selectedGroup == nil, let chosen = next.profiles.first(where: { $0.id == config.active }) {
                    next.active = chosen.id
                    next.activeFeedID = chosen.feed.isEmpty ? nil : chosen.feed
                } else {
                    userNodeBeforeFailover = nil
                }
                switch request.command {
                case .switchNode:
                    guard let node = next.profiles.first(where: { $0.id == request.nodeID }) else {
                        throw FlyxMeshError.invalid("节点已不存在。")
                    }
                    next.active = node.id
                    next.activeFeedID = node.feed.isEmpty ? nil : node.feed
                    next.selectedGroup = nil
                case .setMode:
                    if let mode = request.mode { next.mode = mode }
                default: break
                }
                try await apply(next)
            }
        } catch {
            response.error = LogStore.redact(error.localizedDescription)
            logs.log(.warning, "隧道配置更新失败 · \(error.localizedDescription)")
        }
        response.snapshot = snapshot
        return try? response.encoded()
    }

    #if canImport(Libbox)
    func reloadFromCore() async {
        guard let shared, snapshot.state == .running else { return }
        do { try await apply(shared.loadConfig()) }
        catch { logs.log(.warning, "sing-box 重载失败 · \(error.localizedDescription)") }
    }
    #endif

    private func apply(_ next: AppConfig) async throws {
        let previous = config
        if next.engine != previous.engine {
            snapshot.state = .starting
            persist()
            await deactivate()
            do {
                try await activate(next)
                snapshot.totals = .init()
                snapshot.samples = []
                connections = []
                snapshot.startedAt = Date()
            } catch {
                await deactivate()
                do {
                    try await activate(previous)
                    snapshot.state = .running
                } catch let recoveryError {
                    snapshot.state = .failed
                    snapshot.lastError = LogStore.redact(recoveryError.localizedDescription)
                    provider?.cancelTunnelWithError(recoveryError)
                }
                persist()
                throw error
            }
        } else if let proxy {
            if let provider, let port = proxy.boundPort, next.settings.proxyBypass != previous.settings.proxyBypass {
                try await provider.setTunnelNetworkSettings(Self.proxySettings(port: port, bypass: next.settings.proxyBypass))
            }
            proxy.reload(config: next)
        } else if let core {
            guard let clash else { throw FlyxMeshError.unavailable("sing-box 控制器不可用。") }
            let compiled = try compileSingbox(next, telemetry: clash)
            do {
                try await core.reload(configuration: compiled)
            } catch {
                if let previousCompiled = try? compileSingbox(previous, telemetry: clash) {
                    do { try await core.reload(configuration: previousCompiled) }
                    catch let recoveryError {
                        snapshot.state = .failed
                        snapshot.lastError = LogStore.redact(recoveryError.localizedDescription)
                        persist()
                        provider?.cancelTunnelWithError(recoveryError)
                    }
                }
                throw error
            }
        }
        config = next
        snapshot.state = .running
        snapshot.lastError = nil
        describe(next)
        persist()
    }

    private func activate(_ config: AppConfig) async throws {
        guard let provider, let shared else {
            throw FlyxMeshError.unavailable("隧道运行环境不可用。")
        }
        let port = UInt16(exactly: config.settings.httpPort).flatMap { $0 == 0 ? nil : $0 } ?? 7890
        switch config.engine {
        case .https:
            let proxy = LocalHTTPSProxyServer(ruleEngine: RuleEngine(config: config), activeProfile: config.activeProfile)
            do {
                let port = try await proxy.start(port: port)
                try await provider.setTunnelNetworkSettings(Self.proxySettings(port: port, bypass: config.settings.proxyBypass))
                self.proxy = proxy
                snapshot.localProxyPort = port
            } catch {
                proxy.stop()
                throw error
            }
        case .singbox:
            guard LibboxBridge.isLibboxLinked else {
                throw FlyxMeshError.unavailable("未集成 Libbox，请切换到内置 HTTPS。")
            }
            let telemetry = ClashTelemetry(port: port == 9090 ? 9190 : 9090)
            let compiled = try compileSingbox(config, telemetry: telemetry)
            let directory = shared.directory.appendingPathComponent("sing-box", isDirectory: true)
            #if canImport(Libbox)
            let platform = LibboxPlatform(logs: logs, settings: { [weak provider] settings, completion in
                guard let provider else { completion(CancellationError()); return }
                provider.setTunnelNetworkSettings(settings, completionHandler: completion)
            }, stop: { [weak provider] in provider?.cancelTunnelWithError(nil) },
                reload: { [weak provider] in provider?.requestCoreReload() })
            let runtime = LibboxBridge.makeRuntime(directory: directory, platform: platform, handler: platform)
            #else
            let runtime = LibboxBridge.makeRuntime(directory: directory)
            #endif
            try await runtime.start(configuration: compiled)
            core = runtime
            clash = telemetry
            snapshot.localProxyPort = port
        }
        describe(config)
    }

    private func deactivate() async {
        proxy?.stop()
        proxy = nil
        if let core {
            self.core = nil
            await core.stop()
        }
        clash = nil
        snapshot.localProxyPort = nil
    }

    private func describe(_ config: AppConfig) {
        snapshot.engine = config.engine
        snapshot.mode = config.mode
        snapshot.activeNodeID = config.activeProfile?.id
        snapshot.activeNodeName = config.activeProfile?.name
    }

    private func compileSingbox(_ config: AppConfig, telemetry: ClashTelemetry) throws -> Data {
        let feed = config.activeFeed
        let body = try feed.flatMap { feed in
            guard config.selectedGroup != nil || config.activeProfile?.feed == feed.id else { return nil as Data? }
            return try shared?.loadFeedBody(feedID: feed.id, format: .singbox)
        }
        let compiled = try SingboxConfigCompiler.compile(config: config, singboxJSON: body, feed: feed,
                                                         controllerPort: telemetry.port, secret: telemetry.secret)
        guard var root = try JSONSerialization.jsonObject(with: compiled) as? [String: Any],
              var inbounds = root["inbounds"] as? [[String: Any]] else {
            throw FlyxMeshError.invalid("sing-box 配置缺少 TUN 入站。")
        }
        inbounds.append(["type": "mixed", "tag": "flyxmesh-loopback", "listen": "127.0.0.1",
                         "listen_port": config.settings.httpPort])
        root["inbounds"] = inbounds
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    private func startMonitoring() {
        samplingTask?.cancel()
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sample()
                do { try await Task.sleep(for: .seconds(1)) }
                catch { break }
            }
        }
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            var failedID: String?
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { break }
                failedID = await self?.checkFailover(previousFailure: failedID)
            }
        }
    }

    private func sample() async {
        guard snapshot.state == .running else { return }
        if let proxy {
            guard proxy.boundPort != nil else {
                let error = FlyxMeshError.unavailable("本地代理端口已关闭。")
                snapshot.state = .failed
                snapshot.lastError = error.localizedDescription
                persist()
                provider?.cancelTunnelWithError(error)
                return
            }
            snapshot.totals = proxy.trafficMeter.totals
            snapshot.samples = proxy.trafficMeter.samples
            let latest = Array(proxy.trafficMeter.recentConnections.prefix(100))
            let known = Set(connections.map(\.id))
            for record in latest where !known.contains(record.id) {
                if let error = record.error { logs.log(.warning, "\(record.host) · \(error)") }
            }
            connections = latest
        } else if let clash, let status = await clash.read(), self.clash === clash, snapshot.state == .running {
            let last = snapshot.totals
            let next = TrafficMeter.Totals(uploadedBytes: status.uploadTotal, downloadedBytes: status.downloadTotal)
            snapshot.samples.append(.init(date: Date(), uploadedBytes: max(0, next.uploadedBytes - last.uploadedBytes),
                                          downloadedBytes: max(0, next.downloadedBytes - last.downloadedBytes)))
            if snapshot.samples.count > 120 { snapshot.samples.removeFirst(snapshot.samples.count - 120) }
            snapshot.totals = next
            let engine = RuleEngine(config: config)
            let live = status.records.compactMap { $0.record(engine: engine) }
            let open = Set(live.map(\.id))
            connections = Array((live + connections.filter { !open.contains($0.id) })
                .sorted { $0.date > $1.date }.prefix(100))
        }
        persist()
    }

    private func checkFailover(previousFailure: String?) async -> String? {
        guard snapshot.state == .running, config.autoFailover, config.mode != .direct, let active = config.activeProfile else {
            return nil
        }
        let saved = config
        let url = URL(string: config.delayTestURL).flatMap { $0.host != nil ? $0 : nil } ?? DelayTestPreset.gstatic.url!
        let telemetry = clash
        let service = DiagnosticsService()
        let health = await Self.reachable(active, url: url, service: service, telemetry: telemetry)
        guard !Task.isCancelled, config == saved else { return nil }
        guard health == false else { return nil }
        guard previousFailure == active.id else { return active.id }
        let candidates = saved.profiles.filter {
            $0.id != active.id && (Self.directlyTestable($0) || telemetry != nil && $0.feed == active.feed)
        }.sorted { ($0.feed == active.feed ? 0 : 1, $0.name) < ($1.feed == active.feed ? 0 : 1, $1.name) }
        for node in candidates.prefix(4) {
            let health = await Self.reachable(node, url: url, service: service, telemetry: telemetry)
            guard !Task.isCancelled, config == saved else { return nil }
            if health == true {
                var next = saved
                next.active = node.id
                next.activeFeedID = node.feed.isEmpty ? nil : node.feed
                next.selectedGroup = nil
                let updated = next
                enqueue { [weak self] in await self?.applyFailover(updated, ifCurrent: saved) }
                return nil
            }
        }
        return active.id
    }

    private static func reachable(_ node: ProxyProfile, url: URL, service: DiagnosticsService,
                                  telemetry: ClashTelemetry?) async -> Bool? {
        if directlyTestable(node) {
            let result = await service.testNodeLatency(profile: node, delayTestURL: url, timeout: 5)
            if result.error == nil { return true }
            return result.latencyMS == nil ? false : nil
        }
        return await telemetry?.reachable(outbound: node.name, url: url)
    }

    private static func directlyTestable(_ node: ProxyProfile) -> Bool {
        ["https", "http"].contains(node.protocolName)
    }

    private func applyFailover(_ next: AppConfig, ifCurrent current: AppConfig) async {
        guard config == current, snapshot.state == .running else { return }
        do {
            try await apply(next)
            if userNodeBeforeFailover == nil { userNodeBeforeFailover = current.active }
            logs.log(.warning, "自动故障转移已切换节点")
        } catch { logs.log(.warning, "故障转移失败 · \(error.localizedDescription)") }
    }

    private func persist() {
        snapshot.updatedAt = Date()
        do { try shared?.saveSnapshot(snapshot) }
        catch { logs.log(.warning, "无法保存隧道状态 · \(error.localizedDescription)") }
    }

    private static func proxySettings(port: UInt16, bypass: String) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.ipv4Settings = NEIPv4Settings(addresses: ["172.19.0.1"], subnetMasks: ["255.255.255.252"])
        let proxy = NEProxySettings()
        let server = NEProxyServer(address: "127.0.0.1", port: Int(port))
        proxy.httpServer = server
        proxy.httpsServer = server
        proxy.httpEnabled = true
        proxy.httpsEnabled = true
        proxy.matchDomains = [""]
        proxy.excludeSimpleHostnames = true
        let lan = ["localhost", "*.localhost", "*.local", "127.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10",
                   "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "::1", "fc00::/7", "fe80::/10"]
        proxy.exceptionList = lan + bypass.split { ",;\n".contains($0) }.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        settings.proxySettings = proxy
        return settings
    }
}

private final class ClashTelemetry: @unchecked Sendable {
    let port: Int
    let secret = UUID().uuidString
    private let session: URLSession

    init(port: Int) {
        self.port = port
        let config = URLSessionConfiguration.ephemeral
        config.proxyConfigurations = []
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 6
        session = URLSession(configuration: config)
    }

    func read() async -> Status? {
        var request = makeRequest(URL(string: "http://127.0.0.1:\(port)/connections")!)
        request.timeoutInterval = 2
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2 << 20 else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    func reachable(outbound: String, url: URL) async -> Bool? {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%"))
        guard let name = outbound.addingPercentEncoding(withAllowedCharacters: allowed),
              var address = URLComponents(string: "http://127.0.0.1:\(port)") else { return nil }
        address.percentEncodedPath = "/proxies/\(name)/delay"
        address.queryItems = [URLQueryItem(name: "url", value: url.absoluteString),
                              URLQueryItem(name: "timeout", value: "5000")]
        guard let endpoint = address.url, let (data, response) = try? await session.data(for: makeRequest(endpoint)),
              let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        if status == 404 || status == 400 { return nil }
        guard status == 200 else { return false }
        let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return result?["delay"] is NSNumber
    }

    private func makeRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        return request
    }

    struct Status: Decodable {
        let uploadTotal: Int64
        let downloadTotal: Int64
        let connections: [Record]?
        var records: [Record] { Array((connections ?? []).prefix(100)) }
    }

    struct Record: Decodable {
        struct Metadata: Decodable {
            let host: String?
            let destinationIP: String?
            let destinationPort: String?
        }

        let id: UUID
        let metadata: Metadata
        let upload: Int64
        let download: Int64
        let start: String
        let chains: [String]?
        let rule: String?

        func record(engine: RuleEngine) -> ConnectionRecord? {
            guard let host = [metadata.host, metadata.destinationIP].compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
                return nil
            }
            let date = (try? Date(start, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
                ?? (try? Date(start, strategy: .iso8601)) ?? .now
            let resolved = metadata.destinationIP.map { [$0] } ?? []
            return ConnectionRecord(id: id, date: date, host: host, port: Int(metadata.destinationPort ?? "") ?? 0,
                                    decision: engine.evaluate(host: host, resolvedAddresses: resolved),
                                    nodeName: chains?.first, uploadedBytes: upload, downloadedBytes: download)
        }
    }
}
