import XCTest
@testable import FlyxMeshKit

final class ProbeSummaryTests: XCTestCase {
    func testAddressPreviewsNeverIncludeCredentialsPathsOrQueries() throws {
        for raw in ["example.org", "https://example.org/", "http://[2001:db8::1]:8443", "2001:db8::1"] {
            XCTAssertNil(DiagnosticAddressPreview(raw))
        }
        for (input, origin) in [("https://user:SECRET@EXAMPLE.org:8443/SECRET?token=SECRET", "https://example.org:8443"),
                                ("http://[2001:db8::1]:8080/SECRET", "http://[2001:db8::1]:8080"),
                                ("example.org/private#SECRET", "https://example.org"),
                                ("https://example.org:443?token=SECRET", "https://example.org")] {
            let preview = try XCTUnwrap(DiagnosticAddressPreview(input))
            XCTAssertEqual(preview.hasCredentials, input.contains("@"))
            XCTAssertEqual(preview.origin, origin)
            XCTAssertEqual(preview.display, origin + "/…")
            XCTAssertFalse(String(describing: preview).contains("SECRET"))
        }
        for raw in ["https://broken host/SECRET", "https://host:0/SECRET", "ftp://example.org/SECRET", "//wrong/SECRET"] {
            XCTAssertEqual(DiagnosticAddressPreview(raw)?.display, "地址已隐藏")
        }
    }

    private func check(_ index: Int, _ state: SiteProbeState, _ delay: Int) -> SiteProbeResult {
        SiteProbeResult(target: SiteTarget.comparison[index], state: state, latencyMS: delay, reason: "")
    }

    func testMedianExcludesRestrictedAndFailedSites() {
        let summary = ProbeSummary([check(0, .ok, 84), check(1, .ok, 37), check(2, .blocked, 1),
                                    check(3, .challenge, 2), check(4, .timeout, 8000)])
        XCTAssertEqual(summary.medianMS, 61)
        XCTAssertEqual(summary.completed, 5)
        XCTAssertEqual(summary.issues, 3)
        XCTAssertEqual(summary.restricted, 2)
        XCTAssertEqual(summary.failed, 1)
        XCTAssertNil(ProbeSummary([check(0, .error, 10)]).medianMS)
        XCTAssertNil(ProbeSummary([]).medianMS)
        XCTAssertEqual(ProbeSummary([check(2, .ok, 0)]).medianMS, 0)
    }

    func testRankByCoverageAndMedianUnlessASiteIsSelected() {
        func row(_ id: String, _ checks: [SiteProbeResult]) -> NodeMatrixRow {
            NodeMatrixRow(profileID: id, nodeName: id, results: checks)
        }
        let rows = [row("unavailable", [check(0, .blocked, 1)]),
                    row("fast", [check(0, .ok, 8)]),
                    row("broad", [check(0, .ok, 100), check(1, .ok, 20)]),
                    row("balanced", [check(0, .ok, 44), check(1, .ok, 40)]),
                    row("tie", [check(0, .ok, 44), check(1, .ok, 40)])]
        XCTAssertEqual(NodeMatrixRow.ranked(rows).map(\.id), ["balanced", "tie", "broad", "fast", "unavailable"])
        XCTAssertEqual(NodeMatrixRow.ranked(rows, for: "google").map(\.id), ["fast", "balanced", "tie", "broad", "unavailable"])
        XCTAssertEqual(NodeMatrixRow.ranked(rows, for: "chatgpt").first?.id, "broad")
        XCTAssertEqual(NodeMatrixRow.ranked(rows, for: "unknown"), NodeMatrixRow.ranked(rows))
    }
}
