import Foundation

/// One immutable view of the source. The UI, quick picker and comparison panel
/// use the same first occurrence when a policy member is addressed by name.
public struct ActiveNodeCatalog: Sendable {
    /// A choice or mode change invalidates work for a route, but the searchable
    /// rows may still be the exact same snapshot.
    public let id = UUID()
    public let indexID: UUID
    let config: AppConfig
    public var activeFeed: SubscriptionFeed? { config.activeFeed }
    public let profiles: [ProxyProfile]
    public let selected: ProxyProfile?
    public let groups: [PolicyGroup]
    public let primary: PolicyGroup?
    public let groupsByName: [String: PolicyGroup]
    public let labels: NodeLabels
    public var needsCompatibleNodes: Bool {
        config.mode != .direct && profiles.isEmpty &&
            !groups.contains { $0.type == .direct || $0.members.contains("DIRECT") }
    }

    public struct EngineMatch: Sendable, Equatable, Identifiable {
        public let engine: ProxyEngine
        public let count: Int
        public var id: ProxyEngine { engine }
    }

    /// Count only selectable nodes in the active source, after exclusions and format priority.
    public func matchingEngines(_ engines: [ProxyEngine] = ProxyEngine.allCases) -> [EngineMatch] {
        engines.compactMap { engine in
            guard engine != config.engine else { return nil }
            let count = config.activeProfiles(for: engine).count
            return count == 0 ? nil : EngineMatch(engine: engine, count: count)
        }
    }

    private let byID: [String: Int]
    private let byName: [String: Int]

    public init(config: AppConfig) {
        self.config = config
        indexID = UUID()
        let profiles = config.activeProfiles
        self.profiles = profiles
        selected = config.selectedProfile(in: profiles, sourceID: config.activeFeedID ?? "")
        let groups = config.activePolicyGroups
        self.groups = groups
        primary = config.primaryPolicyGroup(in: groups, feed: config.activeFeed)
        groupsByName = Dictionary(groups.lazy.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        labels = NodeLabels(profiles)
        byID = Dictionary(profiles.indices.lazy.map { (profiles[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        // Plain outbounds can refer to a relay by name even without groups.
        byName = Dictionary(profiles.indices.lazy.map { (profiles[$0].name, $0) },
                            uniquingKeysWith: { first, _ in first })
    }

    /// Preserve only the derived data whose inputs are unchanged. In particular
    /// the current selection and the route used for probe tokens stay live.
    public func rebased(to next: AppConfig) -> Self? {
        guard next.engine == config.engine, next.activeFeedID == config.activeFeedID,
              next.sharesProfileStorage(with: config),
              next.activeFeed?.ignoringSyncNotice == activeFeed?.ignoringSyncNotice,
              next.engine != .xray || (next.mode == config.mode && next.ruleFallback == config.ruleFallback)
        else { return nil }
        return Self(config: next, reusing: self)
    }

    private init(config: AppConfig, reusing previous: Self) {
        self.config = config
        indexID = previous.indexID
        profiles = previous.profiles
        groups = previous.groups
        primary = previous.primary
        groupsByName = previous.groupsByName
        labels = previous.labels
        byID = previous.byID
        byName = previous.byName
        if previous.config.active == config.active {
            selected = previous.selected
        } else {
            selected = previous.node(id: config.active)
                ?? config.selectedProfile(in: previous.profiles, sourceID: config.activeFeedID ?? "")
        }
    }

    public func node(id: String) -> ProxyProfile? {
        byID[id].map { profiles[$0] }
    }

    public func member(named name: String) -> ProxyProfile? {
        byName[name].map { profiles[$0] }
    }

    /// Match the saved route to the live controller without sending credentials
    /// over IPC. A node ID alone can survive an edit or a credential rotation.
    public func probeToken(for profile: ProxyProfile) -> String? {
        guard node(id: profile.id) == profile else { return nil }
        struct Route: Encodable {
            let engine: ProxyEngine
            let node: ProxyProfile
            let syncedAt: Date?
            let choices: [String: String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let route = Route(engine: config.engine, node: profile, syncedAt: config.activeFeed?.syncedAt,
                          choices: config.groupSelections)
        guard let data = try? encoder.encode(route) else { return nil }
        return stableID(String(decoding: data, as: UTF8.self))
    }
}
