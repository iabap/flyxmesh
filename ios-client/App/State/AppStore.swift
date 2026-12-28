import FlyxMeshKit
import Foundation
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
    @ObservationIgnored private var catalog: ActiveNodeCatalog?
    @ObservationIgnored private var cachedFailoverPlan: FailoverPlan?
    @ObservationIgnored private var searchIndex: NodeSearch.Index?
    @ObservationIgnored private var pendingSearch: Task<NodeSearch.Index, Never>?
    @ObservationIgnored private var favoriteIDs: Set<String>?
    @ObservationIgnored private var feedCounts: [String: Int]?
    @ObservationIgnored private var excludedCounts: [String: Int] = [:]
    @ObservationIgnored private var recentNodes: (names: Set<String>, count: Int)?

    // Read the observed config even on cache hits so a subscription change invalidates visible views.
    var activeCatalog: ActiveNodeCatalog {
        let source = config
        if let catalog { return catalog }
        let current = ActiveNodeCatalog(config: source)
        catalog = current
        return current
    }

    var failoverPlan: FailoverPlan {
        let source = activeCatalog
        if let cachedFailoverPlan { return cachedFailoverPlan }
        #if targetEnvironment(simulator)
        let plan = FailoverPlan(catalog: source, supports: FailoverPlan.directlyTestable)
        #else
        let plan = FailoverPlan(catalog: source)
        #endif
        cachedFailoverPlan = plan
        return plan
    }

    var activeProfiles: [ProxyProfile] { activeCatalog.profiles }
    var nodeLabels: NodeLabels { activeCatalog.labels }

    var nodesPerFeed: [String: Int] {
        let profiles = config.profiles
        if let feedCounts { return feedCounts }
        let names = profiles.reduce(into: [String: Set<String>]()) { counts, node in
            counts[node.feed, default: []].insert(node.name)
        }
        let counts = names.mapValues(\.count)
        feedCounts = counts
        return counts
    }

    func excludedCount(in feed: SubscriptionFeed) -> Int {
        let current = config
        if let count = excludedCounts[feed.id] { return count }
        let count = current.excludedNodeNames(in: feed).count
        excludedCounts[feed.id] = count
        return count
    }

    var addedNodes: (names: Set<String>, count: Int) {
        let source = activeCatalog
        if let recentNodes { return recentNodes }
        let names = Set(source.activeFeed?.syncNodeChanges?.added ?? [])
        let count = names.isEmpty ? 0 : source.profiles.lazy.filter { names.contains($0.name) }.count
        recentNodes = (names, count)
        return (names, count)
    }

    func prepareNodeSearch() async {
        guard searchIndex == nil else { return }
        let source = activeCatalog
        let work = pendingSearch ?? Task.detached(priority: .userInitiated) {
            NodeSearch.Index(source.profiles, labels: source.labels)
        }
        pendingSearch = work
        let index = await work.value
        guard source.indexID == activeCatalog.indexID else { return }
        pendingSearch = nil
        searchIndex = index
    }

    func matchingNodes(_ text: String, favoritesOnly: Bool, latencies: [String: NodeLatencyResult] = [:],
                       status: NodeSearch.Status = .all, sorted: Bool = false, added: Set<String>? = nil) -> NodeSearch.Matches {
        let search = NodeSearch(text)
        let source = activeCatalog
        let favorites = activeFavoriteIDs
        if let searchIndex {
            return search.filter(searchIndex, groups: source.groups, latencies: latencies, favoriteIDs: favorites,
                                 favoritesOnly: favoritesOnly, status: status, sortByLatency: sorted, addedNames: added,
                                 sortSnapshot: batchSortSnapshot)
        }
        return search.filter(source.profiles, groups: source.groups, latencies: latencies, favoriteIDs: favorites,
                             favoritesOnly: favoritesOnly, status: status, sortByLatency: sorted, addedNames: added,
                             sortSnapshot: batchSortSnapshot)
    }

    var activeFavoriteIDs: Set<String> {
        let keys = favoriteKeys
        let source = activeCatalog
        if let favoriteIDs { return favoriteIDs }
        let engine = config.engine
        let ids: Set<String> = keys.isEmpty ? [] : Set(source.profiles.lazy.filter {
            keys.contains($0.favoriteKey(for: engine))
        }.map(\.id))
        favoriteIDs = ids
        return ids
    }
    private(set) var liveActivityEnabled = UserDefaults.standard.object(forKey: LiveActivityManager.preferenceKey) as? Bool ?? true
    let tunnel: TunnelController
    let logStore: LogStore

    var tab: FlyxTab = .overview {
        didSet { if oldValue != tab { importReceipt = nil } }
    }
    var importReceipt: AppNotice?
    var diagnosticsSection: DiagnosticsSection = .health
    var notice: AppNotice?
    var incomingSubscription: String?
    var requestedAddedFeedID: String?
    var requestedBackup = false

    private(set) var latencies: [String: NodeLatencyResult] = [:]
    private(set) var favoriteKeys = Set(UserDefaults.standard.stringArray(forKey: "nodeFavorites") ?? []) {
        didSet { favoriteIDs = nil }
    }
    private(set) var testingNodes: Set<String> = []
    private(set) var batchProgress: LatencyBatch.Summary?
    private(set) var batchResult: LatencyBatch.Summary?
    private(set) var bandwidthNodeID: String?
    private(set) var bandwidthProgress: BandwidthTestResult?
    private(set) var bandwidths: [String: BandwidthTestResult] = [:]

    private(set) var isPulling = false
    private(set) var syncing: Set<String> = []
    private typealias SubscriptionTask = Task<SubscriptionImport, Error>
    private var manualDownloads: [String: SubscriptionTask] = [:]
    @ObservationIgnored private var formDownload: SubscriptionTask?
    private(set) var exitInfo: ExitInfo?
    private(set) var exitError: String?
    private(set) var checkingExit = false
    private(set) var siteResults: [String: SiteProbeResult] = [:]
    private(set) var checkingSites: Set<String> = []
    private(set) var siteBatchSize = 0
    @ObservationIgnored private var siteTask: Task<Void, Never>?
    private(set) var customSite: SiteTarget?
    private(set) var domainTrace: DomainTraceResult?
    private(set) var tracingDomain = false
    @ObservationIgnored private var traceTask: Task<Void, Never>?
    private(set) var matrixRows: [NodeMatrixRow] = []
    private(set) var comparisonSelection: [String] = []
    private(set) var comparisonTotal = 0
    private(set) var comparing = false

    private(set) var localLogs: [LogEntry] = []
    private var logsClearedAt = UserDefaults.standard.object(forKey: "logsClearedAt") as? Date ?? .distantPast

    private(set) var updateInfo: AppUpdateInfo?
    private(set) var checkingUpdate = false
    private(set) var updateError: String?
    private(set) var updateCheckedAt: Date?
    private(set) var updateOlderManifest = false
    var updateDismissed = false

    @ObservationIgnored private let updates = UpdateService()
    @ObservationIgnored private var updateTask: Task<AppUpdateLookup, Error>?
    @ObservationIgnored private var updateCheckID: UUID?

    var appVersionString: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var hasAppCores: Bool {
        ProxyEngine.mihomo.isLinked || ProxyEngine.singbox.isLinked || ProxyEngine.xray.isLinked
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
    @ObservationIgnored private let mihomoProbes = MihomoProbeCache()
    private var nodeDiagnostics: NodeDiagnosticCore {
        NodeDiagnosticCore(shared: shared, catalog: activeCatalog, liveMembers: livePolicyMembers, cache: mihomoProbes)
    }
    @ObservationIgnored private lazy var configUpdates: TunnelIPC.ConfigUpdates = .init { [weak self] request in
        guard let self else { return }
        await tunnel.updateConfig(config, request: request)
        if !configUpdates.hasPending, let error = tunnel.updateError {
            notice = AppNotice(title: "隧道配置更新失败", message: error)
        }
    }
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var batchRunID: UUID?
    @ObservationIgnored private var latencyBatch: LatencyBatch?
    @ObservationIgnored private var batchSortSnapshot: [String: NodeLatencyResult]?
    @ObservationIgnored private var batchBuffer: [NodeLatencyResult] = []
    @ObservationIgnored private var batchPublishTask: Task<Void, Never>?
    @ObservationIgnored private var latencyScope = UUID()
    @ObservationIgnored private var singleTests: [String: Task<NodeLatencyResult, Never>] = [:]
    @ObservationIgnored private var bandwidthTask: Task<Void, Never>?
    @ObservationIgnored private var matrixTask: Task<Void, Never>?
    @ObservationIgnored private var bandwidthRunID: UUID?
    @ObservationIgnored private var diagnosticRevision = UUID()

    var activeProfile: ProxyProfile? {
        if let id = matchingSnapshot?.activeNodeID,
           let profile = activeCatalog.node(id: id) {
            return profile
        }
        return activeCatalog.selected
    }

    var activeGroup: PolicyGroup? { activeCatalog.primary }

    var canReadConnections: Bool {
        let live = tunnel.connectionStatus
        return tunnel.isRunning && live.engine == config.engine && live.activeFeedID == config.activeFeedID
    }

    private var matchingSnapshot: TunnelSnapshot.ConnectionStatus? {
        let snapshot = tunnel.connectionStatus
        guard tunnel.isRunning, snapshot.activeFeedID == config.activeFeedID,
              snapshot.activeFeedSyncedAt == config.activeFeed?.syncedAt,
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
        guard let group = activeGroup else { return matchingSnapshot?.activeNodeName ?? activeProfile?.name }
        return resolvedMember(in: group, groups: activeCatalog.groupsByName)
    }

    var displayedProfile: ProxyProfile? {
        if config.mode == .direct { return nil }
        guard activeGroup != nil else { return activeProfile }
        guard let name = displayedNodeName else { return nil }
        return activeCatalog.member(named: name)
    }

    var logs: [LogEntry] {
        (localLogs + tunnel.providerLogs.filter { $0.date > logsClearedAt }).sorted { $0.date < $1.date }
    }

    private var delayURL: URL? { try? DelayTarget(config.delayTestURL).url }

    init() {
        let logStore = LogStore()
        self.logStore = logStore
        do {
            let store = try SharedStore().cachingConfiguration()
            shared = store
            do { config = try store.loadOrCreateConfig() }
            catch { logStore.log(.error, "读取配置失败 · \(error.localizedDescription)") }
        } catch {
            shared = nil
            logStore.log(.error, "无法打开配置目录 · \(error.localizedDescription)")
        }
        tunnel = TunnelController(shared: shared, logs: logStore)
        localLogs = logStore.entries
        tunnel.onRouteChange = { [weak self] in self?.invalidateExitDiagnostics() }
        tunnel.isViewingConnections = { [weak self] in
            self?.tab == .diagnostics && self?.diagnosticsSection == .connections && self?.canReadConnections == true
        }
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
                  let data = try? store.loadFeedBody(for: feed, format: .clash),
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
            adoptConfig((try? store.saveConfig(updated, preservingMode: true)) ?? updated)
        }
    }

    func checkForUpdates(silent: Bool = false) async {
        guard !checkingUpdate, !silent || (updateTask == nil && updateCheckedAt == nil) else { return }
        guard UpdateService.isValidVersion(appVersionString) else {
            if !silent { updateError = "无法识别已安装的版本，请查看发布页。" }
            return
        }
        // Manual checks supersede the startup lookup. A late response cannot undo a cancellation.
        updateTask?.cancel()
        let ticket = UUID()
        let job = Task { [updates, hasAppCores] in try await updates.lookup(hasCore: hasAppCores) }
        updateCheckID = ticket
        updateTask = job
        checkingUpdate = !silent
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        guard updateCheckID == ticket else { return }
        checkingUpdate = false
        updateCheckID = nil
        updateTask = nil
        guard !Task.isCancelled, !job.isCancelled else { return }

        func failure(_ message: String) {
            if !silent { updateError = message }
        }

        switch result {
        case .success(let lookup):
            guard let info = lookup.info else {
                failure("未找到有效的 iOS 版本信息，请稍后重试或查看发布页。")
                return
            }
            let newer = UpdateService.isNewer(currentVersion: appVersionString, currentBuild: appBuildNumber,
                                               latestVersion: info.version, latestBuild: info.buildNumber)
            if lookup.olderManifest && !newer {
                failure("仅获取到旧清单，暂时无法确认最新版本。")
                return
            }
            updateInfo = info
            updateCheckedAt = Date()
            updateOlderManifest = lookup.olderManifest
            updateError = nil
            if !silent { updateDismissed = false }
        case .failure(let error):
            if error is CancellationError { return }
            if case let FlyxMeshError.httpStatus(code) = error {
                failure("检查更新失败（HTTP \(code)），请稍后重试。")
            } else if (error as? URLError)?.code == .timedOut {
                failure("检查更新超时，请检查网络后重试。")
            } else {
                failure("无法检查更新，请检查网络或查看发布页。")
            }
        }
    }

    func cancelUpdateCheck() {
        guard checkingUpdate else { return }
        updateCheckID = nil
        updateTask?.cancel()
        updateTask = nil
        checkingUpdate = false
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

    func retryTunnelUpdate() async {
        guard let failure = tunnel.updateError, tunnel.isRunning else { return }
        let startedAt = tunnel.connectionStatus.startedAt
        await configUpdates.waitUntilIdle()
        guard tunnel.isRunning, tunnel.connectionStatus.startedAt == startedAt,
              tunnel.updateError == failure else { return }
        refreshSharedConfig()
        configUpdates.enqueue(.init(command: .reloadConfig))
        await configUpdates.waitUntilIdle()
    }

    func setEngine(_ engine: ProxyEngine) {
        guard !tunnel.isBusy else { return }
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

    func setOnDemand(_ scope: OnDemandScope) async {
        do {
            if scope != .off, !config.engine.isLinked {
                throw FlyxMeshError.unavailable("未集成 \(config.engine.shortTitle)，请切换内核。")
            }
            try await tunnel.setOnDemand(scope)
        } catch { report(error, title: "按需 VPN 设置失败") }
    }

    func setLocalProxy(_ draft: LocalProxyDraft, expected: ProxySettings) throws {
        guard expected == config.settings else { throw FlyxMeshError.invalid("代理设置已变化，请重新打开。") }
        var next = config
        next.settings = try draft.applying(to: expected, running: tunnel.runtimeExists)
        guard next.settings != expected else { return }
        try commit(next, reload: next.settings.proxyBypass != expected.proxyBypass)
    }

    func setDelayURL(_ input: String, expected: String) throws {
        guard config.delayTestURL == expected else { throw FlyxMeshError.invalid("测速地址已变化，请重新打开。") }
        var next = config
        next.delayTestURL = try DelayTarget(input).value
        guard next.delayTestURL != config.delayTestURL else { return }
        try commit(next)
    }

    func selectNode(_ node: ProxyProfile) {
        guard !tunnel.isBusy, activeCatalog.groups.isEmpty, activeCatalog.node(id: node.id) == node else {
            notice = AppNotice(title: "暂时无法切换", message: "当前状态或节点已变化，请重新选择。")
            return
        }
        FlyxFeedback.tap()
        var next = config
        next.active = node.id
        guard next != config || activeProfile?.id != node.id || tunnel.updateError != nil else { return }
        do { try commit(next, request: .init(command: .switchNode, nodeID: node.id)) }
        catch { report(error, title: "保存配置失败") }
    }

    func activateFeed(_ feed: SubscriptionFeed?) {
        guard !tunnel.isBusy, config.activeFeedID != feed?.id else { return }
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
        guard !tunnel.isBusy, activeCatalog.groupsByName[group.name] == group,
              next.selectGroupMember(member, in: group.name) else {
            notice = AppNotice(title: "暂时无法切换", message: "当前状态或策略组已变化，请重新选择。")
            return
        }
        guard next != config || tunnel.updateError != nil else { return }
        FlyxFeedback.tap()
        do { try commit(next) }
        catch { report(error, title: "保存配置失败") }
    }

    func saveManualNode(_ draft: NodeDraft) throws {
        refreshSharedConfig()
        var next = config
        let profile = try draft.apply(to: &next)
        guard next != config else { return }
        try commit(next, reload: next.activeFeedID == nil, expected: config)
        latencies.removeValue(forKey: profile.id)
        bandwidths.removeValue(forKey: profile.id)
        logStore.log(.info, draft.saveCopy ? "已保存手动节点副本" : "已保存手动节点")
    }

    func previewLocalImport(_ text: String, offline: Bool, format: SubscriptionFormat?, name: String) async throws -> LocalImportPlan {
        refreshSharedConfig()
        let source = config
        let storage = shared
        let job = Task.detached(priority: .userInitiated) {
            if !offline { return try LocalImportPlan.shares(text, source: source) }
            return try LocalImportPlan.offline(text, source: source, format: format, name: name) { id, format in
                guard let feed = source.feeds.first(where: { $0.id == id }) else { return nil }
                return try storage?.loadFeedBody(for: feed, format: format)
            }
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    func saveLocalImport(_ plan: LocalImportPlan, activate: Bool) async throws {
        refreshSharedConfig()
        guard let shared else { throw FlyxMeshError.unavailable("无法打开配置目录。") }
        guard plan.isCurrent(in: config) else { throw FlyxMeshError.invalid("配置已变化，请重新预览。") }
        let previous = config
        let next = try await Task.detached(priority: .userInitiated) {
            try plan.applying(to: previous, activate: activate)
        }.value
        try Task.checkCancellation()
        guard plan.isCurrent(in: config) else { throw FlyxMeshError.invalid("配置已变化，请重新预览。") }
        let reload = next.activeFeedID == plan.subscription?.feed.id && plan.compatible > 0
        guard !reload || !tunnel.isBusy else { throw FlyxMeshError.unavailable("代理切换中，请稍后重试。") }
        do {
            try plan.subscription?.saveBodies(to: shared)
            try commit(next, reload: reload, expected: previous)
        } catch {
            // Offline plans only create a brand-new UUID. Don't leave a
            // credential-bearing document behind if the config write fails.
            if let id = plan.subscription?.feed.id, !previous.feeds.contains(where: { $0.id == id }) {
                try? shared.removeFeedBodies(feedID: id)
            }
            throw error
        }
        let title = plan.subscription == nil ? "已新增 \(plan.count) 个手动节点" : "已导入离线订阅 · \(plan.count) 个节点"
        logStore.log(.info, title)
        let detail = next.activeFeedID != previous.activeFeedID ? "已设为当前来源" :
            next.activeFeedID == plan.subscription?.feed.id ? "可在节点列表中查看" : "当前来源和线路未变"
        importReceipt = AppNotice(title: title, message: detail)
        FlyxFeedback.completed()
    }

    func isFavorite(_ node: ProxyProfile) -> Bool {
        favoriteKeys.contains(node.favoriteKey(for: config.engine))
    }

    func toggleFavorite(_ node: ProxyProfile) {
        guard node.feed == (config.activeFeedID ?? ""), config.profiles.contains(node) else { return }
        let key = node.favoriteKey(for: config.engine)
        if !favoriteKeys.insert(key).inserted { favoriteKeys.remove(key) }
        UserDefaults.standard.set(favoriteKeys.sorted(), forKey: "nodeFavorites")
        FlyxFeedback.tap()
    }

    private func removeFavorites(_ nodes: [ProxyProfile]) {
        guard !favoriteKeys.isEmpty else { return }
        let keys = nodes.flatMap { node in ProxyEngine.allCases.map { node.favoriteKey(for: $0) } }
        favoriteKeys.subtract(keys)
        UserDefaults.standard.set(favoriteKeys.sorted(), forKey: "nodeFavorites")
    }

    func deleteNode(_ node: ProxyProfile) {
        refreshSharedConfig()
        guard node.feed.isEmpty, activeProfiles.contains(node) else {
            notice = AppNotice(title: "节点已变化", message: "请重新选择要删除的节点。")
            return
        }
        if bandwidthNodeID == node.id { cancelBandwidth() }
        var next = config
        next.profiles.removeAll { $0 == node }
        if next.active == node.id { next.activateFeed(next.activeFeedID) }
        do { try commit(next, expected: config) }
        catch { report(error, title: "删除节点失败"); return }
        removeFavorites([node])
        latencies.removeValue(forKey: node.id)
        bandwidths.removeValue(forKey: node.id)
    }

    func ping(_ node: ProxyProfile) async {
        guard !testingNodes.contains(node.id), activeCatalog.node(id: node.id) == node,
              let url = checkedDelayURL() else { return }
        let scope = latencyScope
        let engine = config.engine
        let task = Task { await measure(node, engine: engine, url: url) }
        singleTests[node.id] = task
        testingNodes.insert(node.id)
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard scope == latencyScope else { return }
        singleTests[node.id] = nil
        testingNodes.remove(node.id)
        guard !Task.isCancelled, !task.isCancelled else { return }
        latencies[node.id] = result
        latencyBatch?.record(result)
        if batchTask == nil { batchResult = latencyBatch?.summary }
        else { batchProgress = latencyBatch?.summary }
        FlyxFeedback.completed(result.error == nil)
    }

    func testBatch(_ profiles: [ProxyProfile]) {
        guard batchTask == nil else { return }
        let source = activeCatalog
        var seen = Set<String>()
        let pending = profiles.filter {
            !testingNodes.contains($0.id) && source.node(id: $0.id) == $0 && seen.insert($0.id).inserted
        }
        startBatch(pending, restarting: false)
    }

    func resumeBatch() {
        guard batchTask == nil, let ids = latencyBatch?.nextIDs else { return }
        let source = activeCatalog
        let pending = ids.compactMap { testingNodes.contains($0) ? nil : source.node(id: $0) }
        startBatch(pending, restarting: true)
    }

    func dismissBatch() {
        guard batchTask == nil else { return }
        latencyBatch = nil
        batchResult = nil
    }

    private func startBatch(_ profiles: [ProxyProfile], restarting: Bool) {
        guard !profiles.isEmpty, let url = checkedDelayURL() else { return }
        let ids = profiles.map(\.id)
        if restarting { latencyBatch?.restart(ids) }
        else { latencyBatch = LatencyBatch(ids: ids) }
        let engine = config.engine
        let runID = UUID()
        batchRunID = runID
        batchSortSnapshot = latencies
        batchProgress = latencyBatch?.summary
        batchResult = nil
        testingNodes.formUnion(ids)
        batchTask = Task {
            guard !Task.isCancelled, batchRunID == runID else { return }
            await withTaskGroup(of: NodeLatencyResult.self) { group in
                var remaining = profiles.makeIterator()
                for _ in 0..<min(4, profiles.count) {
                    if let profile = remaining.next() {
                        group.addTask { await self.measure(profile, engine: engine, url: url) }
                    }
                }
                for await result in group {
                    guard !Task.isCancelled, batchRunID == runID else {
                        group.cancelAll()
                        break
                    }
                    batchBuffer.append(result)
                    if batchPublishTask == nil {
                        batchPublishTask = Task {
                            try? await Task.sleep(for: .milliseconds(100))
                            guard !Task.isCancelled, batchRunID == runID else { return }
                            publishBatch()
                        }
                    }
                    if let next = remaining.next() {
                        group.addTask { await self.measure(next, engine: engine, url: url) }
                    }
                }
            }
            guard batchRunID == runID else { return }
            finishBatch()
            FlyxFeedback.completed()
        }
    }

    private func publishBatch() {
        batchPublishTask = nil
        for result in batchBuffer {
            testingNodes.remove(result.profileID)
            latencies[result.profileID] = result
            latencyBatch?.record(result)
        }
        batchBuffer.removeAll(keepingCapacity: true)
        batchProgress = latencyBatch?.summary
    }

    private func finishBatch() {
        batchPublishTask?.cancel()
        publishBatch()
        batchRunID = nil
        batchSortSnapshot = nil
        batchTask = nil
        testingNodes = Set(singleTests.keys)
        batchResult = latencyBatch?.summary
        batchProgress = nil
    }

    func cancelBatch() {
        guard let batchTask else { return }
        batchTask.cancel()
        // Native probes can finish after cancellation. Relinquish their
        // ownership immediately so the next pass need not wait for a timeout.
        finishBatch()
    }

    private func invalidateLatencyTests() {
        latencyScope = UUID()
        for task in singleTests.values { task.cancel() }
        singleTests.removeAll()
        batchBuffer.removeAll()
        cancelBatch()
        dismissBatch()
        testingNodes.removeAll()
    }

    private func checkedDelayURL() -> URL? {
        guard let delayURL else {
            report(FlyxMeshError.invalid("请在订阅页设置有效的公网测速地址。"), title: "测速地址无效")
            return nil
        }
        return delayURL
    }

    private func measure(_ profile: ProxyProfile, engine: ProxyEngine, url: URL) async -> NodeLatencyResult {
        let timeoutMS = 8_000
        let cancelled = NodeLatencyResult(profileID: profile.id, error: "已取消")
        guard !Task.isCancelled else { return cancelled }
        if engine == .mihomo, !configUpdates.hasPending, tunnel.updateError == nil,
           let token = activeCatalog.probeToken(for: profile),
           let live = await tunnel.testDelay(profile, engine: engine, token: token, url: url, timeoutMS: timeoutMS) {
            return live
        }
        guard !Task.isCancelled else { return cancelled }
        return await nodeDiagnostics.testDelay(profile, engine: engine, url: url, timeoutMS: timeoutMS)
    }

    func testBandwidth(_ profile: ProxyProfile) {
        guard bandwidthTask == nil, activeCatalog.node(id: profile.id) == profile else { return }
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
                if bandwidthRunID == runID { clearBandwidth() }
            }
            do {
                try Task.checkCancellation()
                let result = try await core.run(profile, engine: engine) { service in
                    try await service.runBandwidthTest(profile: profile, onProgress: onProgress)
                }
                try Task.checkCancellation()
                guard bandwidthRunID == runID else { return }
                bandwidths[profile.id] = result
                FlyxFeedback.completed()
            } catch {
                if !Task.isCancelled { report(error, title: "带宽测试失败") }
            }
        }
    }

    private func clearBandwidth() {
        bandwidthNodeID = nil
        bandwidthProgress = nil
        bandwidthTask = nil
        bandwidthRunID = nil
    }

    func cancelBandwidth() {
        bandwidthTask?.cancel()
        clearBandwidth()
    }

    func hasSubscriptionConfig(feedID: String, format: SubscriptionFormat) -> Bool {
        guard let feed = config.feeds.first(where: { $0.id == feedID }) else { return false }
        return shared?.hasFeedBody(for: feed, format: format) == true
    }

    func canCancelSync(_ feed: SubscriptionFeed) -> Bool { manualDownloads[feed.id] != nil }
    func cancelSync(_ feed: SubscriptionFeed) { manualDownloads[feed.id]?.cancel() }
    func cancelPull() { formDownload?.cancel() }

    private func download(_ url: String, format: SubscriptionFormat?, previous: SubscriptionFeed? = nil,
                          fromForm: Bool, manual: Bool = true) async throws -> SubscriptionImport {
        try Task.checkCancellation()
        let request = Task { [subscriptions] in
            try await subscriptions.pull(url, format: format, existingFeed: previous)
        }
        if fromForm { formDownload = request }
        if manual, let previous { manualDownloads[previous.id] = request }
        defer {
            if fromForm { formDownload = nil }
            if manual, let previous { manualDownloads.removeValue(forKey: previous.id) }
        }
        let result = await withTaskCancellationHandler {
            await request.result
        } onCancel: { request.cancel() }
        guard !Task.isCancelled, !request.isCancelled else { throw CancellationError() }
        do { return try result.get() }
        catch is CancellationError { throw CancellationError() }
        catch { throw FlyxMeshError.invalid(SubscriptionService.failureMessage(error)) }
    }

    // Merge all manual and scheduled refreshes through the same guarded save.
    private func refreshFeed(_ feed: SubscriptionFeed, url: String, format: SubscriptionFormat?, fromForm: Bool,
                             manual: Bool = true, downloaded: SubscriptionImport? = nil) async throws -> SubscriptionFeed {
        guard config.canSync(feed) else { throw FlyxMeshError.invalid("订阅已变化，请重新同步。") }
        guard syncing.insert(feed.id).inserted else { throw FlyxMeshError.invalid("此订阅正在同步。") }
        defer { syncing.remove(feed.id) }
        do {
            let result: SubscriptionImport
            if let downloaded, downloaded.feed.id == feed.id {
                result = downloaded
            } else {
                // Profiles from a restored backup use the original feed ID as a namespace.
                result = try await download(url, format: format, previous: feed, fromForm: fromForm, manual: manual)
            }
            try Task.checkCancellation()
            refreshSharedConfig()
            guard config.canSync(feed) else { throw FlyxMeshError.invalid("订阅已变化，请重新同步。") }
            try apply(result, activateIfNeeded: false)
            if manual { FlyxFeedback.completed() }
            return result.feed
        } catch {
            guard !(error is CancellationError), !Task.isCancelled else { throw CancellationError() }
            do {
                if let latest = try shared?.recordSyncFailure(for: feed, message: error.localizedDescription) {
                    adoptConfig(latest)
                } else { refreshSharedConfig() }
            } catch {
                logStore.log(.warning, "同步状态未能保存 · \(LogStore.redact(error.localizedDescription))")
            }
            throw error
        }
    }

    @discardableResult
    func pullSubscription(_ url: String, format: SubscriptionFormat?) async throws -> SubscriptionFeed {
        guard !isPulling else { throw FlyxMeshError.invalid("已有订阅正在拉取。") }
        isPulling = true
        defer { isPulling = false }
        let initialFeeds = config.feeds
        let firstSource = config.hasNoSources && !tunnel.runtimeExists
        if let id = SubscriptionPreview(url, format: format, feeds: initialFeeds)?.existingID,
           let previous = initialFeeds.first(where: { $0.id == id }) {
            return try await refreshFeed(previous, url: url, format: format, fromForm: true)
        }
        let result = try await download(url, format: format, fromForm: true)
        try Task.checkCancellation()
        refreshSharedConfig()
        if let existing = initialFeeds.first(where: { $0.id == result.feed.id || $0.url == result.feed.url }) {
            guard existing.url == result.feed.url else { throw FlyxMeshError.invalid("订阅已变化，请重新同步。") }
            return try await refreshFeed(existing, url: url, format: format, fromForm: true, downloaded: result)
        }
        guard !syncing.contains(result.feed.id),
              !config.feeds.contains(where: { $0.id == result.feed.id || $0.url == result.feed.url }) else {
            throw FlyxMeshError.invalid("订阅已变化，请重新同步。")
        }
        try apply(result, activateIfNeeded: firstSource && !tunnel.runtimeExists)
        FlyxFeedback.completed()
        return result.feed
    }

    func sync(_ feed: SubscriptionFeed, reportFailure: Bool = true) async {
        guard let url = feed.url, !syncing.contains(feed.id), config.canSync(feed) else { return }
        let format: SubscriptionFormat? = feed.kind == "flyx" ? .pxlocal : SubscriptionFormat(rawValue: feed.kind)
        do {
            _ = try await refreshFeed(feed, url: url, format: format, fromForm: false, manual: reportFailure)
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, config.canSync(feed) else { return }
            if reportFailure { report(error, title: "订阅同步失败") }
            else { logStore.log(.warning, "自动同步失败 · \(LogStore.redact(error.localizedDescription))") }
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
        guard config.feeds.first(where: { $0.id == feed.id })?.excludeKeywords == feed.excludeKeywords else {
            throw FlyxMeshError.invalid("订阅或过滤条件已变更，请重新打开节点过滤。")
        }
        var next = config
        try next.setExcludeKeywords(keywords, forFeedID: feed.id)
        guard next != config else { return }
        try commit(next, reload: next.activeFeedID == feed.id)
    }

    func deleteFeed(_ feed: SubscriptionFeed) {
        refreshSharedConfig()
        let removed = config.profiles.filter { $0.feed == feed.id }
        do {
            var next = config
            try next.removeFeed(feed)
            try commit(next, reload: config.activeFeedID == feed.id, expected: config)
            removeFavorites(removed)
            for node in removed {
                latencies.removeValue(forKey: node.id)
                bandwidths.removeValue(forKey: node.id)
            }
            try shared?.removeFeedBodies(feedID: feed.id)
        } catch { report(error, title: "删除订阅失败") }
    }

    func backup(includeSecrets: Bool) async throws -> Data {
        let current = config
        return try await Task.detached(priority: .userInitiated) {
            do {
                return try ConfigBackup(config: current, includeSecrets: includeSecrets).encoded()
            } catch FlyxMeshError.invalid("Backup exceeds 2 MiB") {
                throw FlyxMeshError.invalid("备份超过 2 MiB，请减少内容后重试。")
            } catch {
                throw FlyxMeshError.invalid("无法创建备份，请检查当前配置。")
            }
        }.value
    }

    func previewBackup(_ url: URL) async throws -> BackupPlan {
        refreshSharedConfig()
        let current = config
        let running = tunnel.runtimeExists
        return try await Task.detached(priority: .userInitiated) {
            do {
                let data = try FlyxFormat.readFile(url, maxBytes: 2 << 20)
                return try BackupPlan(backup: ConfigBackup.decode(data), current: current, isRunning: running)
            } catch FlyxMeshError.invalid("文件超过大小限制。") {
                throw FlyxMeshError.invalid("备份文件不能超过 2 MiB。")
            } catch FlyxMeshError.invalid("Unsupported backup format or version") {
                throw FlyxMeshError.invalid("不支持此备份格式或版本。")
            } catch FlyxMeshError.invalid("Manual node ID conflicts with an existing subscription node") {
                throw FlyxMeshError.invalid("备份中的手动节点 ID 与现有订阅节点冲突。")
            } catch {
                // Don't forward file names, JSON fragments or credential-bearing errors to the log.
                throw FlyxMeshError.invalid("无法读取备份，请检查文件格式和配置。当前设置未更改。")
            }
        }.value
    }

    func restoreBackup(_ plan: BackupPlan, syncNewFeeds: Bool) throws -> AppNotice {
        let summary = plan.summary
        let next = try plan.applying(to: config, isRunning: tunnel.runtimeExists, syncNewFeeds: syncNewFeeds)
        let pending = syncNewFeeds ? Array(next.feeds.dropFirst(config.feeds.count)) : []
        try commit(next, expected: config)
        let ports = summary.portsKeptRunning ? " 运行中的监听端口已保留。" : ""
        let skipped = summary.skippedOfflineFeeds == 0 ? "" : " 跳过 \(summary.skippedOfflineFeeds) 个本机不存在的离线订阅。"
        let manual = summary.feedsAdded > 0 && !syncNewFeeds ? " 新增订阅已暂停自动同步，可稍后手动同步。" : ""
        logStore.log(.info, "已导入 flyxmesh-backup v1")
        Task {
            for feed in pending { await sync(feed, reportFailure: false) }
        }
        return AppNotice(title: "已导入配置",
                         message: "恢复 \(summary.customRules) 条规则、\(summary.profiles) 个手动节点，新增 \(summary.feedsAdded) 个订阅。\(skipped)\(ports)\(manual)")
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

    func saveRule(_ rule: CustomRule, editing: Bool, pin: Bool) throws {
        var next = config
        next.customRules = try RulePlacement.applying(rule, to: config.customRules, editing: editing, pin: pin)
        try commit(next)
    }

    func quickRule(_ plan: QuickRulePlan, action: RuleAction) throws {
        var next = config
        next.customRules = try plan.applying(to: config.customRules, action: action)
        guard next.customRules != config.customRules else { return }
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

    func setFeedRuleDisabled(_ disabled: Bool, rule: FeedRule, feedID: String) {
        guard config.activeFeedID == feedID, config.activeFeed?.rules.contains(rule) == true else {
            report(FlyxMeshError.invalid("订阅规则已变更，请重新选择。"), title: "无法更新规则")
            return
        }
        updateConfig { $0.setFeedRuleDisabled(disabled, rule: rule, feedID: feedID) }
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
        cancelSiteChecks()
        exitInfo = nil
        exitError = nil
        siteResults = [:]
        resetDomainTrace()
    }

    func probeCustom(_ input: String) throws {
        guard let url = FlyxFormat.webURL(input), let host = url.host,
              url.port.map({ (1...65535).contains($0) }) ?? true else {
            throw FlyxMeshError.invalid("请输入不含凭据的 HTTP 或 HTTPS 地址。")
        }
        guard siteTask == nil else { return }
        let target = SiteTarget(id: "custom", name: host, url: url)
        if customSite != target { siteResults.removeValue(forKey: target.id) }
        customSite = target
        probe([target])
    }

    func removeCustomSite() {
        guard let site = customSite, !checkingSites.contains(site.id) else { return }
        siteResults.removeValue(forKey: site.id)
        customSite = nil
    }

    func cancelSiteChecks() {
        siteTask?.cancel()
        siteTask = nil
        checkingSites.removeAll()
        siteBatchSize = 0
    }

    func probe(_ targets: [SiteTarget]) {
        guard siteTask == nil, !targets.isEmpty else { return }
        let revision = diagnosticRevision
        let requiresTunnel = tunnel.runtimeExists
        checkingSites = Set(targets.map(\.id))
        siteBatchSize = checkingSites.count
        siteTask = Task {
            defer {
                if !Task.isCancelled {
                    checkingSites.removeAll()
                    siteBatchSize = 0
                    siteTask = nil
                }
            }
            let port: UInt16?
            do {
                try await prepareDiagnostics()
                guard !Task.isCancelled, revision == diagnosticRevision else { return }
                port = try tunnel.snapshot.exitProbePort(requireTunnel: requiresTunnel)
            } catch {
                if !Task.isCancelled { report(error, title: "无法检测") }
                return
            }
            let service = diagnostics
            let engine = RuleEngine(config: config)
            let node = displayedNodeName
            await withTaskGroup(of: SiteProbeResult.self) { group in
                for target in targets {
                    group.addTask {
                        await service.probeSite(target: target, viaLocalProxyPort: port, ruleEngine: engine, activeNodeName: node)
                    }
                }
                for await result in group {
                    guard !Task.isCancelled, revision == diagnosticRevision else { break }
                    siteResults[result.id] = result
                    checkingSites.remove(result.id)
                }
            }
            if !Task.isCancelled { FlyxFeedback.completed(targets.allSatisfy { siteResults[$0.id]?.state == .ok }) }
        }
    }

    func resetDomainTrace() {
        traceTask?.cancel()
        traceTask = nil
        tracingDomain = false
        domainTrace = nil
    }

    func traceDomain(_ input: String) {
        guard !tracingDomain else { return }
        tracingDomain = true
        domainTrace = nil
        let revision = diagnosticRevision
        traceTask = Task {
            defer {
                if !Task.isCancelled {
                    tracingDomain = false
                    traceTask = nil
                }
            }
            do { try await prepareDiagnostics() }
            catch {
                if !Task.isCancelled { report(error, title: "无法追踪域名") }
                return
            }
            guard !Task.isCancelled, revision == diagnosticRevision else { return }
            let port = tunnel.isRunning ? tunnel.snapshot.localProxyPort : nil
            var runningConfig = config
            if let profile = activeProfile { runningConfig.active = profile.id }
            let result = await diagnostics.traceDomain(input, config: runningConfig, localProxyPort: port, liveMembers: livePolicyMembers)
            guard !Task.isCancelled, revision == diagnosticRevision else { return }
            domainTrace = result
            FlyxFeedback.completed(result.ok)
        }
    }

    func setComparisonSelection(_ ids: [String]) {
        guard !comparing else { return }
        let source = activeCatalog
        var seen = Set<String>()
        var selection: [String] = []
        for id in ids where source.node(id: id) != nil && seen.insert(id).inserted {
            selection.append(id)
            if selection.count == NodeMatrixRow.limit { break }
        }
        comparisonSelection = selection
    }

    func compare() {
        guard !comparing else { return }
        let nodes = comparisonSelection.compactMap(activeCatalog.node(id:))
        guard !nodes.isEmpty else { return }
        comparisonTotal = nodes.count
        comparing = true
        matrixRows = []
        let core = nodeDiagnostics
        let engine = config.engine
        matrixTask = Task {
            guard !Task.isCancelled else { return }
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
            guard !Task.isCancelled else { return }
            comparing = false
            matrixTask = nil
            FlyxFeedback.completed(matrixRows.contains { $0.summary.passed > 0 })
        }
    }

    func cancelComparison() {
        matrixTask?.cancel()
        matrixTask = nil
        comparing = false
    }

    func refreshLogs() async {
        await tunnel.refresh(includeConnections: false, includeLogs: true)
        localLogs = logStore.entries
    }

    func clearLogs() {
        let cutoff = Date()
        logStore.clear(through: cutoff)
        localLogs = logStore.entries
        // An earlier IPC read may still be in flight when the user clears the log.
        logsClearedAt = cutoff
        UserDefaults.standard.set(cutoff, forKey: "logsClearedAt")
        Task {
            do { try await tunnel.clearProviderLogs(through: cutoff) }
            catch {
                guard logsClearedAt == cutoff else { return }
                notice = AppNotice(title: "未收到隧道清理回执", message: "应用日志已清空。隧道内的旧记录已从列表隐藏，可能仍保留到本次连接结束。")
            }
        }
    }

    func logReportHeader() -> String {
        let simulator = tunnel.isSimulatorLocalMode ? " · 模拟器" : ""
        return "FlyxMesh iOS \(appVersionString)\(simulator)\n" +
            "\(config.engine.title) · \(config.mode.title) · \(tunnel.connectionStatus.state.title)"
    }

    private func apply(_ result: SubscriptionImport, activateIfNeeded: Bool) throws {
        guard let shared else { throw FlyxMeshError.unavailable("无法打开订阅存储目录。") }
        var next = config
        var replacements: [String: String] = [:]
        let trackFavorites = !favoriteKeys.isEmpty
        guard result.applyDownload(to: &next, allowFirstSource: activateIfNeeded, store: shared, onReplacement: { old, updated in
            if trackFavorites { replacements[old] = updated }
        }) else {
            let message = next.feeds.first { $0.id == result.feed.id }?.syncError
            throw FlyxMeshError.invalid(message ?? "部分格式同步失败，已保留上次成功的订阅。")
        }
        try result.validateCandidate(next)
        try commit(next, reload: next.activeFeedID == result.feed.id, expected: config, download: result)
        let favorites = ProxyProfile.remapFavorites(favoriteKeys, feed: result.feed.id, replacements: replacements)
        if favorites != favoriteKeys {
            favoriteKeys = favorites
            UserDefaults.standard.set(favorites.sorted(), forKey: "nodeFavorites")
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

    private func commit(_ next: AppConfig, reload: Bool = true, expected: AppConfig? = nil,
                        request: TunnelIPC.Request = .init(command: .reloadConfig),
                        download: SubscriptionImport? = nil) throws {
        guard let shared else { throw FlyxMeshError.unavailable("无法打开配置目录。") }
        // Older saved profiles do not include dialer metadata. Validate the
        // original documents too, before persisting a new filter or backup.
        for feed in next.feeds where !feed.excludeKeywords.isEmpty {
            guard let old = config.feeds.first(where: { $0.id == feed.id }),
                  old.excludeKeywords != feed.excludeKeywords else { continue }
            if let yaml = try shared.loadFeedBody(for: feed, format: .clash) {
                _ = try MihomoConfigCompiler.compile(config: next, clashYAML: yaml, feed: feed,
                                                     controllerPort: next.settings.httpPort == 9090 ? 9091 : 9090)
            }
            if let json = try shared.loadFeedBody(for: feed, format: .singbox) {
                _ = try SingboxConfigCompiler.compile(config: next, singboxJSON: json, feed: feed)
            }
        }
        let saved = try shared.saveConfig(next, preservingMode: next.mode == config.mode, ifUnchanged: expected,
                                          download: download)
        adoptConfig(saved)
        reloadProxyWidgets()
        if reload { configUpdates.enqueue(request) }
    }

    private func adoptConfig(_ next: AppConfig) {
        #if targetEnvironment(simulator)
        if next != config { simulatorConfigRevision = UUID() }
        #endif
        let previous = activeCatalog
        let updated = previous.rebased(to: next) ?? ActiveNodeCatalog(config: next)
        if next.engine != config.engine || updated.selected != previous.selected ||
            next.activeFeedID != config.activeFeedID || next.selectedGroup != config.selectedGroup ||
            next.groupSelections != config.groupSelections || next.mode != config.mode ||
            next.ruleFallback != config.ruleFallback || next.customRules != config.customRules ||
            next.disabledFeedRules != config.disabledFeedRules ||
            next.activeFeed?.ignoringSyncNotice != config.activeFeed?.ignoringSyncNotice ||
            next.settings.proxyBypass != config.settings.proxyBypass || next.xrayGroups != config.xrayGroups {
            invalidateExitDiagnostics()
        }
        let sourceChanged = next.engine != config.engine || next.activeFeedID != config.activeFeedID
        let relayChanged = next.groupSelections != config.groupSelections &&
            activeCatalog.profiles.contains { !$0.isStandalone }
        let catalogChanged = sourceChanged || relayChanged || next.activeFeed?.bodyRevision != config.activeFeed?.bodyRevision ||
            (next.profiles != config.profiles || next.activeFeed?.ignoringSyncNotice != config.activeFeed?.ignoringSyncNotice)
            && (updated.profiles != previous.profiles || updated.groups != previous.groups)
        if catalogChanged {
            cancelBandwidth()
            cancelComparison()
            matrixRows = []
            comparisonTotal = 0
            comparisonSelection = sourceChanged ? [] : comparisonSelection.filter { updated.node(id: $0) != nil }
        }
        if sourceChanged { tunnel.resetConnectionHistory() }
        if catalogChanged || next.delayTestURL != config.delayTestURL { invalidateLatencyTests() }
        if next.profiles != config.profiles || next.feeds != config.feeds { excludedCounts.removeAll() }
        if next.profiles != config.profiles {
            feedCounts = nil
            let profiles = Dictionary(next.profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let kept = Set(config.profiles.filter { $0 == profiles[$0.id] }.map(\.id))
            latencies = latencies.filter { kept.contains($0.key) }
            bandwidths = bandwidths.filter { kept.contains($0.key) }
        }
        if next.engine != config.engine {
            latencies = [:]
            bandwidths = [:]
        } else if catalogChanged && (!latencies.isEmpty || !bandwidths.isEmpty) {
            // An unchanged exit can depend on a relay whose credentials or
            // selected policy changed. Keep independent measurements.
            let relayed = Set(activeCatalog.profiles.lazy.filter { !$0.isStandalone }.map(\.id))
            if !relayed.isEmpty {
                latencies = latencies.filter { !relayed.contains($0.key) }
                bandwidths = bandwidths.filter { !relayed.contains($0.key) }
            }
        }
        if next.delayTestURL != config.delayTestURL {
            latencies = [:]
        }
        if previous.indexID != updated.indexID {
            searchIndex = nil
            pendingSearch = nil
            favoriteIDs = nil
            recentNodes = nil
        }
        cachedFailoverPlan = nil
        catalog = updated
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
                guard config.feeds.contains(where: { $0.id == feed.id && $0.autoSync }) else { continue }
                await sync(feed, reportFailure: false)
            }
            do { try await Task.sleep(for: .seconds(60)) }
            catch { return }
        }
    }

    #if targetEnvironment(simulator)
    @ObservationIgnored private var simulatorConfigRevision = UUID()

    private func runSimulatorFailover() async {
        var failure: (revision: UUID, startedAt: Date?)?
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(30)) }
            catch { return }
            guard config.autoFailover, simulatorReady else {
                failure = nil
                continue
            }
            let revision = simulatorConfigRevision
            let startedAt = tunnel.snapshot.startedAt
            let previous = failure?.revision == revision && failure?.startedAt == startedAt
            let plan = failoverPlan
            let result = await plan.evaluate(afterFailure: previous) { [weak self] node, url in
                guard let self, await self.simulatorCanProbe(revision, startedAt) else { return nil }
                let attempt = await self.diagnostics.testNodeLatency(profile: node, delayTestURL: url, timeout: 5)
                return attempt.error == nil ? true : (attempt.latencyMS == nil ? false : nil)
            }
            failure = nil
            guard !Task.isCancelled, simulatorCanProbe(revision, startedAt) else { continue }
            switch result {
            case .reset: break
            case .failed: failure = (revision, startedAt)
            case .use(let node):
                var next = config
                next.active = node.id
                do {
                    try commit(next, reload: false, expected: config)
                    await tunnel.updateConfig(next)
                    if tunnel.isRunning, tunnel.snapshot.activeNodeID == node.id {
                        logStore.log(.warning, "自动故障转移已切换节点")
                    }
                } catch { logStore.log(.warning, "故障转移未应用，当前配置已变化或无法保存") }
            }
        }
    }

    private var simulatorReady: Bool {
        tunnel.isRunning && !configUpdates.hasPending && tunnel.snapshot.activeNodeID == activeCatalog.selected?.id &&
            tunnel.snapshot.engine == config.engine && tunnel.snapshot.mode == config.mode &&
            tunnel.snapshot.activeFeedID == config.activeFeedID
    }

    private func simulatorCanProbe(_ revision: UUID, _ startedAt: Date?) -> Bool {
        revision == simulatorConfigRevision && startedAt == tunnel.snapshot.startedAt && simulatorReady
    }
    #endif
}
