import FlyxMeshKit
import Foundation
import NetworkExtension
#if canImport(ActivityKit)
import ActivityKit
#endif
#if canImport(WidgetKit)
import WidgetKit
#endif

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
            if let request = try? TunnelIPC.Request.decode(messageData), request.command == .testDelay {
                completionHandler?(await runtime.testDelay(request))
            } else {
                await runtime.enqueue { [runtime] in
                    completionHandler?(await runtime.handle(messageData))
                }
            }
        }
    }

    #if canImport(FlyxCore) || canImport(Libbox)
    func requestCoreReload() {
        Task {
            await runtime.enqueue { [runtime] in await runtime.reloadFromCore() }
        }
    }
    #endif
}

private actor PacketTunnelRuntime {
    private struct CoreConfiguration: Equatable {
        let data: Data
        var proxyTags: [String: String] = [:]
        var groupTargets: [String: GroupControlTarget] = [:]
        var actions: [String: RuleAction] = [:]
    }

    private enum EngineSession {
        case https(LocalHTTPSProxyServer)
        case mihomo(ClashTelemetry, CoreConfiguration)
        case singbox(any TunnelCoreRuntime, ClashTelemetry, CoreConfiguration)
        case xray(CoreConfiguration)

        var telemetry: ClashTelemetry? {
            switch self {
            case let .mihomo(telemetry, _), let .singbox(_, telemetry, _): telemetry
            default: nil
            }
        }

        var compiled: CoreConfiguration? {
            switch self {
            case let .mihomo(_, compiled), let .singbox(_, _, compiled), let .xray(compiled): compiled
            case .https: nil
            }
        }
    }

    private weak var provider: PacketTunnelProvider?
    private var shared: SharedStore?
    private var configRevision = UUID()
    private var probeCatalog: ActiveNodeCatalog?
    private func currentProbeCatalog() -> ActiveNodeCatalog {
        if let probeCatalog { return probeCatalog }
        let next = ActiveNodeCatalog(config: config)
        probeCatalog = next
        return next
    }
    private var config = AppConfig() {
        didSet {
            configRevision = UUID()
            probeCatalog = nil
        }
    }
    private var snapshot = TunnelSnapshot()
    private let logs = LogStore()
    private var session: EngineSession?
    private var configObserver: TunnelIPC.ConfigObserver?
    private var lastWidgetReload = ContinuousClock.now
    private var widgetTotals = TrafficMeter.Totals()
    private var widgetRates = TrafficMeter.Totals()
    private var engineTraffic = EngineTraffic()
    private var lastPolicyRefresh: ContinuousClock.Instant?
    private var liveGroupOverrides: [String: String] = [:]
    private var activeHTTPPort: UInt16?
    private var activeSOCKSPort: UInt16?
    #if canImport(ActivityKit)
    private var lastActivityUpdate = ContinuousClock.now
    private var activityUpdate: Task<Void, Never>?
    private var pendingActivitySnapshot: TunnelSnapshot?
    #endif
    private var widgetState: (TunnelSnapshot.State, ProxyEngine, RoutingMode, String?, String?, String?)?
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
            configObserver = TunnelIPC.ConfigObserver { [weak self] in
                Task { [weak self] in
                    await self?.enqueue { [weak self] in await self?.reloadExternalConfig() }
                }
            }
            config = try shared.loadConfig()
            engineTraffic.resetCounters()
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
            configObserver = nil
            await deactivate()
            snapshot.state = .failed
            snapshot.lastError = LogStore.redact(error.localizedDescription)
            persist()
            logs.log(.error, "隧道启动失败 · \(error.localizedDescription)")
            throw error
        }
    }

    func stop(reason: Int) async {
        configObserver = nil
        samplingTask?.cancel()
        healthTask?.cancel()
        samplingTask = nil
        healthTask = nil
        liveGroupOverrides = [:]
        // Persist `.stopped` before tearing down the core so widgets and Control Center
        // never get stuck on "已连接" if iOS terminates the extension during deactivation.
        snapshot.state = .stopped
        snapshot.localProxyPort = nil
        snapshot.localSOCKSPort = nil
        snapshot.startedAt = nil
        snapshot.samples = []
        persist(reloadWidgets: true)
        await deactivate()
        snapshot.state = .stopped
        snapshot.localProxyPort = nil
        snapshot.localSOCKSPort = nil
        snapshot.startedAt = nil
        snapshot.samples = []
        persist(reloadWidgets: true)
        #if canImport(ActivityKit)
        await activityUpdate?.value
        #endif
        logs.log(.info, "隧道已停止 · \(reason)")
    }

    func handle(_ data: Data) async -> Data? {
        guard let request = try? TunnelIPC.Request.decode(data) else { return nil }
        var response = TunnelIPC.Response(id: request.id)
        do {
            switch request.command {
            case .status, .testDelay: break
            case .recentConnections:
                response.connections = Array(connections.prefix(min(request.limit ?? 80, 100)))
            case .logs:
                response.logs = Array(logs.entries.suffix(min(request.limit ?? 100, 150)))
            case .clearLogs:
                if let cutoff = request.logCutoff { logs.clear(through: cutoff) }
            case .reloadConfig, .switchNode, .setMode:
                guard let shared, snapshot.state == .running else {
                    throw FlyxMeshError.unavailable("隧道尚未连接。")
                }
                // The original message may have completed while its fallback was queued.
                if let receipt = try? shared.configReceipt(for: request.id) { return try receipt.encoded() }
                let saved = try shared.loadConfig()
                let selectsSavedNode = request.command == .switchNode && request.nodeID == saved.active
                var next = preferredConfig(saved, selectingNode: selectsSavedNode)
                if request.command == .setMode, let mode = request.mode { next.mode = mode }
                try await apply(next)
            }
        } catch {
            response.error = LogStore.redact(error.localizedDescription)
            logs.log(.warning, "隧道配置更新失败 · \(error.localizedDescription)")
        }
        response.snapshot = snapshot
        if [.switchNode, .reloadConfig, .setMode].contains(request.command) {
            do { try shared?.saveConfigReceipt(response) }
            catch { logs.log(.warning, "保存隧道配置回执失败 · \(error.localizedDescription)") }
        }
        return try? response.encoded()
    }

    private func preferredConfig(_ saved: AppConfig, selectingNode: Bool = false) -> AppConfig {
        var next = saved
        if !selectingNode, next.active == userNodeBeforeFailover, next.engine == config.engine,
           next.activeFeedID == config.activeFeedID, next.activePolicyGroups.isEmpty,
           let chosen = next.activeProfiles.first(where: { $0.id == config.active }) {
            next.active = chosen.id
        } else {
            userNodeBeforeFailover = nil
        }
        return next
    }

    private func reloadExternalConfig() async {
        guard let shared, snapshot.state == .running else { return }
        do {
            if let pending = try shared.takePendingUpdate() {
                _ = await handle(try pending.encoded())
                return
            }
            let next = preferredConfig(try shared.loadConfig())
            if next != config { try await apply(next) }
        } catch {
            persist(reloadWidgets: true)
            logs.log(.warning, "隧道配置更新失败 · \(error.localizedDescription)")
        }
    }

    #if canImport(FlyxCore) || canImport(Libbox)
    func reloadFromCore() async {
        guard let shared, snapshot.state == .running else { return }
        do { try await apply(shared.loadConfig()) }
        catch { logs.log(.warning, "sing-box 重载失败 · \(error.localizedDescription)") }
    }
    #endif

    func testDelay(_ request: TunnelIPC.Request) async -> Data? {
        var response = TunnelIPC.Response(id: request.id)
        let revision = configRevision
        guard snapshot.state == .running, config.engine == .mihomo, let session, let telemetry = session.telemetry,
              let tags = session.compiled?.proxyTags,
              let text = request.testURL, let url = try? DelayTarget(text).url, let timeout = request.timeoutMS else {
            return try? response.encoded()
        }
        let tag: String?
        let nodeID: String?
        if let id = request.nodeID {
            nodeID = id
            tag = tags[id]
        } else {
            let matches = config.profiles(for: config.engine).filter { $0.name == request.nodeName && tags[$0.id] != nil }
            nodeID = matches.count == 1 ? matches.first?.id : nil
            tag = nodeID.flatMap { tags[$0] }
        }
        guard let nodeID, let tag, let token = request.probeToken,
              let profile = currentProbeCatalog().node(id: nodeID),
              currentProbeCatalog().probeToken(for: profile) == token else { return try? response.encoded() }

        do {
            response.delayMS = try await telemetry.delay(outbound: tag, url: url, timeoutMS: timeout)
        } catch let error as URLError where error.code != .timedOut {
            return try? response.encoded()
        } catch {
            response.error = LogStore.redact(error.localizedDescription)
        }
        guard revision == configRevision, snapshot.state == .running, self.session?.telemetry === telemetry,
              self.session?.compiled?.proxyTags[nodeID] == tag else {
            return try? TunnelIPC.Response(id: request.id).encoded()
        }
        return try? response.encoded()
    }

    private func apply(_ next: AppConfig) async throws {
        let previous = config
        guard let session else { throw FlyxMeshError.unavailable("隧道尚未连接。") }
        guard next != previous else { return }
        if await applyLiveGroupSelection(next, previous: previous, session: session) {
            config = next
            snapshot.lastError = nil
            snapshot.policyMembers = snapshot.policyMembers?.filter { previous.groupSelections[$0.key] == next.groupSelections[$0.key] }
            lastPolicyRefresh = nil
            describe(next)
            persist()
            return
        }
        if next.engine != previous.engine || next.settings.httpPort != previous.settings.httpPort {
            try await replaceSession(with: next, previous: session)
        } else {
            let nodeOrModeChanged = next.active != previous.active || next.mode != previous.mode
            let routingSelectionChanged = nodeOrModeChanged || next.activeProfile?.id != previous.activeProfile?.id
                || next.activeFeedID != previous.activeFeedID || next.groupSelections != previous.groupSelections
                || next.selectedGroup != previous.selectedGroup || next.xrayGroups != previous.xrayGroups
                || next.displayedNodeName != previous.displayedNodeName
            let interrupt = next.interruptOnSwitch && routingSelectionChanged
            switch session {
            case let .https(proxy):
                if next.settings.proxyBypass != previous.settings.proxyBypass, let port = proxy.boundPort {
                    try await updateProxySettings(port: port, config: next)
                }
                proxy.reload(config: next, closeConnections: interrupt)
            case let .mihomo(telemetry, current):
                let compiled = try compileMihomo(next, telemetry: telemetry)
                let needsReload = current.data != compiled.data || previous.groupSelections != next.groupSelections
                do {
                    if needsReload {
                        try MihomoRuntime.reload(yaml: String(decoding: compiled.data, as: UTF8.self))
                    }
                    if next.settings.proxyBypass != previous.settings.proxyBypass, let port = snapshot.localProxyPort {
                        try await updateProxySettings(port: port, config: next)
                    }
                } catch {
                    do {
                        if needsReload {
                            try MihomoRuntime.reload(yaml: String(decoding: current.data, as: UTF8.self))
                            try await restoreLiveGroupOverrides(using: telemetry)
                        }
                        if next.settings.proxyBypass != previous.settings.proxyBypass, let port = snapshot.localProxyPort {
                            try await updateProxySettings(port: port, config: previous)
                        }
                    } catch let recoveryError { fail(recoveryError) }
                    throw error
                }
                if needsReload { liveGroupOverrides = [:] }
                if interrupt { try? await telemetry.closeAllConnections() }
                self.session = .mihomo(telemetry, compiled)
            case let .singbox(runtime, telemetry, current):
                let compiled = try compileSingbox(next, telemetry: telemetry)
                if current.data != compiled.data || previous.groupSelections != next.groupSelections {
                    do { try await runtime.reload(configuration: compiled.data) }
                    catch {
                        do {
                            try await runtime.reload(configuration: current.data)
                            try await restoreLiveGroupOverrides(using: telemetry)
                        } catch let recoveryError { fail(recoveryError) }
                        throw error
                    }
                    liveGroupOverrides = [:]
                }
                if interrupt { try? await telemetry.closeAllConnections() }
                self.session = .singbox(runtime, telemetry, compiled)
            case let .xray(current):
                // Release temporary Foundation JSON objects before allocating the new core.
                let compiled = try autoreleasepool { try compileXray(next) }
                let bypassChanged = next.settings.proxyBypass != previous.settings.proxyBypass
                let needsRestart = current != compiled || interrupt
                do {
                    if needsRestart {
                        engineTraffic.record(XrayRuntime.readTraffic(), into: &snapshot)
                        try XrayRuntime.start(json: compiled.data)
                        engineTraffic.resetCounters()
                    }
                    if bypassChanged, let port = snapshot.localProxyPort {
                        try await updateProxySettings(port: port, config: next)
                    }
                } catch {
                    do {
                        if needsRestart {
                            try XrayRuntime.start(json: current.data)
                            engineTraffic.resetCounters()
                        }
                        if bypassChanged, let port = snapshot.localProxyPort {
                            try await updateProxySettings(port: port, config: previous)
                        }
                    } catch let recoveryError { fail(recoveryError) }
                    throw error
                }
                self.session = .xray(compiled)
            }
        }
        config = next
        snapshot.state = .running
        snapshot.lastError = nil
        snapshot.policyMembers = nil
        lastPolicyRefresh = nil
        describe(next)
        persist()
    }

    private func applyLiveGroupSelection(_ next: AppConfig, previous: AppConfig, session: EngineSession) async -> Bool {
        guard let change = next.groupSelectionChange(from: previous),
              let telemetry = session.telemetry, let target = session.compiled?.groupTargets[change.group] else { return false }
        do {
            let tag: String?
            if let member = change.member {
                guard let resolved = target.members[member] else { return false }
                tag = resolved
            } else {
                guard target.canResetAutomatically || target.automaticMember != nil else { return false }
                tag = target.automaticMember
            }
            guard try await telemetry.setGroupMember(tag, group: change.group) else { return false }
            liveGroupOverrides[change.group] = tag
            if next.interruptOnSwitch { try? await telemetry.closeAllConnections() }
            return true
        } catch {
            logs.log(.warning, "策略组实时切换失败 · \(error.localizedDescription)")
        }
        return false
    }

    private func restoreLiveGroupOverrides(using telemetry: ClashTelemetry) async throws {
        for (group, member) in liveGroupOverrides {
            guard try await telemetry.setGroupMember(member, group: group) else {
                throw FlyxMeshError.unavailable("无法恢复策略组「\(group)」的选择。")
            }
        }
    }

    private func replaceSession(with next: AppConfig, previous: EngineSession) async throws {
        snapshot.state = .starting
        persist()
        await deactivate()
        do {
            try await activate(next)
            liveGroupOverrides = [:]
            snapshot.clearTraffic()
            connections = []
            snapshot.startedAt = Date()
            engineTraffic.resetCounters()
        } catch {
            await deactivate()
            do {
                try await activate(config, compiled: previous.compiled, telemetry: previous.telemetry)
                if let telemetry = previous.telemetry { try await restoreLiveGroupOverrides(using: telemetry) }
                engineTraffic.resetCounters()
                snapshot.state = .running
                persist()
            } catch let recoveryError { fail(recoveryError) }
            throw error
        }
    }

    private func fail(_ error: Error) {
        snapshot.state = .failed
        snapshot.lastError = LogStore.redact(error.localizedDescription)
        persist()
        provider?.cancelTunnelWithError(error)
    }

    private func activate(_ config: AppConfig, compiled: CoreConfiguration? = nil,
                          telemetry: ClashTelemetry? = nil) async throws {
        guard provider != nil, let shared else {
            throw FlyxMeshError.unavailable("隧道运行环境不可用。")
        }
        guard config.engine.isLinked else {
            throw FlyxMeshError.unavailable("未集成 \(config.engine.shortTitle)，请切换内核。")
        }
        guard let requestedHTTP = UInt16(exactly: config.settings.httpPort), requestedHTTP > 0 else {
            throw FlyxMeshError.invalid("本地 HTTP 代理端口无效。")
        }
        let requestedSOCKS = UInt16(exactly: config.settings.socksPort) ?? (requestedHTTP == 65535 ? 7891 : requestedHTTP + 1)
        let httpPort = Self.resolveAvailablePort(preferred: requestedHTTP)
        let socksPort = Self.resolveAvailablePort(preferred: requestedSOCKS, excluding: [httpPort])
        if httpPort != requestedHTTP {
            logs.log(.warning, "配置端口 \(requestedHTTP) 已被占用，已自动选用可用端口 \(httpPort)。")
        }
        if config.engine == .xray, socksPort != requestedSOCKS {
            logs.log(.warning, "SOCKS 端口 \(requestedSOCKS) 已被占用，已自动选用可用端口 \(socksPort)。")
        }
        activeHTTPPort = httpPort
        activeSOCKSPort = socksPort
        let preferredController: UInt16 = httpPort == 9090 ? 9190 : 9090
        let controllerPort = Int(Self.resolveAvailablePort(preferred: preferredController, excluding: [httpPort, socksPort]))
        var boundPort = httpPort
        switch config.engine {
        case .https:
            let proxy = LocalHTTPSProxyServer(config: config)
            do {
                let actual: UInt16
                do { actual = try await proxy.start(port: httpPort) }
                catch {
                    actual = try await proxy.start(port: 0)
                    logs.log(.warning, "端口 \(httpPort) 绑定失败，已自动选用可用端口 \(actual)。")
                }
                boundPort = actual
                activeHTTPPort = actual
                session = .https(proxy)
                try await updateProxySettings(port: actual, config: config)
            } catch {
                proxy.stop()
                throw error
            }
        case .mihomo:
            let telemetry = telemetry ?? ClashTelemetry(port: controllerPort)
            let compiled = try compiled ?? compileMihomo(config, telemetry: telemetry)
            let home = shared.directory.appendingPathComponent("mihomo", isDirectory: true)
            try MihomoRuntime.start(homeDirectory: home, yaml: String(decoding: compiled.data, as: UTF8.self))
            session = .mihomo(telemetry, compiled)
            try await updateProxySettings(port: boundPort, config: config)
        case .singbox:
            let telemetry = telemetry ?? ClashTelemetry(port: controllerPort)
            let compiled = try compiled ?? compileSingbox(config, telemetry: telemetry)
            let directory = shared.directory.appendingPathComponent("sing-box", isDirectory: true)
            #if canImport(FlyxCore) || canImport(Libbox)
            guard let provider else { throw CancellationError() }
            let platform = LibboxPlatform(logs: logs, settings: { [weak provider] settings, completion in
                guard let provider else { completion(CancellationError()); return }
                provider.setTunnelNetworkSettings(settings, completionHandler: completion)
            }, stop: { [weak provider] in provider?.cancelTunnelWithError(nil) },
                reload: { [weak provider] in provider?.requestCoreReload() })
            let runtime = LibboxBridge.makeRuntime(directory: directory, platform: platform, handler: platform)
            #else
            let runtime = LibboxBridge.makeRuntime(directory: directory)
            #endif
            try await runtime.start(configuration: compiled.data)
            session = .singbox(runtime, telemetry, compiled)
        case .xray:
            let compiled = try compiled ?? compileXray(config)
            try XrayRuntime.start(json: compiled.data)
            session = .xray(compiled)
            try await updateProxySettings(port: boundPort, config: config)
        }
        snapshot.localProxyPort = boundPort
        snapshot.localSOCKSPort = config.engine == .xray ? socksPort : nil
        describe(config)
    }

    private func deactivate() async {
        let previous = session
        session = nil
        switch previous {
        case let .https(proxy): proxy.stop()
        case .mihomo: MihomoRuntime.stop()
        case let .singbox(runtime, _, _): await runtime.stop()
        case .xray: XrayRuntime.stop()
        case nil: break
        }
        activeHTTPPort = nil
        activeSOCKSPort = nil
        snapshot.localProxyPort = nil
        snapshot.localSOCKSPort = nil
    }

    private func describe(_ config: AppConfig) {
        snapshot.engine = config.engine
        snapshot.mode = config.mode
        snapshot.activeNodeID = config.activeProfile?.id
        snapshot.activeNodeName = config.displayedNodeName(liveMembers: snapshot.policyMembers ?? [:])
        snapshot.activeFeedID = config.activeFeed?.id
        snapshot.activeFeedSyncedAt = config.activeFeed?.syncedAt
    }

    private func updateProxySettings(port: UInt16, config: AppConfig) async throws {
        guard let provider else { throw CancellationError() }
        try await provider.setTunnelNetworkSettings(Self.proxySettings(port: port, bypass: config.settings.proxyBypass))
    }

    private func feedBody(_ format: SubscriptionFormat, config: AppConfig) throws -> Data? {
        guard let feed = config.activeFeed else {
            return nil
        }
        return try shared?.loadFeedBody(for: feed, format: format)
    }

    private func effectivePorts(_ config: AppConfig) -> AppConfig {
        var next = config
        if let activeHTTPPort { next.settings.httpPort = Int(activeHTTPPort) }
        if let activeSOCKSPort { next.settings.socksPort = Int(activeSOCKSPort) }
        return next
    }

    private static func isPortAvailable(_ port: UInt16) -> Bool {
        guard port > 0 else { return false }
        for kind in [SOCK_STREAM, SOCK_DGRAM] {
            let fd = socket(AF_INET, kind, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result != 0 { return false }
        }
        return true
    }

    private static func ephemeralPort() -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return 0 }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return named == 0 ? UInt16(bigEndian: addr.sin_port) : 0
    }

    private static func resolveAvailablePort(preferred: UInt16, excluding: Set<UInt16> = []) -> UInt16 {
        if preferred > 0, !excluding.contains(preferred), isPortAvailable(preferred) {
            return preferred
        }
        for _ in 0..<32 {
            let candidate = ephemeralPort()
            if candidate > 0, !excluding.contains(candidate), isPortAvailable(candidate) {
                return candidate
            }
        }
        return preferred
    }

    private func compileMihomo(_ config: AppConfig, telemetry: ClashTelemetry) throws -> CoreConfiguration {
        let effective = effectivePorts(config)
        let compiled = try MihomoConfigCompiler.compileWithControlTargets(config: effective, clashYAML: feedBody(.clash, config: effective),
                                                                     controllerPort: telemetry.port, secret: telemetry.secret)
        return CoreConfiguration(data: compiled.configuration, proxyTags: compiled.proxyTags, groupTargets: compiled.groupTargets)
    }

    private func compileSingbox(_ config: AppConfig, telemetry: ClashTelemetry) throws -> CoreConfiguration {
        let effective = effectivePorts(config)
        let compiled = try SingboxConfigCompiler.compileWithControlTargets(config: effective, singboxJSON: feedBody(.singbox, config: effective),
                                                                      controllerPort: telemetry.port, secret: telemetry.secret)
        guard var root = try JSONSerialization.jsonObject(with: compiled.configuration) as? [String: Any],
              var inbounds = root["inbounds"] as? [[String: Any]] else {
            throw FlyxMeshError.invalid("sing-box 配置缺少 TUN 入站。")
        }
        inbounds.append(["type": "mixed", "tag": "flyxmesh-loopback", "listen": "127.0.0.1",
                         "listen_port": effective.settings.httpPort])
        root["inbounds"] = inbounds
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        var actions: [String: RuleAction] = [:]
        for outbound in root["outbounds"] as? [[String: Any]] ?? [] {
            guard let tag = outbound["tag"] as? String, let type = outbound["type"] as? String else { continue }
            if ["selector", "urltest", "fallback", "dns"].contains(type) { continue }
            actions[tag] = type == "direct" ? .direct : type == "block" ? .reject : .proxy
        }
        return CoreConfiguration(data: data, proxyTags: compiled.proxyTags, groupTargets: compiled.groupTargets, actions: actions)
    }

    private func compileXray(_ config: AppConfig) throws -> CoreConfiguration {
        let effective = effectivePorts(config)
        return CoreConfiguration(data: try XrayConfigCompiler.compile(config: effective, base64: feedBody(.base64, config: effective)))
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
            var failedRevision: UUID?
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { break }
                failedRevision = await self?.checkFailover(previousFailure: failedRevision)
            }
        }
    }

    private func sample() async {
        guard snapshot.state == .running else { return }
        if case let .https(proxy) = session {
            guard proxy.boundPort != nil else {
                let error = FlyxMeshError.unavailable("本地代理端口已关闭。")
                snapshot.state = .failed
                snapshot.lastError = error.localizedDescription
                persist()
                provider?.cancelTunnelWithError(error)
                return
            }
            snapshot.totals = proxy.trafficMeter.totals
            snapshot.samples = proxy.trafficMeter.completedSamples
            snapshot.trafficMeasuredAt = Date()
            let latest = Array(proxy.trafficMeter.recentConnections.prefix(100))
            let known = Set(connections.map(\.id))
            for record in latest where !known.contains(record.id) {
                if let error = record.error { logs.log(.warning, "\(record.host) · \(error)") }
            }
            connections = latest
        } else if let clash = session?.telemetry {
            let revision = configRevision
            let reading = await clash.read()
            guard session?.telemetry === clash, snapshot.state == .running, revision == configRevision else { return }
            guard let status = reading else {
                engineTraffic.record(nil, into: &snapshot)
                persist()
                return
            }
            engineTraffic.record(.init(uploadedBytes: status.uploadTotal, downloadedBytes: status.downloadTotal), into: &snapshot)
            let engine = RuleEngine(config: config)
            let actions = session?.compiled?.actions ?? [:]
            let live = status.records.compactMap { $0.record(engine: engine, actions: actions, mihomo: config.engine == .mihomo) }
            let open = Set(live.map(\.id))
            connections = Array((live + connections.filter { !open.contains($0.id) })
                .sorted { $0.date > $1.date }.prefix(100))
        } else if case .xray = session {
            engineTraffic.record(XrayRuntime.readTraffic(), into: &snapshot)
            connections = XrayRuntime.recentConnections(config: config)
        }
        await refreshAutomaticGroups()
        persist()
    }

    private func refreshAutomaticGroups() async {
        guard let telemetry = session?.telemetry,
              lastPolicyRefresh.map({ $0.duration(to: .now) >= .seconds(5) }) ?? true else { return }
        let current = config
        let groups = current.activePolicyGroups
        let targets = session?.compiled?.groupTargets ?? [:]
        let names = groups.reduce(into: [String: String]()) { output, group in
            if (group.type == .urltest || group.type == .fallback), current.groupSelections[group.name] == nil {
                output[group.name] = targets[group.name]?.automaticGroup ?? group.name
            }
        }
        guard !names.isEmpty else { return }
        lastPolicyRefresh = .now
        guard let members = await telemetry.currentGroupMembers(names), !Task.isCancelled,
              snapshot.state == .running, config == current, session?.telemetry === telemetry else { return }
        var resolved = members
        for group in groups {
            if let tag = members[group.name],
               let member = group.members.first(where: { targets[group.name]?.members[$0] == tag }) {
                resolved[group.name] = member
            }
        }
        snapshot.policyMembers = resolved
        describe(current)
    }

    private func mayProbe(_ revision: UUID) -> Bool {
        configRevision == revision && snapshot.state == .running && config.autoFailover
    }

    private func checkFailover(previousFailure: UUID?) async -> UUID? {
        let revision = configRevision
        guard mayProbe(revision) else { return nil }
        let engine = config.engine
        let telemetry = session?.telemetry
        let tags = session?.compiled?.proxyTags ?? [:]
        let service = DiagnosticsService()
        let catalog = currentProbeCatalog()
        let plan = FailoverPlan(catalog: catalog) { node in
            switch engine {
            case .https: FailoverPlan.directlyTestable(node)
            case .xray: true
            case .singbox: FlyxCoreAvailability.hasSingboxDiagnostics
            case .mihomo: telemetry != nil && tags[node.id] != nil
            }
        }
        let outcome = await plan.evaluate(afterFailure: previousFailure == revision) { [weak self] node, url in
            guard let self, await self.mayProbe(revision) else { return nil }
            return await Self.reachable(node, engine: engine, catalog: catalog, url: url, service: service,
                                        telemetry: telemetry, tag: tags[node.id])
        }
        guard !Task.isCancelled, mayProbe(revision) else { return nil }
        switch outcome {
        case .reset: return nil
        case .failed: return revision
        case .use(let node):
            enqueue { [weak self] in await self?.applyFailover(node, ifCurrent: revision) }
            return nil
        }
    }

    private static func reachable(_ node: ProxyProfile, engine: ProxyEngine, catalog: ActiveNodeCatalog, url: URL, service: DiagnosticsService,
                                  telemetry: ClashTelemetry?, tag: String?) async -> Bool? {
        if engine == .mihomo {
            guard let telemetry, let tag else { return nil }
            do {
                return try await telemetry.delay(outbound: tag, url: url, timeoutMS: 5000).map { $0 > 0 }
            } catch let error as FlyxMeshError {
                if case .unavailable = error { return false }
                return nil
            } catch { return nil }
        }
        if engine == .https {
            let result = await service.testNodeLatency(profile: node, delayTestURL: url, timeout: 5)
            return result.error == nil
        }
        guard !Task.isCancelled else { return nil }
        do {
            let proxy = try await Task.detached(priority: .utility) {
                if engine == .singbox {
                    let data = try SingboxConfigCompiler.diagnosticOutbounds(for: node, catalog: catalog)
                    return try SingboxDiagnostics.startDiagnosticProxy(outboundsJSON: data)
                }
                return try XrayRuntime.startDiagnosticProxy(json: XrayConfigCompiler.singleNodeConfig(profile: node))
            }.value
            defer { proxy.close() }
            let rawPort = engine == .singbox ? proxy.port(tag: "proxy") : proxy.port
            guard let rawPort, let port = UInt16(exactly: rawPort), port > 0, !Task.isCancelled else { return nil }
            let result = await DiagnosticsService(nodeProxy: { _ in port })
                .testNodeLatency(profile: node, delayTestURL: url, timeout: 5)
            return result.error == nil
        } catch { return nil }
    }

    private func applyFailover(_ node: ProxyProfile, ifCurrent revision: UUID) async {
        // The app can commit a manual change before its IPC message reaches the
        // provider. Keep its saved selection distinct from the temporary exit.
        guard mayProbe(revision), let saved = try? shared?.loadConfig(),
              saved.autoFailover, saved.active == (userNodeBeforeFailover ?? config.active),
              saved.engine == config.engine, saved.mode == config.mode, saved.activeFeedID == config.activeFeedID,
              saved.delayTestURL == config.delayTestURL, saved.activePolicyGroups.isEmpty,
              saved.activeProfiles == config.activeProfiles else { return }
        let priorID = config.active
        var next = config
        next.active = node.id
        do {
            try await apply(next)
            if userNodeBeforeFailover == nil { userNodeBeforeFailover = priorID }
            logs.log(.warning, "自动故障转移已切换节点")
        } catch { logs.log(.warning, "故障转移失败 · \(error.localizedDescription)") }
    }

    private func persist(reloadWidgets: Bool = false) {
        if snapshot.state == .stopped || snapshot.state == .failed { snapshot.clearTraffic() }
        snapshot.updatedAt = Date()
        let next = (snapshot.state, snapshot.engine, snapshot.mode, snapshot.activeNodeID, snapshot.activeNodeName, snapshot.activeFeedID)
        let stateChanged = widgetState.map { $0 != next } ?? true
        let now = ContinuousClock.now
        do {
            try shared?.saveSnapshot(snapshot)
            widgetState = next
            #if canImport(WidgetKit)
            let latest = snapshot.samples.last
            let rates = TrafficMeter.Totals(uploadedBytes: latest?.uploadedBytes ?? 0, downloadedBytes: latest?.downloadedBytes ?? 0)
            let trafficChanged = snapshot.state == .running && (snapshot.totals != widgetTotals || rates != widgetRates)
            if reloadWidgets || stateChanged || (trafficChanged && lastWidgetReload.duration(to: now) >= .seconds(30)) {
                lastWidgetReload = now
                widgetTotals = snapshot.totals
                widgetRates = rates
                WidgetCenter.shared.reloadAllTimelines()
            }
            if #available(iOS 18.0, *), stateChanged || reloadWidgets {
                ControlCenter.shared.reloadAllControls()
            }
            #endif
        } catch { logs.log(.warning, "无法保存隧道状态 · \(error.localizedDescription)") }

        #if canImport(ActivityKit)
        if snapshot.state == .running && (stateChanged || lastActivityUpdate.duration(to: now) >= .seconds(2)) {
            lastActivityUpdate = now
            queueActivityUpdate()
        } else if stateChanged && (snapshot.state == .stopped || snapshot.state == .failed) {
            queueActivityUpdate()
        }
        #endif
    }

    #if canImport(ActivityKit)
    private func queueActivityUpdate() {
        pendingActivitySnapshot = snapshot
        guard activityUpdate == nil else { return }
        activityUpdate = Task { [weak self] in await self?.flushActivityUpdates() }
    }

    private func flushActivityUpdates() async {
        while let pending = pendingActivitySnapshot {
            pendingActivitySnapshot = nil
            let activities = Activity<FlyxMeshActivityAttributes>.activities
            if pending.state == .running {
                let content = pending.activityContent
                for activity in activities {
                    await activity.updateTraffic(content, sampledAt: pending.updatedAt)
                }
            } else {
                for activity in activities {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
        activityUpdate = nil
    }
    #endif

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
        config.timeoutIntervalForResource = 61
        session = URLSession(configuration: config)
    }

    func read() async -> Status? {
        var request = makeRequest(URL(string: "http://127.0.0.1:\(port)/connections")!)
        request.timeoutInterval = 2
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2 << 20 else { return nil }
        return try? JSONDecoder().decode(Status.self, from: data)
    }

    func closeAllConnections() async throws {
        var request = makeRequest(URL(string: "http://127.0.0.1:\(port)/connections")!)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 1
        let (_, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(response.statusCode) else { throw FlyxMeshError.httpStatus(response.statusCode) }
    }

    func currentGroupMembers(_ names: [String: String]) async -> [String: String]? {
        var request = makeRequest(URL(string: "http://127.0.0.1:\(port)/proxies")!)
        request.timeoutInterval = 2
        struct Groups: Decodable {
            struct Proxy: Decodable { let now: String? }
            let proxies: [String: Proxy]
        }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2 << 20,
              let groups = try? JSONDecoder().decode(Groups.self, from: data) else { return nil }
        return names.reduce(into: [:]) { output, entry in
            if let member = groups.proxies[entry.value]?.now, !member.isEmpty { output[entry.key] = member }
        }
    }

    func setGroupMember(_ member: String?, group: String) async throws -> Bool {
        guard let endpoint = proxyAddress(group)?.url else { return false }
        var request = makeRequest(endpoint)
        request.httpMethod = member == nil ? "DELETE" : "PUT"
        request.timeoutInterval = 1
        if let member {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["name": member])
        }
        let (_, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return false }
        // An automatic group can accept a pin but still use another healthy member.
        // Fall back to recompiling the selection if the running core disagrees.
        guard let member else { return true }
        var check = makeRequest(endpoint)
        check.timeoutInterval = 1
        check.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, reply) = try await session.data(for: check)
        guard (reply as? HTTPURLResponse)?.statusCode == 200 else { return false }
        struct Selection: Decodable { let now: String }
        return try JSONDecoder().decode(Selection.self, from: data).now == member
    }

    func delay(outbound: String, url: URL, timeoutMS: Int) async throws -> Int? {
        guard var address = proxyAddress(outbound, suffix: "/delay") else { return nil }
        address.queryItems = [URLQueryItem(name: "url", value: url.absoluteString),
                              URLQueryItem(name: "expected", value: "204"),
                              URLQueryItem(name: "timeout", value: String(timeoutMS))]
        address.percentEncodedQuery = address.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let endpoint = address.url else { return nil }
        var request = makeRequest(endpoint)
        request.timeoutInterval = Double(timeoutMS) / 1000 + 1
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        if status == 400 || status == 404 { return nil }

        struct DelayResponse: Decodable {
            let delay: Int?
            let message: String?
        }
        let result = try? JSONDecoder().decode(DelayResponse.self, from: data)
        guard status == 200, let delay = result?.delay else {
            let message = result?.message ?? "HTTP \(status)"
            throw FlyxMeshError.unavailable("节点延迟测试失败 · \(message)")
        }
        // The controller returns a nonzero delay even when the expected
        // status failed. Its per-URL history carries the actual verdict.
        guard let stateURL = proxyAddress(outbound)?.url else { return nil }
        let (state, reply) = try await session.data(for: makeRequest(stateURL))
        struct ProbeState: Decodable {
            struct Result: Decodable { let alive: Bool }
            let extra: [String: Result]
        }
        guard (reply as? HTTPURLResponse)?.statusCode == 200,
              let verdict = try? JSONDecoder().decode(ProbeState.self, from: state).extra[url.absoluteString] else { return nil }
        guard verdict.alive, delay > 0 else { throw FlyxMeshError.unavailable("测速地址未返回 HTTP 204。") }
        return delay
    }

    private func proxyAddress(_ name: String, suffix: String = "") -> URLComponents? {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed),
              var address = URLComponents(string: "http://127.0.0.1:\(port)") else { return nil }
        address.percentEncodedPath = "/proxies/\(encoded)\(suffix)"
        return address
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
            let destinationPort: Port?
            let network: String?

            struct Port: Decodable {
                let value: Int
                init(from decoder: Decoder) throws {
                    let container = try decoder.singleValueContainer()
                    if let port = try? container.decode(Int.self) { value = port }
                    else { value = Int(try container.decode(String.self)) ?? 0 }
                }
            }
        }

        let id: UUID
        let metadata: Metadata
        let upload: Int64
        let download: Int64
        let start: String
        let chains: [String]?
        let rule: String?
        let rulePayload: String?

        func record(engine: RuleEngine, actions: [String: RuleAction], mihomo: Bool) -> ConnectionRecord? {
            guard let host = [metadata.host, metadata.destinationIP].compactMap({ $0 }).first(where: { !$0.isEmpty }) else {
                return nil
            }
            let date = ConnectionRecord.controllerDate(start) ?? .now
            let resolved = metadata.destinationIP.map { [$0] } ?? []
            let label = rule.flatMap { kind -> String? in
                guard !kind.isEmpty else { return nil }
                let type = kind.lowercased().filter(\.isLetter)
                let payload = type.hasPrefix("processpath") ? nil : rulePayload
                return [kind, payload].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            }
            var record = ConnectionRecord(id: id, date: date, host: host, port: metadata.destinationPort?.value ?? 0,
                                          decision: engine.evaluate(host: host, resolvedAddresses: resolved),
                                          nodeName: chains?.first, uploadedBytes: upload, downloadedBytes: download,
                                          observedRule: label, inferred: true, chain: chains.map { Array($0.reversed()) })
            record.destinationIP = metadata.destinationIP?.isEmpty == false ? metadata.destinationIP : nil
            record.network = metadata.network
            if let tag = chains?.first, !tag.isEmpty {
                if mihomo {
                    switch tag {
                    case "DIRECT", "COMPATIBLE": record.observedAction = .direct
                    case "REJECT", "REJECT-DROP": record.observedAction = .reject
                    case "PASS", "PASS-RULE": break
                    default: record.observedAction = .proxy
                    }
                } else {
                    record.observedAction = actions[tag]
                }
            }
            return record
        }
    }
}
