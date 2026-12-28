import Foundation

/// A quick selection only changes the primary selector, never a nested or automatic group.
public struct QuickNodeSelection: Identifiable, Sendable {
    public let id = UUID()
    public let group: PolicyGroup?
    public let nodes: [ProxyProfile]
    public let currentID: String?
    public let labels: NodeLabels
    private let source: [ProxyProfile]
    private let fields: [String: String]
    private let feedID: String?
    private let engine: ProxyEngine
    private let mode: RoutingMode

    public init(config: AppConfig, currentID: String?, favorites: Set<String>, latencies: [String: NodeLatencyResult]) {
        self.init(catalog: ActiveNodeCatalog(config: config), currentID: currentID, favorites: favorites, latencies: latencies)
    }

    public init(catalog: ActiveNodeCatalog, currentID: String?, favorites: Set<String>, latencies: [String: NodeLatencyResult]) {
        let config = catalog.config
        feedID = config.activeFeedID
        engine = config.engine
        mode = config.mode
        self.currentID = currentID
        let groups = catalog.groups
        let primary = catalog.primary
        group = primary
        guard config.mode != .direct, groups.isEmpty || primary?.type == .selector else {
            nodes = []
            labels = NodeLabels([])
            source = []
            fields = [:]
            return
        }
        let profiles = catalog.profiles
        source = profiles
        labels = catalog.labels
        let eligible: [ProxyProfile]
        if let primary {
            var used = Set(groups.map(\.name)).union(NodeExclusionMatcher.builtins)
            eligible = primary.members.compactMap { used.insert($0).inserted ? catalog.member(named: $0) : nil }
        } else {
            eligible = profiles
        }
        let ranked = eligible.indices.map { index -> (index: Int, priority: Int, latency: Int) in
            let node = eligible[index]
            let starred = !favorites.isEmpty && favorites.contains(node.favoriteKey(for: config.engine))
            let result = latencies[node.id]
            let latency = result?.error == nil ? result?.latencyMS ?? Int.max - 1 : Int.max
            return (index, node.id == currentID ? 0 : starred ? 1 : 2, latency)
        }
        nodes = ranked.sorted {
            ($0.priority, $0.latency) < ($1.priority, $1.latency)
        }.map { eligible[$0.index] }
        fields = NodeSearch.searchableFields(eligible, labels: catalog.labels)
    }

    public var canChoose: Bool { nodes.contains { $0.id != currentID } }

    public func matching(_ text: String) -> [ProxyProfile] {
        let query = NodeSearch(text)
        return query.isEmpty ? nodes : nodes.filter { query.matches(fields[$0.id] ?? "") }
    }

    public func matchesSource(_ config: AppConfig) -> Bool {
        config.activeFeedID == feedID && config.engine == engine && config.mode == mode &&
            config.primaryPolicyGroup == group && config.activeProfiles == source
    }

    public func allows(_ node: ProxyProfile, in config: AppConfig) -> Bool {
        guard matchesSource(config), nodes.contains(node) else { return false }
        if group != nil { return source.first { $0.name == node.name } == node }
        return config.activePolicyGroups.isEmpty
    }
}
