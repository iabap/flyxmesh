import Foundation

/// One reading in app memory. It has no routing, account, or destination information.
public struct SessionUsage: Sendable, Equatable {
    public let totals: TrafficMeter.Totals
    public let measuredAt: Date
    public let seconds: Int

    public var downloadFraction: Double {
        let total = Double(totals.downloadedBytes) + Double(totals.uploadedBytes)
        return total > 0 ? Double(totals.downloadedBytes) / total : 0
    }
}

public struct TrafficSession: Sendable {
    private var startedAt: Date?
    private var current: SessionUsage?
    public private(set) var last: SessionUsage?

    public init() {}

    public mutating func observe(_ snapshot: TunnelSnapshot) {
        switch snapshot.state {
        case .starting, .stopping:
            // Reassertion and failed disconnects can return to the same live session.
            return
        case .stopped, .failed:
            guard startedAt != nil else { return }
            last = current
            startedAt = nil
            current = nil
        case .running:
            guard let start = snapshot.startedAt else { return }
            if startedAt != start {
                startedAt = start
                last = nil
                current = nil
            }
            let totals = snapshot.totals
            guard let at = snapshot.trafficMeasuredAt, at >= start,
                  totals.uploadedBytes >= 0, totals.downloadedBytes >= 0,
                  let seconds = Int(exactly: at.timeIntervalSince(start).rounded(.down)) else { return }
            if let current {
                guard at > current.measuredAt, totals.uploadedBytes >= current.totals.uploadedBytes,
                      totals.downloadedBytes >= current.totals.downloadedBytes else { return }
            }
            current = SessionUsage(totals: totals, measuredAt: at, seconds: seconds)
        }
    }

    public mutating func clear(_ expected: SessionUsage) {
        if last == expected { last = nil }
    }
}

/// For cores reporting cumulative counts. Use monotonic time for speed and wall time for display.
public struct EngineTraffic: Sendable {
    private var previous = TrafficMeter.Totals()
    private var last: ContinuousClock.Instant?

    public init() {}

    public mutating func resetCounters() {
        previous = .init()
        last = nil
    }

    public mutating func record(_ counters: TrafficMeter.Totals?, into snapshot: inout TunnelSnapshot,
                                now: ContinuousClock.Instant = .now, date: Date = .now) {
        guard let counters, counters.uploadedBytes >= 0, counters.downloadedBytes >= 0 else {
            // Preserve the counters and elapsed time for the next read, without showing stale rates.
            snapshot.samples = []
            return
        }
        let elapsed = last.map { $0.duration(to: now).components }
        let interval = elapsed.map { Double($0.seconds) + Double($0.attoseconds) / 1e18 } ?? 1
        guard interval > 0 else { return }
        let seconds = max(1, interval)
        func delta(_ next: Int64, _ prior: Int64) -> Int64 { next >= prior ? next - prior : next }
        func rate(_ bytes: Int64) -> Int64 { Int64(exactly: (Double(bytes) / seconds).rounded(.down)) ?? .max }
        let up = delta(counters.uploadedBytes, previous.uploadedBytes)
        let down = delta(counters.downloadedBytes, previous.downloadedBytes)
        previous = counters
        last = now
        let totals = snapshot.totals
        snapshot.totals = .init(uploadedBytes: totals.uploadedBytes + min(.max - totals.uploadedBytes, up),
                                downloadedBytes: totals.downloadedBytes + min(.max - totals.downloadedBytes, down))
        snapshot.trafficMeasuredAt = date
        if let prior = snapshot.samples.last?.date, date <= prior || date.timeIntervalSince(prior) > 5.5 || interval > 5.5 {
            snapshot.samples = []
        }
        snapshot.samples.append(.init(date: date, uploadedBytes: rate(up), downloadedBytes: rate(down)))
        if snapshot.samples.count > 60 { snapshot.samples.removeFirst(snapshot.samples.count - 60) }
    }
}
