import Foundation
import XCTest
@testable import FlyxMeshKit

final class TrafficSessionTests: XCTestCase {
    let start = Date(timeIntervalSince1970: 1_700_000_000)

    func testOnlyActualReadingsAreSummarizedEvenIfTheConnectionFails() {
        var tracker = TrafficSession()
        var snapshot = TunnelSnapshot(state: .running, startedAt: start)
        tracker.observe(snapshot)
        tracker.observe(.init(state: .stopped))
        XCTAssertNil(tracker.last)
        snapshot.trafficMeasuredAt = start.addingTimeInterval(0.5)
        tracker.observe(snapshot)
        tracker.observe(.init(state: .stopping))
        XCTAssertNil(tracker.last)
        tracker.observe(.init(state: .stopped))
        let first = tracker.last!
        XCTAssertEqual(first.seconds, 0)
        XCTAssertEqual(first.downloadFraction, 0)
        tracker.observe(.init(state: .starting))
        tracker.observe(.init(state: .failed))
        XCTAssertEqual(first, tracker.last)
        snapshot.startedAt = start.addingTimeInterval(5)
        tracker.observe(snapshot)
        XCTAssertNil(tracker.last)
        snapshot.totals = .init(uploadedBytes: 25, downloadedBytes: 75)
        snapshot.trafficMeasuredAt = start.addingTimeInterval(8.2)
        tracker.observe(snapshot)
        tracker.observe(.init(state: .stopping))
        snapshot.trafficMeasuredAt = start.addingTimeInterval(7)
        snapshot.totals = .init(uploadedBytes: 27, downloadedBytes: 80)
        tracker.observe(snapshot)
        snapshot.trafficMeasuredAt = start.addingTimeInterval(10)
        snapshot.totals = .init(uploadedBytes: 1, downloadedBytes: 2)
        tracker.observe(snapshot)
        tracker.observe(.init(state: .failed))
        tracker.clear(first)
        let second = tracker.last!
        XCTAssertEqual(second.seconds, 3)
        XCTAssertEqual(second.downloadFraction, 0.75)
        tracker.clear(second)
        tracker.observe(.init(state: .stopped))
        XCTAssertNil(tracker.last)
    }

    func testRestartAndReassertion() throws {
        var tracker = TrafficSession()
        var snapshot = TunnelSnapshot(state: .running, startedAt: start)
        snapshot.trafficMeasuredAt = start.addingTimeInterval(1)
        let roundTrip = try JSONDecoder().decode(TunnelSnapshot.self, from: JSONEncoder().encode(snapshot))
        tracker.observe(roundTrip)
        tracker.observe(.init(state: .starting))
        snapshot.startedAt = start.addingTimeInterval(2)
        tracker.observe(snapshot)
        tracker.observe(.init(state: .failed))
        XCTAssertNil(tracker.last, "A restarted engine must never inherit old readings")
        snapshot.trafficMeasuredAt = start.addingTimeInterval(3)
        tracker.observe(snapshot)
        tracker.observe(.init(state: .starting))
        tracker.observe(snapshot)
        tracker.observe(.init(state: .stopped))
        XCTAssertEqual(tracker.last?.seconds, 1)
        snapshot.clearTraffic()
        XCTAssertNil(snapshot.trafficMeasuredAt)
        XCTAssertTrue(snapshot.samples.isEmpty)
        XCTAssertEqual(snapshot.totals, .init())
    }

    func testUninterruptedTotalsAndGaps() {
        var engine = EngineTraffic()
        var snapshot = TunnelSnapshot(state: .running, startedAt: start)
        let now = ContinuousClock.now
        func sample(_ counters: TrafficMeter.Totals?, after seconds: Int) {
            engine.record(counters, into: &snapshot, now: now.advanced(by: .seconds(seconds)),
                          date: start.addingTimeInterval(Double(seconds)))
        }
        sample(.init(uploadedBytes: 100, downloadedBytes: 400), after: 1)
        sample(nil, after: 2)
        XCTAssertTrue(snapshot.samples.isEmpty)
        XCTAssertEqual(snapshot.trafficMeasuredAt, start.addingTimeInterval(1))
        sample(.init(uploadedBytes: 300, downloadedBytes: 900), after: 3)
        XCTAssertEqual(snapshot.samples.last?.uploadedBytes, 100)
        XCTAssertEqual(snapshot.samples.last?.downloadedBytes, 250)
        sample(.init(uploadedBytes: 50, downloadedBytes: 950), after: 4)
        XCTAssertEqual(snapshot.totals, .init(uploadedBytes: 350, downloadedBytes: 950))
        sample(.init(uploadedBytes: 250, downloadedBytes: 980), after: 3)
        XCTAssertEqual(snapshot.totals, .init(uploadedBytes: 350, downloadedBytes: 950))
        sample(.init(uploadedBytes: 600, downloadedBytes: 970), after: 14)
        XCTAssertEqual(snapshot.samples.count, 1)
        XCTAssertEqual(snapshot.samples.last?.uploadedBytes, 55)
        sample(.init(uploadedBytes: -1, downloadedBytes: 5), after: 15)
        XCTAssertTrue(snapshot.samples.isEmpty)
        engine.resetCounters()
        sample(.init(uploadedBytes: .max, downloadedBytes: .max), after: 16)
        XCTAssertEqual(snapshot.totals, .init(uploadedBytes: .max, downloadedBytes: .max))
        XCTAssertEqual(snapshot.samples.last?.downloadedBytes, .max)
        var tracker = TrafficSession()
        tracker.observe(snapshot)
        tracker.observe(.init(state: .stopped))
        XCTAssertEqual(tracker.last?.downloadFraction, 0.5)
    }

    func testLocalMeterSaturates() {
        let meter = TrafficMeter()
        meter.recordBytes(uploaded: .max, downloaded: .max)
        meter.recordBytes(uploaded: 1, downloaded: 2)
        XCTAssertEqual(meter.totals, .init(uploadedBytes: .max, downloadedBytes: .max))
    }
}
