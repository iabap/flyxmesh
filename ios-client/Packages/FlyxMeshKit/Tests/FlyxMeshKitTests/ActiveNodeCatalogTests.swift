import XCTest
@testable import FlyxMeshKit

final class ActiveNodeCatalogTests: XCTestCase {
    private func source() -> AppConfig {
        let nodes = ["East", "West"].map {
            ProxyProfile(id: $0, name: $0, host: "node.example", port: 443, username: "test", password: "\u{e9}",
                         source: "clash", feed: "f")
        }
        let group = PolicyGroup(name: "Route", type: .selector, members: ["East", "West"])
        let feed = SubscriptionFeed(id: "f", name: "Test", kind: "clash", groups: [group],
                                    defaultAction: .proxy, defaultTarget: "Route")
        return AppConfig(engine: .mihomo, active: "East", activeFeedID: "f", profiles: nodes, feeds: [feed])
    }

    func testReuseKeepsSearchableRowsButAdoptsNewRouteAndNotices() throws {
        var config = source()
        let original = ActiveNodeCatalog(config: config)
        let first = try XCTUnwrap(original.selected)
        config.theme = .dark
        config.active = "West"
        config.groupSelections["Route"] = "West"
        config.mode = .global
        config.feeds[0].attemptedAt = Date()
        config.feeds[0].syncError = "offline"
        let current = try XCTUnwrap(original.rebased(to: config))
        XCTAssertEqual(current.indexID, original.indexID)
        XCTAssertNotEqual(current.id, original.id)
        XCTAssertEqual(current.activeFeed?.syncError, "offline")
        XCTAssertEqual(current.selected?.id, "West")
        XCTAssertEqual(original.selected?.id, "East")
        XCTAssertNotEqual(original.probeToken(for: first), current.probeToken(for: first))
        XCTAssertEqual(current.probeToken(for: first), ActiveNodeCatalog(config: config).probeToken(for: first))
        config.active = "missing"
        XCTAssertEqual(current.rebased(to: config)?.selected, config.activeProfile)
    }

    func testNoReuseAfterCredentialChangeOrSourceEdit() {
        let initial = source()
        let catalog = ActiveNodeCatalog(config: initial)
        var config = initial
        config.profiles[0].password = "e\u{301}"
        XCTAssertEqual(initial.profiles, config.profiles)
        XCTAssertNil(catalog.rebased(to: config))
        config = initial
        config.feeds[0].excludeKeywords = ["West"]
        XCTAssertNil(catalog.rebased(to: config))
        config = initial
        config.feeds[0].groups[0].members.removeLast()
        XCTAssertNil(catalog.rebased(to: config))
        config = initial
        config.activeFeedID = nil
        XCTAssertNil(catalog.rebased(to: config))
        config = initial
        config.engine = .xray
        XCTAssertNil(catalog.rebased(to: config))
    }

    func testXrayVisibilityTracksRuleModeAndFallback() {
        var config = source()
        config.engine = .xray
        let catalog = ActiveNodeCatalog(config: config)
        XCTAssertEqual(catalog.primary?.name, "Route")
        config.mode = .global
        XCTAssertNil(catalog.rebased(to: config))
        XCTAssertTrue(ActiveNodeCatalog(config: config).groups.isEmpty)
        config.mode = .rule
        config.ruleFallback = .direct
        XCTAssertNil(catalog.rebased(to: config))
        XCTAssertTrue(ActiveNodeCatalog(config: config).groups.isEmpty)
    }
}
