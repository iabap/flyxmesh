import XCTest
import Yams
@testable import FlyxMeshKit

final class ProbeRouteTests: XCTestCase {
    private func exit(_ next: String) throws -> ProxyProfile {
        ProxyProfile(id: "a", name: "Exit", host: "edge.example", port: 443,
                     username: "name", password: "private", source: "singbox", feed: "feed",
                     outboundJSON: try jsonData(["type": "http", "detour": next]))
    }

    func testNestedSelectionAndDuplicateNamesUseTheSameMemberAsTheRuntime() throws {
        let node = try exit("Route")
        let ports = [443, 8443, 9000]
        let members = ports.enumerated().map { i, port in
            ProxyProfile(id: "id-\(i)", name: i == 0 ? "Other" : "Relay", host: "relay.example",
                         port: port, source: "singbox", feed: "feed")
        }
        let feed = SubscriptionFeed(id: "feed", name: "Test", kind: "singbox", groups: [
            PolicyGroup(name: "Route", type: .selector, members: ["Inner"]),
            PolicyGroup(name: "Inner", type: .selector, members: ["Other", "Relay"])
        ])
        var config = AppConfig(engine: .singbox, activeFeedID: "feed", groupSelections: ["Inner": "Relay"],
                               profiles: [node] + members, feeds: [feed])
        let catalog = ActiveNodeCatalog(config: config)
        let data = try SingboxConfigCompiler.diagnosticOutbounds(for: node, catalog: catalog)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(list.compactMap { $0["tag"] as? String }, ["proxy", "hop-1"])
        XCTAssertEqual(list[0]["detour"] as? String, "hop-1")
        XCTAssertEqual(list[1]["server_port"] as? Int, 8443)
        XCTAssertFalse(node.isCompatible(with: .https))
        XCTAssertFalse(node.isCompatible(with: .xray))
        XCTAssertFalse(FailoverPlan.directlyTestable(node))
        XCTAssertThrowsError(try XrayConfigCompiler.singleNodeConfig(profile: node))
        config.feeds[0].excludeKeywords = ["Relay", "Other"]
        XCTAssertThrowsError(try SingboxConfigCompiler.diagnosticOutbounds(for: node, catalog: .init(config: config)))
    }

    func testNamedRelayWithoutGroupsAndBrokenChains() throws {
        for name in ["Relay", "Missing", "Exit"] {
            let node = try exit(name)
            let relay = ProxyProfile(id: "r", name: "Relay", host: "relay.example", port: 8888, source: "singbox", feed: "feed")
            let config = AppConfig(engine: .singbox, activeFeedID: "feed", profiles: [node, relay],
                                   feeds: [.init(id: "feed", name: "Test", kind: "singbox")])
            let chain = try? SingboxConfigCompiler.diagnosticOutbounds(for: node, catalog: .init(config: config))
            XCTAssertEqual(chain != nil, name == "Relay")
        }
    }

    func testLiveTokenRejectsRotatedCredentialsOtherEngineAndNewGroupChoice() throws {
        let node = try exit("Route")
        var config = AppConfig(engine: .mihomo, activeFeedID: "feed", profiles: [node],
                               feeds: [.init(id: "feed", name: "Test")])
        let token = try XCTUnwrap(ActiveNodeCatalog(config: config).probeToken(for: node))
        func compare(_ config: AppConfig) -> String? { ActiveNodeCatalog(config: config).probeToken(for: config.profiles[0]) }
        XCTAssertEqual(compare(config), token)
        config.profiles[0].password = "rotated"
        XCTAssertNotEqual(compare(config), token)
        config.profiles[0] = node
        config.engine = .singbox
        XCTAssertNotEqual(compare(config), token)
        config.engine = .mihomo
        config.groupSelections["Route"] = "New"
        XCTAssertNotEqual(compare(config), token)
        config.groupSelections = [:]
        config.feeds[0].syncedAt = Date()
        XCTAssertNotEqual(compare(config), token)
        var request = TunnelIPC.Request(command: .testDelay, nodeID: node.id, testURL: "https://example.com/204", timeoutMS: 5000)
        request.probeToken = token
        XCTAssertEqual(try TunnelIPC.Request.decode(request.encoded()).probeToken, token)
        XCTAssertFalse(String(decoding: try request.encoded(), as: UTF8.self).contains("private"))
    }

    func testIsolatedMihomoDoesNotDropDialerOrRebindStaleHost() throws {
        let body = Data("""
        proxies:
          - {name: A, type: http, server: a.example, port: 443, tls: true, dialer-proxy: B}
          - {name: B, type: http, server: b.example, port: 8080}
        """.utf8)
        let profiles = try ClashYAMLParser.parse(body).profiles
        let source = try MihomoConfigCompiler.DiagnosticSource(clashYAML: body)
        XCTAssertThrowsError(try source.yaml(for: profiles[0]))
        let yaml = try XCTUnwrap(compose(yaml: source.yaml(for: profiles[1])))
        XCTAssertEqual(yaml["proxies"]?.array().count, 1)
        var old = profiles[1]
        old.host = "old.example"
        XCTAssertThrowsError(try source.yaml(for: old))
    }
}
