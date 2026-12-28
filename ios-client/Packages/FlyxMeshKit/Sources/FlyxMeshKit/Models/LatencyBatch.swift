/// A single run keeps its original order and counts even when the visible list
/// changes. Only IDs and outcomes are retained, never profiles or credentials.
public struct LatencyBatch: Sendable {
    public struct Summary: Equatable, Sendable {
        public let total: Int
        public let completed: Int
        public let timeout: Int
        public let failed: Int

        public var remaining: Int { total - completed }
        public var available: Int { completed - timeout - failed }
        public var retryCount: Int { remaining > 0 ? remaining : timeout + failed }
    }

    private let order: [String]
    private var states: [String: NodeSearch.Status]
    private var counts: [NodeSearch.Status: Int] = [:]

    public init(ids: [String]) {
        var seen = Set<String>()
        order = ids.filter { seen.insert($0).inserted }
        states = Dictionary(uniqueKeysWithValues: order.map { ($0, NodeSearch.Status.idle) })
        counts[.idle] = order.count
    }

    public var summary: Summary {
        Summary(total: order.count, completed: order.count - counts[.idle, default: 0],
                timeout: counts[.timeout, default: 0], failed: counts[.failed, default: 0])
    }

    public var nextIDs: [String] {
        let pending = summary.remaining > 0
        return order.filter { pending ? states[$0] == .idle : states[$0] != .available }
    }

    public mutating func restart(_ ids: [String]) {
        for id in ids { update(id, .idle) }
    }

    public mutating func record(_ result: NodeLatencyResult) {
        let state = NodeSearch.Status(result)
        update(result.profileID, state == .idle ? .failed : state)
    }

    private mutating func update(_ id: String, _ next: NodeSearch.Status) {
        guard let old = states[id], old != next else { return }
        counts[old, default: 0] -= 1
        counts[next, default: 0] += 1
        states[id] = next
    }
}
