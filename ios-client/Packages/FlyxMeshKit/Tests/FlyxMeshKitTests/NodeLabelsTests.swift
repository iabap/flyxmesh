import XCTest
@testable import FlyxMeshKit

final class NodeLabelsTests: XCTestCase {
    func testPreparedSearchHandlesCanonicalTextAndIndependentGroupTerms() {
        let a = ProxyProfile(id: "a", name: "Cafe\u{301} 东京", host: "edge.test", port: 443,
                             username: "no-user", password: "no-password", protocolName: "", rawURI: "no-uri")
        var b = a
        b.id = "b"
        let nodes = [a, b]
        let groups = ["视频", "默认", "视频备用"].map {
            PolicyGroup(name: $0, type: .selector, members: [a.name, "DIRECT"])
        }
        let index = NodeSearch.Index(nodes)
        func find(_ query: String) -> NodeSearch.Matches {
            NodeSearch(query).filter(index, groups: groups, latencies: [:], favoriteIDs: [],
                                     favoritesOnly: false, status: .all, sortByLatency: false)
        }
        XCTAssertEqual(find("Café HTTPS #2").ungrouped, [b])
        let result = find("视频 东京 #1")
        XCTAssertEqual(result.groups.map { $0.0.name }, ["视频", "视频备用"])
        XCTAssertEqual(result.nodes, [a])
        XCTAssertEqual(result.counts, [.all: 1, .idle: 1])
        XCTAssertTrue(find("视频 默认").nodes.isEmpty)
        XCTAssertEqual(find("direct 默认").groups.first?.1, ["DIRECT"])
        for secret in ["no-user", "no-password", "no-uri"] { XCTAssertTrue(find(secret).nodes.isEmpty) }
    }

    func testSourceOrderSurvivesSortingAndSearch() {
        let first = ProxyProfile(id: "a", name: "东京", host: "edge.example.test", port: 443)
        var second = first; second.id = "b"; second.port = 9443
        var third = second; third.id = "c"; third.password = "PRIVATE"
        var unique = first; unique.id = "d"; unique.name = "大阪"
        var hidden = unique; hidden.id = "e"; hidden.feed = "other"
        var config = AppConfig(active: "c", profiles: [first, unique, second, third, hidden])
        let choice = QuickNodeSelection(config: config, currentID: "c", favorites: [second.favoriteKey(for: .https)], latencies: [:])
        XCTAssertEqual(config.activeProfiles.map { choice.labels.title($0) }, ["东京 #1", "大阪", "东京 #2", "东京 #3"])
        XCTAssertEqual(choice.nodes.map(\.id), ["c", "b", "a", "d"])
        XCTAssertEqual(choice.matching("东京 #2"), [second])
        XCTAssertTrue(choice.matching("PRIVATE").isEmpty)
        let results = NodeSearch("#3").filter(config.activeProfiles, groups: [], latencies: [:], favoriteIDs: ["c"],
                                              favoritesOnly: true, status: .all, sortByLatency: true)
        XCTAssertEqual(results.nodes, [third])
        XCTAssertTrue(choice.allows(first, in: config))
        config.profiles = [second, unique, first]
        XCTAssertFalse(choice.allows(first, in: config))
        XCTAssertEqual(NodeLabels(config.activeProfiles).title(second), "东京 #1")
        XCTAssertEqual(first.name, "东京")
    }
}
