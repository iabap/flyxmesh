import XCTest
@testable import FlyxMeshKit

final class LatencyBatchTests: XCTestCase {
    func testResumeOnlyPendingThenRetryOnlyUnhealthy() {
        var batch = LatencyBatch(ids: ["a", "b", "c", "a", "d", "e"])
        batch.record(.init(profileID: "a", latencyMS: 21))
        batch.record(.init(profileID: "d", error: "timeout"))
        batch.record(.init(profileID: "b", error: "connection failed"))
        batch.record(.init(profileID: "other", latencyMS: 31))
        XCTAssertEqual(batch.summary.total, 5)
        XCTAssertEqual(batch.summary.completed, 3)
        XCTAssertEqual(batch.summary.available, 1)
        XCTAssertEqual(batch.summary.timeout, 1)
        XCTAssertEqual(batch.summary.failed, 1)
        XCTAssertEqual(batch.nextIDs, ["c", "e"])
        batch.restart(batch.nextIDs)
        batch.record(.init(profileID: "e", latencyMS: 18))
        batch.record(.init(profileID: "c", latencyMS: 41))
        XCTAssertEqual(batch.nextIDs, ["b", "d"])
        batch.restart(batch.nextIDs)
        XCTAssertEqual(batch.summary.remaining, 2)
        XCTAssertEqual(batch.summary.failed, 0)
        XCTAssertEqual(batch.summary.timeout, 0)
        batch.record(.init(profileID: "d", latencyMS: 42))
        XCTAssertEqual(batch.nextIDs, ["b"])
        batch.record(.init(profileID: "b", latencyMS: 50))
        batch.record(.init(profileID: "b", latencyMS: 51))
        XCTAssertEqual(batch.summary.available, 5)
        XCTAssertEqual(batch.summary.retryCount, 0)
        XCTAssertTrue(batch.nextIDs.isEmpty)
        batch.record(.init(profileID: "b", error: "超时"))
        XCTAssertEqual(batch.summary.available, 4)
        XCTAssertEqual(batch.summary.retryCount, 1)
        XCTAssertEqual(batch.nextIDs, ["b"])
    }
}
