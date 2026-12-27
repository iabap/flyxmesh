import FlyxMeshKit
import Foundation
import Network
import Observation

enum FlyxTab: String {
    case overview, nodes, diagnostics, subscriptions, more
}

enum DiagnosticsSection: String, CaseIterable {
    case health = "出口体检"
    case connections = "最近连接"
    case matrix = "多节点对比"
}

struct AppNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor @Observable
final class AppStore {
    private(set) var config = AppConfig()
    private(set) var liveActivityEnabled = UserDefaults.standard.object(forKey: LiveActivityManager.preferenceKey) as? Bool ?? true
    let tunnel: TunnelController
    let logStore: LogStore

    var tab: FlyxTab = .overview
    var diagnosticsSection: DiagnosticsSection = .health
    var notice: AppNotice?
    var incomingSubscription: String?

    private(set) var latencies: [String: NodeLatencyResult] = [:]
    private(set) var testingNodes: Set<String> = []
    private(set) var batchProgress: (completed: Int, total: Int)?
    private(set) var bandwidthNodeID: String?
    private(set) var bandwidthProgress: BandwidthTestResult?
    private(set) var bandwidths: [String: BandwidthTestResult] = [:]

    private(set) var isPulling = false
    private(set) var syncing: Set<String> = []
    private(set) var exitInfo: ExitInfo?
    private(set) var exitError: String?
    private(set) var checkingExit = false
    private(set) var siteResults: [String: SiteProbeResult] = [:]
    private(set) var checkingSites: Set<String> = []
    private(set) var customSite: SiteTarget?
    private(set) var domainTrace: DomainTraceResult?
    private(set) var tracingDomain = false
    private(set) var matrixRows: [NodeMatrixRow] = []
    private(set) var comparing = false

    private(set) var connectionsPaused = false
    private var frozenConnections: [ConnectionRecord] = []
    private(set) var localLogs: [LogEntry] = []
    private var logsClearedAt = UserDefaults.standard.object(forKey: "logsClearedAt") as? Date ?? .distantPast

    private(set) var updateInfo: AppUpdateInfo?
    private(set) var checkingUpdate = false
    private(set) var updateError: String?
    private(set) var updateChecked = false
    var updateDismissed = false

    @ObservationIgnored private let updates = UpdateService()

    var appVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    var appBuildNumber: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    }

    var hasAppUpdate: Bool {
        guard let info = updateInfo else { return false }
        return UpdateService.isNewer(currentVersion: appVersionString, currentBuild: appBuildNumber,
                                     latestVersion: info.version, latestBuild: info.buildNumber)
    }

    @ObservationIgnored private let shared: SharedStore?
    @ObservationIgnored private let liveActivity = LiveActivityManager()
    @ObservationIgnored private var configObserver: TunnelIPC.ConfigObserver?
    @ObservationIgnored private var isForeground = false
    @ObservationIgnored private let subscriptions = SubscriptionService()
    @ObservationIgnored private let diagnostics = DiagnosticsService()
    @ObservationIgnored private let nodeDiagnostics: NodeDiagnosticCore
    @ObservationIgnored private lazy var configUpdates: TunnelIPC.ConfigUpdates = .init { [weak self] request in
        guard let self else { return }
        await tunnel.updateConfig(config, request: request)
        if !configUpdates.hasPending, let error = tunnel.updateError {
            notice = AppNotice(title: "隧道配置更新失败", message: error)
        }
    }
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var bandwidthTask: Task<Void, Never>?
    @ObservationIgnored private var matrixTask: Task<Void, Never>?
    @ObservationIgnored private var bandwidthRunID: UUID?
    @ObservationIgnored private var diagnosticRevision = UUID()

    var activeProfile: ProxyProfile? {
        if let id = matchingSnapshot?.activeNodeID,
           let profile = config.activeProfiles.first(where: { $0.id == id }) {
            return profile
        }
        return config.activeProfile
    }

    var activeGroup: PolicyGroup? { config.primaryPolicyGroup }

    private var matchingSnapshot: TunnelSnapshot.ConnectionStatus? {
        let snapshot = tunnel.connectionStatus
        guard tunnel.isRunning, snapshot.activeFeedID == config.activeFeedID,
              snapshot.engine == config.engine, snapshot.mode == config.mode else { return nil }
        return snapshot
    }

    private var livePolicyMembers: [String: String] { matchingSnapshot?.policyMembers ?? [:] }

    func selectedMember(in group: PolicyGroup) -> String? {
        config.selectedMember(in: group, liveMembers: livePolicyMembers)
    }

    func resolvedMember(in group: PolicyGroup, groups: [String: PolicyGroup]) -> String? {
        config.resolvedMember(in: group, liveMembers: livePolicyMembers, groups: groups)
    }

    var displayedNodeName: String? {
        if config.mode == .direct { return "DIRECT" }
        if activeGroup == nil { return matchingSnapshot?.activeNodeName ?? activeProfile?.name }
        return config.displayedNodeName(liveMembers: livePolicyMembers)
    }

    var displayedProfile: ProxyProfile? {
        if config.mode == .direct { return nil }
        guard activeGroup != nil else { return activeProfile }
        guard let name = displayedNodeName else { return nil }
        return config.activeProfiles.first { $0.name == name }
    }

    var recentConnections: [ConnectionRecord] { connectionsPaused ? frozenConnections : tunnel.recentConnections }
    var logs: [LogEntry] {
        (localLogs + tunnel.providerLogs.filter { $0.date >= logsClearedAt }).sorted { $0.date < $1.date }
    }

    private var delayURL: URL { FlyxFormat.webURL(config.delayTestURL) ?? DelayTestPreset.gstatic.url! }

    init() {
        let logStore = LogStore()
        self.logStore = logStore
        do {
            let store = try SharedStore()
            shared = store
            do { config = try store.loadOrCreateConfig() }
            catch { logStore.log(.error, "读取配置失败 · \(error.localizedDescription)") }
        } catch {
            shared = nil
            logStore.log(.error, "无法打开配置目录 · \(error.localizedDescription)")
        }
        tunnel = TunnelController(shared: shared, logs: logStore)
        nodeDiagnostics = NodeDiagnosticCore(shared: shared)
        localLogs = logStore.entries
        tunnel.onRouteChange = { [weak self] in self?.invalidateExitDiagnostics() }
        configObserver = TunnelIPC.ConfigObserver { [weak self] in
            Task { @MainActor [weak self] in self?.refreshSharedConfig() }
        }
        if let shared { repairEmptyClashGroups(using: shared) }
    }

    func run() async {
        await tunnel.refreshConnectionState()
        Task { await checkForUpdates(silent: true) }
        async let updates: Void = tunnel.runUpdates()
        async let scheduledWork: Void = runScheduledWork()
        var widgetState: (TunnelSnapshot.State, ProxyEngine, RoutingMode, String?, String?, String?)?
        while !Task.isCancelled {
            let snapshot = tunnel.snapshot
            let next = (snapshot.state, snapshot.engine, snapshot.mode, snapshot.activeNodeID, snapshot.activeNodeName, snapshot.activeFeedID)
            if widgetState.map({ $0 == next }) != true {
                widgetState = next
                QuickActionBridge.updateMenu(connected: snapshot.state == .running)
                reloadProxyWidgets()
            }
            if isForeground {
                await liveActivity.synchronize(snapshot, enabled: liveActivityEnabled)
            }
            let entries = logStore.entries
            if entries != localLogs { localLogs = entries }
            do { try await Task.sleep(for: .seconds(1)) }
            catch { break }
        }
        _ = await (updates, scheduledWork)
    }

    private func repairEmptyClashGroups(using store: SharedStore) {
        var updated = config
        var changed = false
        for index in updated.feeds.indices {
            let feed = updated.feeds[index]
            let existing = feed.clashGroups ?? feed.groups
            guard existing.contains(where: { $0.members.isEmpty }),
                  let data = try? store.loadFeedBody(feedID: feed.id, format: .clash),
                  let parsed = try? ClashYAMLParser.parse(data),
                  !parsed.groups.isEmpty else { continue }
            if feed.kind == "flyx" {
                updated.feeds[index].clashGroups = parsed.groups
                if updated.feeds[index].groups.isEmpty { updated.feeds[index].groups = parsed.groups }
            } else {
                updated.feeds[index].groups = parsed.groups
                updated.feeds[index].clashGroups = parsed.groups
            }
            changed = true
        }
        if changed {
            config = updated
            _ = try? store.saveConfig(updated, preservingMode: true)
        }
    }

    func checkForUpdates(silent: Bool = false) async {
        guard !checkingUpdate else { return }
        if !silent {
            checkingUpdate = true
            updateError = nil
            updateDismissed = false
        }
        defer { if !silent { checkingUpdate = false } }
        do {
            let hasCore = ProxyEngine.mihomo.isLinked || ProxyEngine.singbox.isLinked || ProxyEngine.xray.isLinked
            let info = try await updates.checkForUpdates(hasCore: hasCore)
            updateInfo = info
            updateChecked = true
            updateError = nil
        } catch {
            if !silent {
                updateError = error.localizedDescription
            }
        }
    }

    func setForeground(_ active: Bool) {
        isForeground = active
        if active {
            refreshSharedConfig()
            Task { await tunnel.refreshConnectionState() }
        }
    }

    func setLiveActivityEnabled(_ enabled: Bool) {
        liveActivityEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: LiveActivityManager.preferenceKey)
        Task {
            await liveActivity.synchronize(tunnel.snapshot, enabled: liveActivityEnabled)
        }
    }

    private func refreshSharedConfig() {
        do {
            guard let next = try shared?.loadConfig(), next != config else { return }
            adoptConfig(next)
            #if targetEnvironment(simulator)
            Task { await tunnel.updateConfig(config) }
            #endif
        } catch { logStore.log(.warning, "读取配置失败 · \(error.localizedDescription)") }
    }

    func toggleShortcutConnection(to enabled: Bool? = nil) async {
        await tunnel.refreshConnectionState()
        guard enabled != tunnel.isRunning else { return }
        await toggleConnection()
    }

    func report(_ error: Error, title: String = "操作失败") {
        let message = LogStore.redact(error.localizedDescription)
        logStore.log(.warning, "\(title) · \(message)")
        localLogs = logStore.entries
        notice = AppNotice(title: title, message: message)
    }

    func toggleConnection() async {
        FlyxFeedback.tap()
        if tunnel.isRunning {
            await tunnel.disconnect()
        } else if !tunnel.isBusy {
            refreshSharedConfig()
            let before = config
            await tunnel.connect(before)
            if tunnel.isRunning, config != before {
                await tunnel.updateConfig(config)
            }
        }
        localLogs = logStore.entries
    }

    func setEngine(_ engine: ProxyEngine) {
        updateConfig {
            guard $0.engine != engine else { return }
            $0.engine = engine
            $0.activateFeed($0.activeFeedID)
        }
    }

    func setMode(_ mode: RoutingMode) {
        FlyxFeedback.tap()
        refreshSharedConfig()
        updateConfig { $0.mode = mode }
    }

    func setTheme(_ theme: ThemePreference) {
        updateConfig(reload: false) { $0.theme = theme }
    }

    func setAutoFailover(_ enabled: Bool) {
        updateConfig { $0.autoFailover = enabled }
    }

    func setInterruptOnSwitch(_ enabled: Bool) {
        updateConfig { $0.interruptOnSwitch = enabled }
    }

    func setOnDemand(_ enabled: Bool) async {
        do {
            if enabled, !config.engine.isLinked {
                throw FlyxMeshError.unavailable("未集成 \(config.engine.shortTitle)，请切换内核。")
            }
            try await tunnel.setOnDemand(enabled)
        } catch { report(error, title: "按需 VPN 设置失败") }
    }

    func setPort(_ input: String) throws {
        guard !tunnel.runtimeExists, let port = UInt16(input), port > 0 else {
            throw FlyxMeshError.invalid("请在断开连接后输入 1–65535 之间的端口。")
        }
        var next = config
        next.settings.httpPort = Int(port)
        try commit(next, reload: false)
    }

    func setDelayURL(_ input: String) throws {
        guard input.isEmpty || FlyxFormat.webURL(input) != nil else {
            throw FlyxMeshError.invalid("请输入完整的 HTTP 或 HTTPS 测速地址。")
        }
        var next = config
        next.delayTestURL = input.trimmingCharacters(in: .whitespacesAndNewlines)
        try commit(next, reload: false)
    }

    func selectNode(_ node: ProxyProfile) {
        guard config.activePolicyGroups.isEmpty, config.activeProfiles.contains(where: { $0.id == node.id }) else { return }
        FlyxFeedback.tap()
        var next = config
        next.active = node.id
        guard next != config || activeProfile?.id != node.id || tunnel.updateError != nil else { return }
        do { try commit(next, request: .init(command: .switchNode, nodeID: node.id)) }
        catch { report(error, title: "保存配置失败") }
    }

    func activateFeed(_ feed: SubscriptionFeed?) {
        guard config.activeFeedID != feed?.id else { return }
        FlyxFeedback.tap()
        updateConfig { $0.activateFeed(feed?.id) }
    }

    func showNodes() { tab = .nodes }

    func showExitDiagnostics() {
        diagnosticsSection = .health
        tab = .diagnostics
    }

    func selectGroupMember(_ group: PolicyGroup, member: String?) {
        var next = config
        guard config.activePolicyGroups.contains(group),
              next.selectGroupMember(member, in: group.name), next != config || tunnel.updateError != nil else { return }
        FlyxFeedback.tap()
        do { try commit(next) }
        catch { report(error, title: "保存配置失败") }
    }

    func saveManualNode(_ profile: ProxyProfile) throws {
        var profile = profile
        profile.source = "manual"
        profile.feed = ""
        profile.protocolName = "https"
        profile.rawURI = nil
        profile.outboundJSON = nil
        profile = try profile.normalized()
        try saveNodes([profile])
    }

    @discardableResult
    func importShare(_ text: String) throws -> Int {
        let parsed = try ShareURIParser.parseSubscription(Data(text.utf8))
        try saveNodes(parsed.profiles)
        return parsed.profiles.count
    }

    private func saveNodes(_ profiles: [ProxyProfile]) throws {
        var next = config
        for profile in profiles {
            if let index = next.profiles.firstIndex(where: { $0.id == profile.id && $0.feed.isEmpty }) {
                next.profiles[index] = profile
            } else {
                guard !next.profiles.contains(where: { $0.id == profile.id }) else {
                    throw FlyxMeshError.invalid("节点编号与订阅节点冲突。")
                }
                next.profiles.append(profile)
            }
        }
        if next.active.isEmpty, next.activeFeedID == nil { next.activateFeed(nil) }
        try commit(next)
        for profile in profiles {
            latencies.removeValue(forKey: profile.id)
            bandwidths.removeValue(forKey: profile.id)
        }
        logStore.log(.info, "已保存 \(profiles.count) 个节点")
    }

    func deleteNode(_ node: ProxyProfile) {
        if bandwidthNodeID == node.id { cancelBandwidth() }
        updateConfig {
            $0.profiles.removeAll { $0.id == node.id }
            if $0.active == node.id { $0.activateFeed($0.activeFeedID) }
        }
        latencies.removeValue(forKey: node.id)
        bandwidths.removeValue(forKey: node.id)
    }

    func ping(_ node: ProxyProfile) async {
        guard !testingNodes.contains(node.id) else { return }
        testingNodes.insert(node.id)
        defer { testingNodes.remove(node.id) }
        let engine = config.engine
        let url = delayURL
        let result = await measure(node, engine: engine, url: url)
        guard !Task.isCancelled, config.engine == engine, delayURL == url, config.profiles.contains(node) else { return }
        latencies[node.id] = result
        FlyxFeedback.completed(result.error == nil)
    }

    func testBatch(_ profiles: [ProxyProfile]) {
        guard batchTask == nil, !profiles.isEmpty else { return }
        let profiles = profiles.filter { !testingNodes.contains($0.id) }
        guard !profiles.isEmpty else { return }
        let engine = config.engine
        let url = delayURL
        batchProgress = (0, profiles.count)
        testingNodes.formUnion(profiles.map(\.id))
        batchTask = Task {
            defer {
                testingNodes.subtract(profiles.map(\.id))
                batchProgress = nil
                batchTask = nil
            }
            await withTaskGroup(of: (ProxyProfile, NodeLatencyResult).self) { group in
                var remaining = profiles.makeIterator()
                for _ in 0..<min(4, profiles.count) {
                    if let profile = remaining.next() {
                        group.addTask { (profile, await self.measure(profile, engine: engine, url: url)) }
                    }
                }
                var completed = 0
                for await (profile, result) in group {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        break
                    }
                    if config.engine == engine, delayURL == url, config.profiles.contains(profile) { latencies[profile.id] = result }
                    testingNodes.remove(profile.id)
                    completed += 1
                    batchProgress = (completed, profiles.count)
                    if let next = remaining.next() {
                        group.addTask { (next, await self.measure(next, engine: engine, url: url)) }
                    }
                }
            }
            if !Task.isCancelled { FlyxFeedback.completed() }
        }
    }

    func cancelBatch() { batchTask?.cancel() }

    private func measure(_ profile: ProxyProfile, engine: ProxyEngine, url: URL) async -> NodeLatencyResult {
        let timeoutMS = 8_000
        if let live = await tunnel.testDelay(profile, engine: engine, url: url, timeoutMS: timeoutMS) {
            return live
        }
        return await nodeDiagnostics.testDelay(profile, engine: engine, url: url, timeoutMS: timeoutMS)
    }

    func testBandwidth(_ profile: ProxyProfile) {
        guard bandwidthTask == nil else { return }
        bandwidthNodeID = profile.id
        bandwidthProgress = nil
        let core = nodeDiagnostics
        let engine = config.engine
        let runID = UUID()
        bandwidthRunID = runID
        let onProgress: @Sendable (BandwidthTestResult) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.bandwidthRunID == runID,
                      progress.bytes >= (self.bandwidthProgress?.bytes ?? 0) else { return }
                self.bandwidthProgress = progress
            }
        }
        bandwidthTask = Task {
            defer {
                bandwidthNodeID = nil
                bandwidthProgress = nil
                bandwidthTask = nil
                bandwidthRunID = nil
            }
            do {
                let result = try await core.run(profile, engine: engine) { service in
                    try await service.runBandwidthTest(profile: profile, onProgress: onProgress)
                }
                try Task.checkCancellation()
                if config.engine == engine, config.profiles.contains(profile) { bandwidths[profile.id] = result }
                FlyxFeedback.completed()
            } catch {
                if !Task.isCancelled { report(error, title: "带宽测试失败") }
            }
        }
    }

    func cancelBandwidth() { bandwidthTask?.cancel() }

    func hasSubscriptionConfig(feedID: String, format: SubscriptionFormat) -> Bool {
        shared?.hasFeedBody(feedID: feedID, format: format) == true
    }

    @discardableResult
    func pullSubscription(_ url: String, format: SubscriptionFormat?) async throws -> SubscriptionFeed {
        guard !isPulling else { throw FlyxMeshError.invalid("已有订阅正在拉取。") }
        isPulling = true
        defer { isPulling = false }
        var result = try await subscriptions.pull(url, format: format)
        if let existing = config.feeds.first(where: { $0.id == result.feed.id || $0.url == result.feed.url }),
           existing.id != result.feed.id {
            // Profiles are namespaced by the feed ID during parsing, so retain an imported backup feed's ID.
            guard !syncing.contains(existing.id) else { throw FlyxMeshError.invalid("此订阅正在同步。") }
            syncing.insert(existing.id)
            defer { syncing.remove(existing.id) }
            result = try await subscriptions.pull(url, format: format, existingFeed: existing)
            guard config.feeds.contains(where: { $0.id == existing.id }) else { throw CancellationError() }
            try apply(result)
        } else {
            guard !syncing.contains(result.feed.id) else { throw FlyxMeshError.invalid("此订阅正在同步。") }
            try apply(result)
        }
        FlyxFeedback.completed()
        return result.feed
    }

    func sync(_ feed: SubscriptionFeed, reportFailure: Bool = true) async {
        guard let url = feed.url, !syncing.contains(feed.id),
              config.feeds.contains(where: { $0.id == feed.id }) else { return }
        syncing.insert(feed.id)
        defer { syncing.remove(feed.id) }
        let format: SubscriptionFormat? = feed.kind == "flyx" ? .pxlocal : SubscriptionFormat(rawValue: feed.kind)
        do {
            let result = try await subscriptions.pull(url, format: format, existingFeed: feed)
            try Task.checkCancellation()
            if config.feeds.contains(where: { $0.id == feed.id }) {
                try apply(result, activateIfNeeded: false)
                if reportFailure { FlyxFeedback.completed() }
            }
        } catch {
            guard !Task.isCancelled else { return }
            updateConfig(reload: false) {
                guard let index = $0.feeds.firstIndex(where: { $0.id == feed.id }) else { return }
                $0.feeds[index].attemptedAt = Date()
                $0.feeds[index].syncError = LogStore.redact(error.localizedDescription)
            }
            if reportFailure { report(error, title: "订阅同步失败") }
            else { logStore.log(.warning, "自动同步失败 · \(error.localizedDescription)") }
        }
    }

    func setAutoSync(_ enabled: Bool, feed: SubscriptionFeed) {
        guard feed.url != nil else { return }
        updateConfig(reload: false) {
            guard let index = $0.feeds.firstIndex(where: { $0.id == feed.id }) else { return }
            $0.feeds[index].autoSync = enabled
        }
        if enabled, feed.syncedAt == nil { Task { await sync(feed, reportFailure: false) } }
    }

    func setExcludeKeywords(_ keywords: [String], feed: SubscriptionFeed) throws {
        var next = config
        try next.setExcludeKeywords(keywords, forFeedID: feed.id)
        guard next != config else { return }
        try commit(next, reload: next.activeFeedID == feed.id)
    }

    func deleteFeed(_ feed: SubscriptionFeed) {
        let removed = config.profiles.filter { $0.feed == feed.id }
        do {
            var next = config
            next.feeds.removeAll { $0.id == feed.id }
            next.profiles.removeAll { $0.feed == feed.id }
            next.removeFeedSelection(feed.id)
            try commit(next)
            for node in removed {
                latencies.removeValue(forKey: node.id)
                bandwidths.removeValue(forKey: node.id)
            }
            try shared?.removeFeedBodies(feedID: feed.id)
        } catch { report(error, title: "删除订阅失败") }
    }

    func importOffline(_ data: Data, format: SubscriptionFormat?, name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = try subscriptions.importOffline(data, format: format, name: name.isEmpty ? "离线订阅" : name)
        if !name.isEmpty { result.feed.name = name }
        try apply(result)
        FlyxFeedback.completed()
    }

    func backup(includeSecrets: Bool) throws -> Data {
        try ConfigBackup(config: config, includeSecrets: includeSecrets).encoded()
    }

    func restoreBackup(_ data: Data) throws {
        let backup = try ConfigBackup.decode(data)
        var next = config
        let summary = try backup.restore(into: &next, isRunning: tunnel.runtimeExists)
        let pending = next.feeds.filter { $0.syncedAt == nil && $0.url != nil }
        try commit(next)
        let ports = summary.portsKeptRunning ? " 运行中的监听端口已保留。" : ""
        let skipped = summary.skippedOfflineFeeds == 0 ? "" : " 跳过 \(summary.skippedOfflineFeeds) 个本机不存在的离线订阅。"
        notice = AppNotice(title: "已导入配置",
                           message: "恢复 \(summary.customRules) 条规则、\(summary.profiles) 个节点，新增 \(summary.feedsAdded) 个订阅。\(skipped)\(ports)")
        logStore.log(.info, "已导入 flyxmesh-backup v1")
        Task {
            for feed in pending { await sync(feed, reportFailure: false) }
        }
    }

    func handleDeepLink(_ url: URL) {
        guard url.scheme?.lowercased() == "flyxmesh" else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        switch url.host?.lowercased() {
        case "toggle":
            tab = .overview
            Task { await toggleShortcutConnection() }
        case "overview":
            tab = .overview
        case "nodes":
            showNodes()
        case "diagnostics":
            tab = .diagnostics
        case "mode":
            if let value = query?.first(where: { $0.name == "value" })?.value,
               let mode = RoutingMode(rawValue: value) {
                setMode(mode)
            }
        case "import":
            guard let address = query?.first(where: { $0.name == "url" })?.value,
                  FlyxFormat.webURL(address) != nil else {
                notice = AppNotice(title: "订阅链接无效", message: "请检查导入链接中的订阅地址。")
                return
            }
            incomingSubscription = address
            tab = .subscriptions
        default:
            break
        }
    }

    func saveRule(_ rule: CustomRule) throws {
        let normalized = try rule.normalized()
        var next = config
        if let index = next.customRules.firstIndex(where: { $0.id == rule.id }) {
            next.customRules[index] = normalized
        } else {
            next.customRules.append(normalized)
        }
        try commit(next)
    }

    func quickRule(host: String, action: RuleAction) throws {
        let value = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let type: RuleType = IPv4Address(value) != nil || IPv6Address(value) != nil ? .ipCIDR : .domain
        let normalized = try CustomRule(type: type, value: value, action: action).normalized()
        var next = config
        next.customRules.removeAll { $0.type == normalized.type && $0.value == normalized.value }
        next.customRules.insert(normalized, at: 0)
        try commit(next)
        FlyxFeedback.completed()
    }

    func toggleRule(_ id: String, enabled: Bool) {
        FlyxFeedback.tap()
        updateConfig {
            guard let index = $0.customRules.firstIndex(where: { $0.id == id }) else { return }
            $0.customRules[index].enabled = enabled
        }
    }

    func setFeedRuleDisabled(_ disabled: Bool, rule: FeedRule) {
        updateConfig { $0.setFeedRuleDisabled(disabled, rule: rule) }
    }

    func deleteRule(_ id: String) { updateConfig { $0.customRules.removeAll { $0.id == id } } }

    func reorderRules(_ ids: [String]) {
        let indexed = Dictionary(uniqueKeysWithValues: config.customRules.map { ($0.id, $0) })
        guard ids.count == indexed.count else { return }
        updateConfig { $0.customRules = ids.compactMap { indexed[$0] } }
    }

    func setFallback(_ fallback: RuleFallback) { updateConfig { $0.ruleFallback = fallback } }

    func exportRules() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(config.customRules), as: UTF8.self)
    }

    @discardableResult
    func importRules(_ input: String) throws -> Int {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 1 << 20 else {
            throw FlyxMeshError.invalid("请粘贴 1 MiB 以内的规则。")
        }
        let rules: [CustomRule]
        if text.hasPrefix("[") {
            rules = try JSONDecoder().decode([CustomRule].self, from: Data(text.utf8))
        } else {
            rules = try text.split(whereSeparator: \.isNewline).enumerated().compactMap { index, row in
                let line = row.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
                let fields = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 3, let type = RuleType(input: fields[0]), let action = RuleAction(input: fields[2]) else {
                    throw FlyxMeshError.invalid("第 \(index + 1) 行格式无效，应为 类型,值,动作。")
                }
                return CustomRule(type: type, value: fields[1], action: action)
            }
        }
        var next = config
        var ids = Set(next.customRules.map(\.id))
        for rule in rules {
            var normalized = try rule.normalized()
            if normalized.id.isEmpty || ids.contains(normalized.id) { normalized.id = UUID().uuidString }
            ids.insert(normalized.id)
            next.customRules.append(normalized)
        }
        try commit(next)
        return rules.count
    }

    private func prepareDiagnostics() async throws {
        await configUpdates.waitUntilIdle()
        if let error = tunnel.updateError {
            throw FlyxMeshError.unavailable("隧道配置未生效，请重新选择节点。\(error)")
        }
        if tunnel.isBusy || (tunnel.isRunning && tunnel.snapshot.localProxyPort == nil) {
            throw FlyxMeshError.unavailable("隧道正在切换，请稍后重试。")
        }
    }

    func checkExit() async {
        guard !checkingExit else { return }
        checkingExit = true
        exitError = nil
        defer { checkingExit = false }
        // Probe the live tunnel even when the selected configuration was not
        // acknowledged. Never substitute a direct lookup for a missing VPN port.
        let requiredTunnel = tunnel.runtimeExists || tunnel.updateError != nil
        await configUpdates.waitUntilIdle()
        let port: UInt16?
        do {
            port = try tunnel.snapshot.exitProbePort(requireTunnel: requiredTunnel || tunnel.updateError != nil)
        } catch {
            exitInfo = nil
            exitError = LogStore.redact(error.localizedDescription)
            return
        }
        let revision = diagnosticRevision
        do {
            let info = try await diagnostics.checkExitInfo(viaLocalProxyPort: port)
            guard revision == diagnosticRevision else { return }
            exitInfo = info
            FlyxFeedback.completed()
        } catch {
            guard revision == diagnosticRevision else { return }
            exitInfo = nil
            exitError = LogStore.redact(error.localizedDescription)
            FlyxFeedback.completed(false)
        }
    }

    private func invalidateExitDiagnostics() {
        diagnosticRevision = UUID()
        exitInfo = nil
        exitError = nil
        siteResults = [:]
        domainTrace = nil
    }

    func probeCustom(_ input: String) async throws {
        guard let url = FlyxFormat.webURL(input), let host = url.host else {
            throw FlyxMeshError.invalid("请输入完整的 HTTP 或 HTTPS 地址。")
        }
        let target = SiteTarget(id: "custom", name: host, url: url)
        guard !checkingSites.contains(target.id) else { return }
        customSite = target
        siteResults.removeValue(forKey: target.id)
        await probe([target])
    }

    func probe(_ targets: [SiteTarget]) async {
        let targets = targets.filter { !checkingSites.contains($0.id) }
        guard !targets.isEmpty else { return }
        checkingSites.formUnion(targets.map(\.id))
        do { try await prepareDiagnostics() }
        catch {
            checkingSites.subtract(targets.map(\.id))
            report(error, title: "无法检测")
            return
        }
        let service = diagnostics
        let port = tunnel.isRunning ? tunnel.snapshot.localProxyPort : nil
        let engine = RuleEngine(config: config)
        let node = displayedNodeName
        let revision = diagnosticRevision
        await withTaskGroup(of: SiteProbeResult.self) { group in
            for target in targets {
                group.addTask { await service.probeSite(target: target, viaLocalProxyPort: port, ruleEngine: engine, activeNodeName: node) }
            }
            for await result in group {
                if revision == diagnosticRevision { siteResults[result.id] = result }
                checkingSites.remove(result.id)
            }
        }
        FlyxFeedback.completed()
    }

    func traceDomain(_ input: String) async {
        guard !tracingDomain else { return }
        tracingDomain = true
        domainTrace = nil
        defer { tracingDomain = false }
        do { try await prepareDiagnostics() }
        catch { report(error, title: "无法追踪域名"); return }
        let revision = diagnosticRevision
        let port = tunnel.isRunning ? tunnel.snapshot.localProxyPort : nil
        var runningConfig = config
        if let profile = activeProfile { runningConfig.active = profile.id }
        let result = await diagnostics.traceDomain(input, config: runningConfig, localProxyPort: port, liveMembers: livePolicyMembers)
        if revision == diagnosticRevision {
            domainTrace = result
            FlyxFeedback.completed(result.ok)
        }
    }

    func toggleConnectionsPaused() {
        if !connectionsPaused { frozenConnections = tunnel.recentConnections }
        connectionsPaused.toggle()
    }

    func refreshConnections() async {
        await tunnel.refresh()
        if connectionsPaused { frozenConnections = tunnel.recentConnections }
    }

    func compare(_ nodes: [ProxyProfile]) {
        guard !comparing, !nodes.isEmpty else { return }
        comparing = true
        matrixRows = []
        let core = nodeDiagnostics
        let engine = config.engine
        let nodes = Array(nodes.prefix(8))
        matrixTask = Task {
            defer {
                comparing = false
                matrixTask = nil
            }
            await withTaskGroup(of: (Int, NodeMatrixRow).self) { group in
                var remaining = Array(nodes.enumerated()).makeIterator()
                for _ in 0..<min(3, nodes.count) {
                    if let (index, node) = remaining.next() {
                        group.addTask { (index, await core.matrixRow(node, engine: engine)) }
                    }
                }
                var ordered: [Int: NodeMatrixRow] = [:]
                for await (index, result) in group {
                    guard !Task.isCancelled else { break }
                    ordered[index] = result
                    matrixRows = nodes.indices.compactMap { ordered[$0] }
                    if let (index, node) = remaining.next() {
                        group.addTask { (index, await core.matrixRow(node, engine: engine)) }
                    }
                }
            }
            if !Task.isCancelled { FlyxFeedback.completed() }
        }
    }

    func cancelComparison() { matrixTask?.cancel() }

    func refreshLogs() async {
        await tunnel.refresh(includeConnections: false, includeLogs: true)
        localLogs = logStore.entries
    }

    func clearLogs() {
        logStore.clear()
        localLogs = []
        logsClearedAt = Date()
        UserDefaults.standard.set(logsClearedAt, forKey: "logsClearedAt")
    }

    func diagnosticReport() -> String {
        let formatter = ISO8601DateFormatter()
        let provider = tunnel.providerLogs.filter { $0.date >= logsClearedAt }.map {
            "\(formatter.string(from: $0.date)) [\($0.level.rawValue)] \($0.message)"
        }
        return logStore.diagnosticReport(extra: [
            "FlyxMesh iOS", "engine=\(config.engine.rawValue) mode=\(config.mode.rawValue)",
            "state=\(tunnel.snapshot.state.rawValue) simulator=\(tunnel.isSimulatorLocalMode)",
        ] + provider)
    }

    private func apply(_ result: SubscriptionImport, activateIfNeeded: Bool = true) throws {
        guard let shared else { throw FlyxMeshError.unavailable("无法打开订阅存储目录。") }
        var next = config
        guard result.apply(to: &next, activateIfNeeded: activateIfNeeded, store: shared) else {
            try commit(next, reload: false)
            let message = next.feeds.first { $0.id == result.feed.id }?.syncError
            throw FlyxMeshError.invalid(message ?? "部分格式同步失败，已保留上次成功的订阅。")
        }
        try result.validateCandidate(next)
        try result.saveBodies(to: shared)
        try commit(next, reload: next.activeFeedID == result.feed.id)
        for format in SubscriptionFormat.allCases where result.bodies[format] == nil && result.formatErrors[format] == nil {
            do { try shared.removeFeedBody(feedID: result.feed.id, format: format) }
            catch { logStore.log(.warning, "清理旧订阅内容失败 · \(error.localizedDescription)") }
        }
        if !result.formatErrors.isEmpty {
            logStore.log(.warning, "订阅已更新，部分备用格式不可用。")
        }
        logStore.log(.info, "订阅已更新 · \(result.profiles.count) 个节点")
    }

    private func updateConfig(reload: Bool = true, request: TunnelIPC.Request = .init(command: .reloadConfig),
                              _ change: (inout AppConfig) -> Void) {
        var next = config
        change(&next)
        guard next != config else { return }
        do { try commit(next, reload: reload, request: request) }
        catch { report(error, title: "保存配置失败") }
    }

    private func commit(_ next: AppConfig, reload: Bool = true,
                        request: TunnelIPC.Request = .init(command: .reloadConfig)) throws {
        guard let shared else { throw FlyxMeshError.unavailable("无法打开配置目录。") }
        // Older saved profiles do not include dialer metadata. Validate the
        // original documents too, before persisting a new filter or backup.
        for feed in next.feeds where !feed.excludeKeywords.isEmpty {
            guard let old = config.feeds.first(where: { $0.id == feed.id }),
                  old.excludeKeywords != feed.excludeKeywords else { continue }
            if let yaml = try shared.loadFeedBody(feedID: feed.id, format: .clash) {
                _ = try MihomoConfigCompiler.compile(config: next, clashYAML: yaml, feed: feed,
                                                     controllerPort: next.settings.httpPort == 9090 ? 9091 : 9090)
            }
            if let json = try shared.loadFeedBody(feedID: feed.id, format: .singbox) {
                _ = try SingboxConfigCompiler.compile(config: next, singboxJSON: json, feed: feed)
            }
        }
        let saved = try shared.saveConfig(next, preservingMode: next.mode == config.mode)
        adoptConfig(saved)
        reloadProxyWidgets()
        if reload { configUpdates.enqueue(request) }
    }

    private func adoptConfig(_ next: AppConfig) {
        if next.engine != config.engine || next.activeProfile != config.activeProfile ||
            next.activeFeedID != config.activeFeedID || next.selectedGroup != config.selectedGroup ||
            next.groupSelections != config.groupSelections || next.mode != config.mode ||
            next.ruleFallback != config.ruleFallback || next.customRules != config.customRules ||
            next.disabledFeedRules != config.disabledFeedRules || next.activeFeed != config.activeFeed ||
            next.settings.proxyBypass != config.settings.proxyBypass || next.xrayGroups != config.xrayGroups {
            invalidateExitDiagnostics()
        }
        if next.engine != config.engine || next.activeFeedID != config.activeFeedID {
            cancelBatch()
            cancelComparison()
            cancelBandwidth()
            matrixRows = []
        }
        if next.engine != config.engine {
            latencies = [:]
            bandwidths = [:]
        }
        if next.delayTestURL != config.delayTestURL { latencies = [:] }
        config = next
    }

    private func runScheduledWork() async {
        async let feedWork: Void = runAutoSync()
        #if targetEnvironment(simulator)
        await runSimulatorFailover()
        #endif
        _ = await feedWork
    }

    private func runAutoSync() async {
        while !Task.isCancelled {
            let now = Date()
            let due = config.feeds.filter { feed in
                guard feed.autoSync, feed.url != nil else { return false }
                if feed.syncError != nil, let attempted = feed.attemptedAt {
                    return now.timeIntervalSince(attempted) >= 15 * 60
                }
                let hours = feed.meta?.updateIntervalHours ?? 24
                return now.timeIntervalSince(feed.syncedAt ?? .distantPast) >= max(1, hours) * 3600
            }
            for feed in due {
                guard !Task.isCancelled else { return }
                await sync(feed, reportFailure: false)
            }
            do { try await Task.sleep(for: .seconds(60)) }
            catch { return }
        }
    }

    #if targetEnvironment(simulator)
    private func runSimulatorFailover() async {
        var failingID: String?
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(30)) }
            catch { return }
            guard config.autoFailover, tunnel.isRunning, config.mode != .direct,
                  let active = activeProfile, ["http", "https"].contains(active.protocolName) else {
                failingID = nil
                continue
            }
            let result = await diagnostics.testNodeLatency(profile: active, delayTestURL: delayURL)
            guard !Task.isCancelled, tunnel.isRunning, config.autoFailover, activeProfile == active else { continue }
            guard result.latencyMS == nil else {
                failingID = nil
                continue
            }
            if failingID == active.id {
                let candidates = config.activeProfiles.filter {
                    $0.id != active.id && ["http", "https"].contains($0.protocolName)
                }.sorted {
                    ($0.feed == active.feed ? 0 : 1, $0.name) < ($1.feed == active.feed ? 0 : 1, $1.name)
                }
                for node in candidates.prefix(4) {
                    let attempt = await diagnostics.testNodeLatency(profile: node, delayTestURL: delayURL, timeout: 5)
                    guard !Task.isCancelled, tunnel.isRunning, config.autoFailover, activeProfile == active else { break }
                    if attempt.error == nil, config.profiles.contains(node) {
                        selectNode(node)
                        logStore.log(.warning, "自动故障转移已切换节点")
                        break
                    }
                }
            }
            failingID = active.id
        }
    }
    #endif
}
