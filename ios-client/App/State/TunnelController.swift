import FlyxMeshKit
import Foundation
import Network
import Observation
#if !targetEnvironment(simulator)
import NetworkExtension
#endif

@MainActor @Observable
final class TunnelController {
    private(set) var connectionStatus = TunnelSnapshot().connectionStatus
    @ObservationIgnored var onRouteChange: (() -> Void)?
    private(set) var updateError: String?
    @ObservationIgnored private(set) var snapshot = TunnelSnapshot() {
        didSet {
            let next = snapshot.connectionStatus
            let old = connectionStatus
            if next != old {
                connectionStatus = next
                if next.state == .stopped || next.state == .failed || next.startedAt != old.startedAt {
                    updateError = nil
                }
                // Invalidate old probes before a caller awaiting updateConfig can start a new one.
                if next.state != old.state || next.engine != old.engine || next.mode != old.mode ||
                    next.activeFeedID != old.activeFeedID || next.activeNodeID != old.activeNodeID ||
                    next.activeNodeName != old.activeNodeName || next.localProxyPort != old.localProxyPort {
                    onRouteChange?()
                }
            }
            if snapshot.samples != oldValue.samples { samples = snapshot.samples }
        }
    }
    private(set) var samples: [TrafficSample] = []
    private(set) var recentConnections: [ConnectionRecord] = []
    private(set) var providerLogs: [LogEntry] = []
    private(set) var onDemand = false

    @ObservationIgnored private let shared: SharedStore?
    @ObservationIgnored private let logs: LogStore
    @ObservationIgnored private var operationInProgress = false
    @ObservationIgnored private var minimumFailureDate = Date.distantPast

    #if targetEnvironment(simulator)
    let isSimulatorLocalMode = true
    @ObservationIgnored private var proxy: LocalHTTPSProxyServer?
    #else
    let isSimulatorLocalMode = false
    @ObservationIgnored private var manager: NETunnelProviderManager?
    @ObservationIgnored private var managerLoad: Task<Void, Never>?
    #endif

    var isRunning: Bool { connectionStatus.state == .running }
    var isBusy: Bool { connectionStatus.state == .starting || connectionStatus.state == .stopping }
    var runtimeExists: Bool { isRunning || isBusy }

    init(shared: SharedStore?, logs: LogStore) {
        self.shared = shared
        self.logs = logs
    }

    func runUpdates() async {
        #if !targetEnvironment(simulator)
        await restoreManager()
        async let observer: Void = observeVPN()
        #endif
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(1)) }
            catch { break }
        }
        #if !targetEnvironment(simulator)
        _ = await observer
        #endif
    }

    func connect(_ config: AppConfig) async {
        guard !runtimeExists, !operationInProgress else { return }
        operationInProgress = true
        defer { operationInProgress = false }
        snapshot = TunnelSnapshot(state: .starting, engine: config.engine, mode: config.mode,
                                  activeNodeID: config.activeProfile?.id, activeNodeName: config.displayedNodeName,
                                  activeFeedID: config.activeFeed?.id)
        minimumFailureDate = snapshot.updatedAt
        recentConnections = []
        do {
            guard shared != nil else { throw FlyxMeshError.unavailable("无法读取本机配置。") }
            #if targetEnvironment(simulator)
            guard config.engine == .https else {
                throw FlyxMeshError.unavailable("模拟器本地模式使用内置 HTTPS 内核，请先切换内核。")
            }
            let runtime = LocalHTTPSProxyServer(config: config)
            let requested = UInt16(exactly: config.settings.httpPort) ?? 7890
            let port: UInt16
            do { port = try await runtime.start(port: requested) }
            catch let error as POSIXError where error.code == .EADDRINUSE {
                port = try await runtime.start()
            } catch {
                // Network.framework wraps POSIX socket errors in NWError.
                if let error = error as? NWError, case .posix(.EADDRINUSE) = error {
                    port = try await runtime.start()
                } else {
                    throw error
                }
            }
            proxy = runtime
            snapshot.localProxyPort = port
            snapshot.startedAt = Date()
            snapshot.state = .running
            snapshot.activeFeedSyncedAt = config.activeFeed?.syncedAt
            logs.log(.info, "本地 HTTP 代理已启动（端口 \(port)）")
            if port != requested { logs.log(.warning, "配置端口已占用，已选用可用端口 \(port)。") }
            updateSimulatorSnapshot()
            #else
            guard SharedStore.resolvedAppGroup() != nil else {
                throw FlyxMeshError.unavailable("请为主应用与隧道扩展配置 App Group。")
            }
            guard config.engine.isLinked else {
                throw FlyxMeshError.unavailable("未集成 \(config.engine.shortTitle)，请切换内核。")
            }
            let selected = try await configuredManager()
            guard let session = selected.connection as? NETunnelProviderSession else {
                throw FlyxMeshError.unavailable("无法获取 VPN 会话。")
            }
            try session.startVPNTunnel()
            logs.log(.info, "VPN 连接请求已发送")
            #endif
        } catch {
            snapshot.state = .failed
            snapshot.lastError = LogStore.redact(error.localizedDescription)
            logs.log(.error, "连接失败 · \(error.localizedDescription)")
            #if targetEnvironment(simulator)
            persistSimulatorSnapshot()
            #endif
        }
    }

    func disconnect() async {
        guard runtimeExists, !operationInProgress else { return }
        operationInProgress = true
        defer { operationInProgress = false }
        snapshot.state = .stopping
        #if targetEnvironment(simulator)
        recentConnections = proxy?.trafficMeter.recentConnections ?? recentConnections
        proxy?.stop()
        proxy = nil
        snapshot.state = .stopped
        snapshot.localProxyPort = nil
        snapshot.startedAt = nil
        snapshot.samples = []
        persistSimulatorSnapshot()
        reloadProxyWidgets()
        logs.log(.info, "本地 HTTP 代理已停止")
        #else
        if onDemand {
            do { try await changeOnDemand(false) }
            catch {
                snapshot.state = .running
                logs.log(.warning, "关闭按需连接失败 · \(error.localizedDescription)")
                return
            }
        }
        manager?.connection.stopVPNTunnel()
        #endif
    }

    func updateConfig(_ config: AppConfig, request: TunnelIPC.Request = .init(command: .reloadConfig)) async {
        #if !targetEnvironment(simulator)
        if !operationInProgress {
            if manager == nil { await restoreManager() }
            if let status = manager?.connection.status, !isRunning || status != .connected {
                updateStatus(status)
            }
        }
        #endif
        guard isRunning else {
            #if !targetEnvironment(simulator)
            // The provider observes changes before loading its initial config. A change
            // during startup will be applied on its queue once activation finishes.
            if snapshot.state == .starting { TunnelIPC.notifyConfigChanged() }
            #endif
            if !isBusy {
                snapshot.engine = config.engine
                snapshot.mode = config.mode
            }
            return
        }
        do {
            #if targetEnvironment(simulator)
            if config.engine != .https {
                await disconnect()
                snapshot.engine = config.engine
                snapshot.mode = config.mode
                persistSimulatorSnapshot()
                return
            }
            let interrupt = config.interruptOnSwitch && (config.activeProfile?.id != snapshot.activeNodeID || config.mode != snapshot.mode)
            proxy?.reload(config: config, closeConnections: interrupt)
            snapshot.mode = config.mode
            snapshot.activeNodeID = config.activeProfile?.id
            snapshot.activeNodeName = config.displayedNodeName
            snapshot.activeFeedID = config.activeFeed?.id
            snapshot.activeFeedSyncedAt = config.activeFeed?.syncedAt
            snapshot.lastError = nil
            updateSimulatorSnapshot()
            #else
            let result: TunnelIPC.Response
            // Xray replaces its listeners during a switch. Don't keep a provider
            // message open across that restart. Wait for the extension's receipt.
            if snapshot.engine == .xray, let shared {
                result = try await shared.requestSharedConfigUpdate(request)
            } else {
                do {
                    result = try await send(request)
                } catch ProviderMessageError.noReply {
                    guard let shared else { throw FlyxMeshError.unavailable("无法读取共享隧道配置。") }
                    logs.log(.warning, "未收到 VPN 消息回执，正在通过共享目录确认配置。")
                    result = try await shared.requestSharedConfigUpdate(request)
                }
            }
            if let error = result.error { throw FlyxMeshError.unavailable(error) }
            guard isRunning else { return }
            guard let current = result.snapshot, current.state == .running else {
                throw FlyxMeshError.unavailable("未收到隧道配置更新确认。")
            }
            if current.updatedAt >= snapshot.updatedAt || snapshot.startedAt == nil { snapshot = current }
            if request.command == .switchNode, request.nodeID == config.active, current.activeNodeID != request.nodeID {
                throw FlyxMeshError.unavailable("隧道仍在使用其他节点。")
            }
            #endif
            updateError = nil
        } catch {
            guard isRunning else { return }
            updateError = LogStore.redact(error.localizedDescription)
            logs.log(.warning, "更新隧道配置失败 · \(error.localizedDescription)")
            snapshot.lastError = LogStore.redact(error.localizedDescription)
        }
    }

    func refreshConnectionState() async {
        #if !targetEnvironment(simulator)
        if manager == nil { await restoreManager() }
        #endif
        await refresh(includeConnections: false)
    }

    func refresh(includeConnections: Bool = true, includeLogs: Bool = false) async {
        #if targetEnvironment(simulator)
        if isRunning, let proxy, proxy.boundPort == nil {
            self.proxy = nil
            snapshot.state = .failed
            snapshot.localProxyPort = nil
            snapshot.lastError = "本地端口已关闭。"
            logs.log(.error, "本地端口已关闭")
            persistSimulatorSnapshot()
        }
        updateSimulatorSnapshot(includeConnections: includeConnections)
        #else
        guard !operationInProgress, let connection = manager?.connection else { return }
        if connection.status != .connected || !isRunning { updateStatus(connection.status) }
        guard connection.status == .connected else { return }
        let command: TunnelIPC.Request.Command = includeConnections ? .recentConnections : .status
        if let result = try? await send(.init(command: command, limit: includeConnections ? 80 : nil)),
           connection.status == .connected {
            if let current = result.snapshot, current.updatedAt >= snapshot.updatedAt || snapshot.startedAt == nil {
                snapshot = current
            }
            if let connections = result.connections, connections != recentConnections { recentConnections = connections }
        } else if connection.status == .connected {
            updateStatus(.connected)
        }
        if includeLogs, let result = try? await send(.init(command: .logs, limit: 150)) {
            let entries = result.logs ?? []
            if entries != providerLogs { providerLogs = entries }
        }
        #endif
    }

    func testDelay(_ profile: ProxyProfile, engine: ProxyEngine, url: URL, timeoutMS: Int) async -> NodeLatencyResult? {
        #if targetEnvironment(simulator)
        return nil
        #else
        guard isRunning, snapshot.engine == engine, engine == .mihomo || engine == .singbox else { return nil }
        guard profile.feed == (snapshot.activeFeedID ?? "") else { return nil }
        let request = TunnelIPC.Request(command: .testDelay, nodeID: profile.id,
                                        testURL: url.absoluteString, timeoutMS: timeoutMS)
        guard let response = try? await send(request, allowError: true),
              response.delayMS != nil || response.error != nil else { return nil }
        return NodeLatencyResult(profileID: profile.id, latencyMS: response.delayMS, error: response.error)
        #endif
    }

    func setOnDemand(_ enabled: Bool) async throws {
        #if !targetEnvironment(simulator)
        guard !operationInProgress else { return }
        operationInProgress = true
        defer { operationInProgress = false }
        try await changeOnDemand(enabled)
        #endif
    }

    #if targetEnvironment(simulator)
    private func updateSimulatorSnapshot(includeConnections: Bool = true) {
        guard let meter = proxy?.trafficMeter else { return }
        snapshot.totals = meter.totals
        snapshot.samples = meter.samples
        if includeConnections { recentConnections = meter.recentConnections }
        persistSimulatorSnapshot()
    }

    private func persistSimulatorSnapshot() {
        snapshot.updatedAt = Date()
        do { try shared?.saveSnapshot(snapshot) }
        catch { logs.log(.warning, "无法保存隧道状态 · \(error.localizedDescription)") }
    }
    #else
    private func restoreManager() async {
        if let managerLoad { return await managerLoad.value }
        let load = Task { await loadManager() }
        managerLoad = load
        await load.value
        managerLoad = nil
    }

    private func loadManager() async {
        do {
            let providerID = TunnelBundle.providerIdentifier()
            manager = try await NETunnelProviderManager.loadAllFromPreferences().first {
                Self.matchesProvider($0, identifier: providerID)
            }
            onDemand = manager?.isOnDemandEnabled ?? false
            if let status = manager?.connection.status {
                updateStatus(status)
            } else {
                reconcileStoppedSnapshot()
            }
        } catch {
            logs.log(.warning, "无法载入 VPN 配置 · \(error.localizedDescription)")
        }
    }

    private static func matchesProvider(_ manager: NETunnelProviderManager, identifier: String) -> Bool {
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier
    }

    private func configuredManager() async throws -> NETunnelProviderManager {
        let providerID = TunnelBundle.providerIdentifier()
        let selected: NETunnelProviderManager
        if let manager { selected = manager }
        else {
            selected = try await NETunnelProviderManager.loadAllFromPreferences().first {
                Self.matchesProvider($0, identifier: providerID)
            } ?? NETunnelProviderManager()
        }
        if !Self.matchesProvider(selected, identifier: providerID) || !selected.isEnabled {
            let config = NETunnelProviderProtocol()
            config.providerBundleIdentifier = providerID
            config.serverAddress = "FlyxMesh"
            config.excludeLocalNetworks = true
            selected.protocolConfiguration = config
            selected.localizedDescription = "FlyxMesh"
            selected.isEnabled = true
            try await selected.saveToPreferences()
            try await selected.loadFromPreferences()
        }
        manager = selected
        onDemand = selected.isOnDemandEnabled
        return selected
    }

    private func changeOnDemand(_ enabled: Bool) async throws {
        let selected = try await configuredManager()
        selected.isOnDemandEnabled = enabled
        selected.onDemandRules = enabled ? [NEOnDemandRuleConnect()] : []
        do {
            try await selected.saveToPreferences()
            try await selected.loadFromPreferences()
        } catch {
            try? await selected.loadFromPreferences()
            onDemand = selected.isOnDemandEnabled
            throw error
        }
        onDemand = selected.isOnDemandEnabled
        logs.log(.info, enabled ? "已启用按需 VPN" : "已关闭按需 VPN")
    }

    private func observeVPN() async {
        for await _ in NotificationCenter.default.notifications(named: .NEVPNStatusDidChange) {
            guard !Task.isCancelled else { return }
            await refresh()
        }
    }

    private func updateStatus(_ status: NEVPNStatus) {
        switch status {
        case .connecting, .reasserting: snapshot.state = .starting
        case .disconnecting: snapshot.state = .stopping
        case .connected:
            if let current = try? shared?.loadSnapshot(), current.state == .running,
               current.updatedAt >= snapshot.updatedAt || snapshot.startedAt == nil {
                snapshot = current
            } else {
                snapshot.state = .running
            }
        case .invalid, .disconnected:
            if let current = try? shared?.loadSnapshot(), current.state == .failed,
               current.updatedAt >= minimumFailureDate {
                snapshot = current
            } else if snapshot.state != .failed {
                snapshot.state = .stopped
                snapshot.localProxyPort = nil
                snapshot.startedAt = nil
                snapshot.samples = []
                snapshot.lastError = nil
                reconcileStoppedSnapshot()
            }
        @unknown default: break
        }
    }

    private func reconcileStoppedSnapshot() {
        guard let onDisk = try? shared?.loadSnapshot(),
              onDisk.state != .stopped, onDisk.state != .failed else { return }
        var stopped = onDisk
        stopped.state = .stopped
        stopped.localProxyPort = nil
        stopped.startedAt = nil
        stopped.samples = []
        stopped.lastError = nil
        stopped.updatedAt = Date()
        try? shared?.saveSnapshot(stopped)
        reloadProxyWidgets()
    }

    private enum ProviderMessageError: LocalizedError {
        case noReply
        var errorDescription: String? { "VPN 隧道未响应。" }
    }

    private func send(_ request: TunnelIPC.Request, allowError: Bool = false) async throws -> TunnelIPC.Response {
        guard let session = manager?.connection as? NETunnelProviderSession,
              [.connected, .reasserting].contains(session.status) else {
            throw FlyxMeshError.unavailable("VPN 隧道未连接。")
        }
        let data = try request.encoded()
        return try await withCheckedThrowingContinuation { continuation in
            do {
                try session.sendProviderMessage(data) { reply in
                    continuation.resume(with: Result {
                        guard let reply else { throw ProviderMessageError.noReply }
                        let response = try TunnelIPC.Response.decode(reply)
                        guard response.id == request.id else { throw FlyxMeshError.invalid("VPN 响应编号不匹配。") }
                        if let error = response.error, !allowError { throw FlyxMeshError.unavailable(error) }
                        return response
                    })
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
    #endif
}
