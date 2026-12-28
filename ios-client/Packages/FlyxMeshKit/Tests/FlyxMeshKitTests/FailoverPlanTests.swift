import XCTest
@testable import FlyxMeshKit

final class FailoverPlanTests: XCTestCase {
    private var sample: AppConfig {
        let profiles = ["main", "z", "b", "a", "hidden", "x", "c", "d"].map {
            ProxyProfile(id: $0, name: $0, host: "edge.test", port: 443, source: "clash", feed: "east")
        }
        let other = ProxyProfile(id: "elsewhere", name: "0", host: "edge.test", port: 443, feed: "west")
        let feed = SubscriptionFeed(id: "east", name: "A", kind: "clash", excludeKeywords: ["hidden"])
        return AppConfig(autoFailover: true, active: "main", activeFeedID: "east",
                         profiles: profiles + [other], feeds: [feed])
    }

    func testSkipsUnavailableOrForeignNodesAndCapsTheProbeList() {
        let config = sample
        let plan = FailoverPlan(config: config) { $0.id != "a" && $0.id != "z" }
        XCTAssertEqual(plan.candidates.map(\.id), ["b", "c", "d", "x"])
        XCTAssertEqual(plan.url, DelayTestPreset.gstatic.url)
        XCTAssertTrue(FailoverPlan(config: config) { $0.id != "main" }.candidates.isEmpty)
    }

    func testCatalogAndStandalonePickingKeepStableOrderAtCutoff() {
        let names = ["main", "z", "c", "c", "g", "f", "a", "c", "a", "c", "d", "b"]
        let profiles = names.enumerated().map { index, name in
            ProxyProfile(id: String(index), name: name, host: "edge.test", port: 443)
        }
        let config = AppConfig(autoFailover: true, active: "0", profiles: profiles)
        let catalog = ActiveNodeCatalog(config: config)
        XCTAssertEqual(catalog.node(id: "8"), profiles[8])
        XCTAssertNil(catalog.node(id: "missing"))
        for skip in ["6", "11", "2", ""] {
            let expected = profiles.dropFirst().filter { $0.id != skip }.sorted { $0.name < $1.name }.prefix(4)
            let staged = FailoverPlan(catalog: catalog) { $0.id != skip }
            XCTAssertEqual(staged.candidates, Array(expected))
            XCTAssertEqual(staged.candidates, FailoverPlan(config: config) { $0.id != skip }.candidates)
        }
    }

    func testNoTrafficInDirectGroupedOrSingleNodeModesOrWithAnInvalidTarget() async {
        var direct = sample
        direct.mode = .direct
        var disabled = sample
        disabled.autoFailover = false
        var grouped = sample
        grouped.engine = .mihomo
        grouped.feeds[0].groups = [.init(name: "选择", type: .selector, members: ["main", "a"])]
        var single = sample
        single.profiles = [single.profiles[0]]
        var invalid = sample
        invalid.delayTestURL = "https://127.0.0.1:9000/secret"
        XCTAssertTrue(FailoverPlan(config: grouped).description.contains("策略组"))
        for config in [disabled, direct, grouped, single, invalid] {
            let decision = await FailoverPlan(config: config).evaluate(afterFailure: true) { _, _ in
                XCTFail("should not probe")
                return true
            }
            XCTAssertEqual(decision, .reset)
        }
    }

    func testTwoFailuresRequiredAndInconclusiveProbeResetsHistory() async {
        let plan = FailoverPlan(config: sample)
        let first = await plan.evaluate(afterFailure: false) { node, url in
            XCTAssertEqual(node.id, "main")
            XCTAssertEqual(url, DelayTestPreset.gstatic.url)
            return false
        }
        XCTAssertEqual(first, .failed)
        for result: Bool? in [nil, true] {
            let decision = await plan.evaluate(afterFailure: true) { node, _ in
                XCTAssertEqual(node.id, "main")
                return result
            }
            XCTAssertEqual(decision, .reset)
        }
        let second = await plan.evaluate(afterFailure: true) { node, _ in
            XCTAssertTrue(["main", "a", "b"].contains(node.id))
            return node.id == "b"
        }
        XCTAssertEqual(second, .use(plan.candidates[1]))
        let exhausted = await plan.evaluate(afterFailure: true) { _, _ in false }
        XCTAssertEqual(exhausted, .failed)
    }

    func testCancelledSuccessfulProbeDoesNotChangeTheExit() async {
        let plan = FailoverPlan(config: sample)
        let decision = await Task {
            await plan.evaluate(afterFailure: true) { node, _ in
                if node.id == "main" { return false }
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }.value
        XCTAssertEqual(decision, .reset)
    }
}
