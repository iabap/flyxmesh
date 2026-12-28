import Foundation

/// Empty groups can fall back to DIRECT for ordinary routing, but a required
/// relay must never be replaced by that fallback, even through nested groups.
struct RelayFilter {
    let excluded: Set<String>
    private var emptied: Set<String> = []
    private var parents: [String: [String]] = [:]

    init(excluded: Set<String>) {
        self.excluded = excluded
    }

    mutating func addGroup(_ name: String, members: [String], usesProviders: Bool = false) {
        guard !excluded.isEmpty, !members.isEmpty else { return }
        let retained = members.filter { !excluded.contains($0) }
        if retained.isEmpty, !usesProviders { emptied.insert(name) }
        for member in retained { parents[member, default: []].append(name) }
    }

    func validate(_ relays: [(String?, String?)]) throws {
        guard !excluded.isEmpty else { return }
        var unavailable = emptied
        var pending = Array(emptied)
        while let child = pending.popLast() {
            for parent in parents[child] ?? [] where unavailable.insert(parent).inserted {
                pending.append(parent)
            }
        }
        for (node, relay) in relays {
            guard let node, !excluded.contains(node), let relay else { continue }
            if excluded.contains(relay) || unavailable.contains(relay) {
                throw FlyxMeshError.invalid("无法过滤节点：\(node) 需要中转 \(relay)，请保留中转或同时过滤该出口。")
            }
        }
    }
}

extension AppConfig {
    func validateRelayFilters(in feed: SubscriptionFeed) throws {
        try validateRelayFilters(in: feed, excluded: excludedNodeNames(in: feed))
    }

    func validateRelayFilters(in feed: SubscriptionFeed, excluded: Set<String>) throws {
        guard !excluded.isEmpty else { return }
        let nodes = profiles.filter { $0.feed == feed.id && $0.outboundJSON != nil }
        for (source, entries) in Dictionary(grouping: nodes, by: \.source) {
            var filter = RelayFilter(excluded: excluded)
            let groups = source == "clash" ? feed.clashGroups ?? feed.groups : feed.groups
            for group in groups { filter.addGroup(group.name, members: group.members) }
            try filter.validate(entries.map { profile in
                let outbound = try profile.outboundJSON.map(jsonObject)
                return (profile.name, outbound?["detour"] as? String)
            })
        }
    }
}
