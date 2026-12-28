import Foundation

public extension SiteTarget {
    static let comparison = presets.filter { ["google", "chatgpt", "gemini", "claude", "netflix"].contains($0.id) }
}

/// Summarize only completed checks. A fast rejection must never improve a node's rank.
public struct ProbeSummary: Equatable, Sendable {
    public let passed: Int
    public let restricted: Int
    public let failed: Int
    public let medianMS: Int?
    public var completed: Int { passed + restricted + failed }
    public var issues: Int { restricted + failed }

    public init(_ results: [SiteProbeResult]) {
        passed = results.filter { $0.state == .ok }.count
        restricted = results.filter { $0.state == .blocked || $0.state == .challenge }.count
        failed = results.count - passed - restricted
        let times = results.filter { $0.state == .ok && $0.latencyMS >= 0 }.map(\.latencyMS).sorted()
        guard !times.isEmpty else { medianMS = nil; return }
        let high = times[times.count / 2]
        let low = times[(times.count - 1) / 2]
        medianMS = high - (high - low) / 2
    }
}

public extension NodeMatrixRow {
    static let limit = 8

    var summary: ProbeSummary { ProbeSummary(results) }

    /// For a specific site prefer a passing check with the shortest response time.
    /// Ties fall back to overall coverage and median time, then the input order.
    static func ranked(_ rows: [Self], for siteID: String? = nil) -> [Self] {
        func siteDelay(_ row: Self) -> Int {
            guard let siteID, let check = row.results.first(where: { $0.id == siteID }),
                  check.state == .ok, check.latencyMS >= 0 else { return .max }
            return check.latencyMS
        }
        return rows.map { (row: $0, site: siteDelay($0), stats: $0.summary) }.sorted { left, right in
            if left.site != right.site { return left.site < right.site }
            if left.stats.passed != right.stats.passed { return left.stats.passed > right.stats.passed }
            return (left.stats.medianMS ?? .max) < (right.stats.medianMS ?? .max)
        }.map(\.row)
    }
}
