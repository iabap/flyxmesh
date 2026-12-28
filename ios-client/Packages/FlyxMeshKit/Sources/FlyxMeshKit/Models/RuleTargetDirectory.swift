import Foundation

/// Rule targets are stored by name. A group takes precedence over a node
/// with the same name, and only the active source and engine are eligible.
public struct RuleTargetDirectory: Sendable {
    public enum Filter: String, CaseIterable, Sendable {
        case all = "全部", favorites = "收藏", groups = "策略组", nodes = "节点"
    }

    public struct Entry: Identifiable, Sendable {
        public var id: String { name }
        public let name: String
        public let isGroup: Bool
        public let favorite: Bool
        public let detail: String
        fileprivate let fields: [String]
    }

    public struct Selection: Sendable {
        public let entries: [Entry]
        public let counts: [Filter: Int]
    }

    private let entries: [Entry]
    private let names: Set<String>
    public let filters: [Filter]
    public let source: String

    public init(config: AppConfig, favoriteKeys: Set<String> = []) {
        source = "\(config.engine.shortTitle) · \(config.activeFeed?.name ?? "手动节点")"
        let groups = config.activeFeed.map { config.groups(for: config.engine, feed: $0) } ?? []
        let nodes = config.activeProfiles
        var used = Set<String>()
        var choices: [Entry] = []
        var parents: [String: [String]] = [:]
        func eligible(_ name: String) -> Bool {
            !name.trimmed.isEmpty && name.rangeOfCharacter(from: .controlCharacters) == nil && used.insert(name).inserted
        }
        for group in groups where eligible(group.name) {
            let kind: String = switch group.type {
            case .selector: "手动选择"
            case .urltest: "自动测速"
            case .fallback: "故障转移"
            case .direct: "直连"
            }
            let key = group.name.lowercased()
            for member in Set(group.members) { parents[member, default: []].append(key) }
            choices.append(Entry(name: group.name, isGroup: true, favorite: false,
                                 detail: "\(kind) · \(group.members.count) 个成员", fields: [key, kind, "策略组"]))
        }
        let starred = favoriteKeys.isEmpty ? [] : Set(nodes.lazy.filter { favoriteKeys.contains($0.favoriteKey(for: config.engine)) }.map(\.name))
        for node in nodes where eligible(node.name) {
            let proto = node.protocolName.isEmpty ? "HTTPS" : node.protocolName.uppercased()
            let memberships = parents[node.name] ?? []
            let detail = memberships.isEmpty ? proto : "\(proto) · \(memberships.count) 个策略组"
            choices.append(Entry(name: node.name, isGroup: false, favorite: starred.contains(node.name),
                                 detail: detail, fields: [node.name.lowercased(), proto.lowercased(), "节点"] + memberships))
        }
        names = used
        entries = choices
        filters = [.all] + (choices.contains(where: \.favorite) ? [.favorites] : []) +
            (choices.contains(where: \.isGroup) ? [.groups, .nodes] : [])
    }

    public func contains(_ name: String) -> Bool { names.contains(name) }

    public func select(_ query: String = "", filter: Filter = .all, preferred: String? = nil) -> Selection {
        let terms = query.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        var counts: [Filter: Int] = [:]
        var visible: [Entry] = []
        for entry in entries where terms.allSatisfy({ term in entry.fields.contains { $0.contains(term) } }) {
            let kind: Filter = entry.isGroup ? .groups : .nodes
            counts[.all, default: 0] += 1
            counts[kind, default: 0] += 1
            if entry.favorite { counts[.favorites, default: 0] += 1 }
            if filter == .all || filter == kind || filter == .favorites && entry.favorite { visible.append(entry) }
        }
        if let preferred, let index = visible.firstIndex(where: { $0.name == preferred }), index > 0 {
            let current = visible.remove(at: index)
            visible.insert(current, at: 0)
        }
        return Selection(entries: visible, counts: counts)
    }
}
