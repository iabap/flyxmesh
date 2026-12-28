import XCTest
@testable import FlyxMeshKit

final class EngineMatchTests: XCTestCase {
    func testCountsUseSourceAndExclusions() {
        let feed = SubscriptionFeed(id: "a", name: "A", kind: "clash", excludeKeywords: ["隐藏"])
        let first = ProxyProfile(id: "n", name: "东京", host: "one.test", port: 1080,
                                 source: "clash", feed: "a", protocolName: "socks")
        var hidden = first
        hidden.id = "h"
        hidden.name = "隐藏"
        let other = ProxyProfile(id: "m", name: "手动", host: "two.test", port: 443)
        var config = AppConfig(activeFeedID: "a", profiles: [first, hidden, other], feeds: [feed])
        let catalog = ActiveNodeCatalog(config: config)
        XCTAssertTrue(catalog.needsCompatibleNodes)
        XCTAssertEqual(catalog.matchingEngines([.https, .mihomo, .singbox]), [
            .init(engine: .mihomo, count: 1), .init(engine: .singbox, count: 1)
        ])
        config.mode = .direct
        XCTAssertFalse(ActiveNodeCatalog(config: config).needsCompatibleNodes)
        config.mode = .rule
        config.activateFeed(nil)
        XCTAssertFalse(ActiveNodeCatalog(config: config).needsCompatibleNodes)
        config.engine = .singbox
        config.activateFeed("a")
        XCTAssertFalse(ActiveNodeCatalog(config: config).needsCompatibleNodes)
        XCTAssertTrue(ActiveNodeCatalog(config: config).matchingEngines([.https]).isEmpty)
    }

    func testDirectPoliciesDoNotNeedProxies() {
        for group in [PolicyGroup(name: "自动", type: .selector, members: ["DIRECT"]),
                      PolicyGroup(name: "本机", type: .direct)] {
            let source = SubscriptionFeed(id: "a", name: "A", kind: "clash", groups: [group])
            let config = AppConfig(engine: .mihomo, activeFeedID: "a", feeds: [source])
            XCTAssertFalse(ActiveNodeCatalog(config: config).needsCompatibleNodes)
        }
    }
}
