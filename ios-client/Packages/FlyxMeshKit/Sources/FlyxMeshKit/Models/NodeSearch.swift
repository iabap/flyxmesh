import Foundation

/// All terms must match, but they can belong to different visible fields.
/// Keep credentials and raw subscription links out of search results.
public struct NodeSearch: Sendable {
    public enum Status: String, CaseIterable, Sendable {
        case all = "全部状态", available = "可用", idle = "未测速", timeout = "超时", failed = "失败"

        init(_ result: NodeLatencyResult?) {
            guard let result else { self = .idle; return }
            if result.error != nil { self = result.isTimeout ? .timeout : .failed }
            else { self = result.latencyMS == nil ? .idle : .available }
        }
    }

    public struct Matches: Sendable {
        public let nodes: [ProxyProfile]
        public let groups: [(PolicyGroup, [String])]
        /// Matching endpoints without a tile in any visible group, in the same order as nodes.
        public let ungrouped: [ProxyProfile]
        public let byName: [String: ProxyProfile]
        public let counts: [Status: Int]
    }

    // Cache public text for repeated queries. Never index credentials, raw URIs or outbound JSON.
    public struct Index: Sendable {
        fileprivate let profiles: [ProxyProfile]
        fileprivate let byName: [String: ProxyProfile]
        fileprivate let fields: [String: String]

        public init(_ profiles: [ProxyProfile], labels: NodeLabels? = nil) {
            self.init(profiles, labels: labels, prepareText: true)
        }

        fileprivate init(_ profiles: [ProxyProfile], labels: NodeLabels?, prepareText: Bool) {
            self.profiles = profiles
            byName = Dictionary(profiles.lazy.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            fields = prepareText ? NodeSearch.searchableFields(profiles, labels: labels ?? NodeLabels(profiles)) : [:]
        }
    }

    private let terms: [String]

    public init(_ query: String) {
        terms = query.split(whereSeparator: \.isWhitespace).map { Self.normalized(String($0)) }
    }

    public var isEmpty: Bool { terms.isEmpty }

    private static func normalized(_ value: String) -> String {
        value.lowercased().precomposedStringWithCanonicalMapping
    }

    private static func text(_ node: ProxyProfile, title: String) -> String {
        let kind = node.protocolName.isEmpty ? "https" : node.protocolName
        return normalized("\(title) \(kind) \(node.lineType) \(node.upstreamIP) \(node.host):\(node.port)")
    }

    static func searchableFields(_ profiles: [ProxyProfile], labels: NodeLabels) -> [String: String] {
        var fields = [String: String](minimumCapacity: profiles.count)
        for node in profiles { fields[node.id] = text(node, title: labels.title(node)) }
        return fields
    }

    private func covers(_ text: String, terms: [String]) -> Bool {
        terms.allSatisfy { text.range(of: $0, options: .literal) != nil }
    }

    func matches(_ indexed: String) -> Bool { covers(indexed, terms: terms) }

    public func matches(_ profile: ProxyProfile?, member: String, group: String = "") -> Bool {
        guard !terms.isEmpty else { return true }
        let text = profile.map { Self.text($0, title: member) } ?? Self.normalized(member)
        return matches(text + " " + Self.normalized(group))
    }

    public func filter(_ profiles: [ProxyProfile], groups: [PolicyGroup], latencies: [String: NodeLatencyResult],
                       favoriteIDs: Set<String>, favoritesOnly: Bool, status: Status, sortByLatency: Bool,
                       addedNames: Set<String>? = nil, sortSnapshot: [String: NodeLatencyResult]? = nil) -> Matches {
        filter(Index(profiles, labels: nil, prepareText: !isEmpty), groups: groups, latencies: latencies,
               favoriteIDs: favoriteIDs, favoritesOnly: favoritesOnly, status: status,
               sortByLatency: sortByLatency, addedNames: addedNames, sortSnapshot: sortSnapshot)
    }

    /// An endpoint may occur in several groups. Count and test it only once.
    public func filter(_ index: Index, groups: [PolicyGroup], latencies: [String: NodeLatencyResult],
                       favoriteIDs: Set<String>, favoritesOnly: Bool, status: Status, sortByLatency: Bool,
                       addedNames: Set<String>? = nil, sortSnapshot: [String: NodeLatencyResult]? = nil) -> Matches {
        let profiles = index.profiles
        let byName = index.byName
        let eligible = favoritesOnly || addedNames != nil ? profiles.filter {
            (!favoritesOnly || favoriteIDs.contains($0.id)) && (addedNames?.contains($0.name) ?? true)
        } : profiles
        let includeGroups = !favoritesOnly && addedNames == nil && status == .all
        let ordering = sortSnapshot ?? latencies
        func ordered<T>(_ values: [T], profile: (T) -> ProxyProfile?) -> [T] {
            guard sortByLatency else { return values }
            let scores = values.map { value -> Int in
                guard let node = profile(value), let result = ordering[node.id], result.error == nil else { return .max }
                return result.latencyMS ?? .max
            }
            return values.indices.sorted { scores[$0] < scores[$1] }.map { values[$0] }
        }

        var states = [String: Status](minimumCapacity: eligible.count)
        var direct = Set<String>()
        var counts: [Status: Int] = [.all: 0]
        func count(_ state: Status) {
            counts[state, default: 0] += 1
            counts[.all, default: 0] += 1
        }
        for node in eligible {
            let state = Status(latencies[node.id])
            if !groups.isEmpty || status != .all { states[node.id] = state }
            if isEmpty || matches(index.fields[node.id] ?? "") {
                if !isEmpty { direct.insert(node.id) }
                count(state)
            }
        }

        var grouped = Set<String>()
        var fromGroups = Set<String>()
        let visible = groups.compactMap { group -> (PolicyGroup, [String])? in
            // Terms already matched by this group's name need not appear on each member.
            let groupText = isEmpty ? "" : Self.normalized(group.name)
            let remaining = terms.filter { groupText.range(of: $0, options: .literal) == nil }
            let members = group.members.filter { name in
                guard let node = byName[name] else {
                    return includeGroups && (remaining.isEmpty || covers(Self.normalized(name), terms: remaining))
                }
                guard let state = states[node.id] else { return false }
                if !isEmpty && !direct.contains(node.id) {
                    guard remaining.count < terms.count,
                          remaining.isEmpty || covers(index.fields[node.id] ?? "", terms: remaining) else { return false }
                    if fromGroups.insert(node.id).inserted { count(state) }
                }
                grouped.insert(node.id)
                return status == .all || state == status
            }
            guard !members.isEmpty || (includeGroups && group.members.isEmpty && remaining.isEmpty)
                else { return nil }
            return (group, ordered(members) { byName[$0] })
        }
        let filtered = isEmpty && status == .all ? eligible : eligible.filter {
            (isEmpty || direct.contains($0.id) || fromGroups.contains($0.id)) && (status == .all || states[$0.id] == status)
        }
        let nodes = ordered(filtered) { $0 }
        let ungrouped = grouped.isEmpty ? nodes : nodes.filter { !grouped.contains($0.id) }
        return Matches(nodes: nodes, groups: visible, ungrouped: ungrouped, byName: byName, counts: counts)
    }
}

public extension ProxyProfile {
    private static func favoriteScope(_ engine: ProxyEngine, _ feed: String) -> String {
        "\(engine.rawValue):\(feed.utf8.count):\(feed):"
    }

    func favoriteKey(for engine: ProxyEngine) -> String {
        Self.favoriteScope(engine, feed) + id
    }

    static func remapFavorites(_ keys: Set<String>, feed: String, replacements: [String: String]) -> Set<String> {
        guard !keys.isEmpty, !replacements.isEmpty else { return keys }
        let scopes = ProxyEngine.allCases.map { favoriteScope($0, feed) }
        return Set(keys.map { key in
            guard let prefix = scopes.first(where: { key.hasPrefix($0) }),
                  let updated = replacements[String(key.dropFirst(prefix.count))] else { return key }
            return prefix + updated
        })
    }
}
