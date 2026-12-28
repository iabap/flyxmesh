import Foundation

public extension SubscriptionFeed {
    /// Keep the saved selection change without repeating the two counts already shown in the row.
    var syncDetail: String? {
        guard let summary = syncSummary, let changes = syncNodeChanges else { return syncSummary }
        let counts = "新增 \(changes.added.count) · 移除 \(changes.removed.count)"
        if summary == counts { return nil }
        let prefix = counts + " · "
        return summary.hasPrefix(prefix) ? String(summary.dropFirst(prefix.count)) : summary
    }
}

/// The last successful sync compares display names across formats, independent of the active engine.
public struct NodeChangeDirectory: Sendable {
    public enum Filter: String, CaseIterable, Sendable {
        case all = "全部"
        case added = "新增"
        case removed = "移除"
    }

    public struct Row: Identifiable, Sendable {
        public let id: Int
        public let name: String
        public let kind: Filter
        fileprivate let text: String
    }

    public struct Selection: Sendable {
        public let rows: [Row]
        public let counts: [Filter: Int]
    }

    public let rows: [Row]

    public init(_ changes: SubscriptionNodeChanges) {
        var result: [Row] = []
        result.reserveCapacity(changes.added.count + changes.removed.count)
        for (kind, names) in [(Filter.added, changes.added), (.removed, changes.removed)] {
            for name in names {
                result.append(Row(id: result.count, name: name, kind: kind, text: name.lowercased()))
            }
        }
        rows = result
    }

    public func select(_ query: String = "", filter: Filter = .all) -> Selection {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var matches: [Row] = []
        var counts: [Filter: Int] = [:]
        for row in rows where terms.allSatisfy({ row.text.contains($0) }) {
            counts[.all, default: 0] += 1
            counts[row.kind, default: 0] += 1
            if filter == .all || filter == row.kind { matches.append(row) }
        }
        return Selection(rows: matches, counts: counts)
    }
}
