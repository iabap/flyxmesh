import Foundation

/// A single-node failover is independent of a subscription's group choices.
public struct FailoverPlan: Sendable {
    public enum Outcome: Equatable, Sendable {
        case reset
        case failed
        case use(ProxyProfile)
    }

    private let active: ProxyProfile?
    public let candidates: [ProxyProfile]
    public let url: URL?
    public let description: String
    private let enabled: Bool

    public init(config: AppConfig, supports: (ProxyProfile) -> Bool = { _ in true }) {
        let grouped = !config.activePolicyGroups.isEmpty
        let profiles = grouped || config.mode == .direct ? [] : config.activeProfiles
        let active = config.selectedProfile(in: profiles, sourceID: config.activeFeedID ?? "")
        self.init(config: config, active: active, profiles: profiles, grouped: grouped, supports: supports)
    }

    public init(catalog: ActiveNodeCatalog, supports: (ProxyProfile) -> Bool = { _ in true }) {
        self.init(config: catalog.config, active: catalog.selected, profiles: catalog.profiles,
                  grouped: !catalog.groups.isEmpty, supports: supports)
    }

    private init(config: AppConfig, active: ProxyProfile?, profiles: [ProxyProfile], grouped: Bool,
                 supports: (ProxyProfile) -> Bool) {
        enabled = config.autoFailover
        url = try? DelayTarget(config.delayTestURL).url
        self.active = active
        if config.mode == .direct {
            description = "直连模式下暂停探测"
        } else if grouped {
            description = "当前订阅使用策略组，保留组内选择"
        } else if url == nil {
            description = "请在订阅页设置有效的公网测速地址"
        } else if let active, supports(active) {
            var seen: Set = [active.id]
            // Retain the first four in stable name order without sorting an entire subscription.
            var first: [ProxyProfile] = []
            for node in profiles where seen.insert(node.id).inserted {
                if first.count == 4, node.name >= first[3].name { continue }
                guard supports(node) else { continue }
                let position = first.firstIndex { $0.name > node.name } ?? first.endIndex
                if first.count == 4 { first.removeLast() }
                first.insert(node, at: position)
            }
            candidates = first
            description = candidates.isEmpty ? "当前来源还没有可用的备用节点" :
                "连接后每 30 秒检查当前节点。连续失败 2 次后，依次尝试同一来源的 \(candidates.count) 个备用节点。"
            return
        } else {
            description = "选择可用节点后才能探测"
        }
        candidates = []
    }

    public static func directlyTestable(_ node: ProxyProfile) -> Bool {
        ["", "https", "http", "socks", "socks5"].contains(node.protocolName.lowercased()) && node.isStandalone
    }

    /// An inconclusive probe is not a failure. Stale and canceled checks must
    /// not continue probing additional nodes or commit a previous result.
    public func evaluate(afterFailure: Bool,
                         probe: @Sendable (ProxyProfile, URL) async -> Bool?) async -> Outcome {
        guard enabled, let active, let url, !candidates.isEmpty, !Task.isCancelled,
              await probe(active, url) == false, !Task.isCancelled else { return .reset }
        guard afterFailure else { return .failed }
        for candidate in candidates {
            guard !Task.isCancelled else { return .reset }
            if await probe(candidate, url) == true, !Task.isCancelled { return .use(candidate) }
        }
        return Task.isCancelled ? .reset : .failed
    }
}
