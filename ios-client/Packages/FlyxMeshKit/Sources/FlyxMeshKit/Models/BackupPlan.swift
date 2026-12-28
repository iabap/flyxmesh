import Foundation

/// A validated merge. Views can render counts without receiving any endpoint or credential values.
public struct BackupPlan: Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let engine: ProxyEngine
        public let mode: RoutingMode
        public let manual: Int
        public let feeds: Int
        public let rules: Int
        public let httpPort: Int
        public let socksPort: Int
        public let fallback: RuleFallback
        public let bypass: Int
        public let autoFailover: Bool
        public let interruptOnSwitch: Bool
        public let delayPreset: DelayTestPreset?
        public let insecure: Bool

        init(_ config: AppConfig, target: DelayTarget?) {
            engine = config.engine
            mode = config.mode
            manual = config.profiles.filter { $0.feed.isEmpty }.count
            feeds = config.feeds.count
            rules = config.customRules.count
            httpPort = config.settings.httpPort
            socksPort = config.settings.socksPort
            fallback = config.ruleFallback
            bypass = config.settings.proxyBypass.split(separator: ";").count
            autoFailover = config.autoFailover
            interruptOnSwitch = config.interruptOnSwitch
            delayPreset = target?.preset
            insecure = target?.insecure == true
        }
    }

    private let original: AppConfig
    private let candidate: AppConfig
    public let before: Snapshot
    public let after: Snapshot
    public let running: Bool
    public let includesSecrets: Bool
    public let exportedAt: Date?
    public let rulesChanged: Bool
    public let manualChanged: Bool
    public let feedsChanged: Bool
    public let bypassChanged: Bool
    public let delayChanged: Bool
    public let summary: BackupRestoreSummary
    public let hasDesktopDNS: Bool

    public init(backup: ConfigBackup, current: AppConfig, isRunning: Bool) throws {
        var next = current
        summary = try backup.restore(into: &next, isRunning: isRunning)
        original = current
        candidate = next
        let oldTarget = try? DelayTarget(current.delayTestURL)
        let newTarget = try? DelayTarget(next.delayTestURL)
        before = Snapshot(current, target: oldTarget)
        after = Snapshot(next, target: newTarget)
        delayChanged = oldTarget?.url != newTarget?.url
        bypassChanged = current.settings.proxyBypass != next.settings.proxyBypass
        running = isRunning
        includesSecrets = backup.includesSecrets
        exportedAt = backup.exportedAt.timeIntervalSince1970 > -62_135_596_800 ? backup.exportedAt : nil
        rulesChanged = current.customRules != next.customRules
        manualChanged = summary.profiles > 0 && current.profiles != next.profiles
        feedsChanged = current.feeds != next.feeds
        hasDesktopDNS = backup.data.feeds?.contains { $0.useSubscriptionDNS == true } == true
    }

    public func isCurrent(_ current: AppConfig, isRunning: Bool) -> Bool {
        running == isRunning && original == current
    }

    public func applying(to current: AppConfig, isRunning: Bool, syncNewFeeds: Bool) throws -> AppConfig {
        guard isCurrent(current, isRunning: isRunning) else {
            throw FlyxMeshError.invalid("本机配置或运行状态已变化，请重新预览备份。")
        }
        guard !syncNewFeeds && summary.feedsAdded > 0 else { return candidate }
        var next = candidate
        for index in original.feeds.count..<next.feeds.count { next.feeds[index].autoSync = false }
        return next
    }
}
