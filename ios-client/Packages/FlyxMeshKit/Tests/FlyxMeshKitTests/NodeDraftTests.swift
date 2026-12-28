import XCTest
@testable import FlyxMeshKit

final class NodeDraftTests: XCTestCase {
    func testCleanEditedOptionsKeepPinsInCompilersAndFullBackup() throws {
        let source = try ShareURIParser.parse("https://old-user:old-password@old.example:443?%73ni=old.example&pcs=a%2B%3D&vcn=name.test&insecure=1&alpn=h2#Alpha")
        var draft = NodeDraft(source)
        draft.node.host = "new.example"
        draft.port = "444"
        draft.node.username = ""
        draft.node.password = ""
        draft.node.sni = ""
        draft.node.insecure = false
        var config = AppConfig(active: source.id, profiles: [source])
        let updated = try draft.apply(to: &config)
        XCTAssertEqual(updated.rawURI, "https://new.example:444?pcs=a%2B%3D&vcn=name.test&alpn=h2")
        let options = try XCTUnwrap(updated.outboundJSON)
        let singbox = try SingboxConfigCompiler.outboundJSON(for: updated)
        let xray = try XrayConfigCompiler.outbound(for: updated)
        for data in [options, singbox, try jsonData(xray)] {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("old"))
        }
        let tls = try XCTUnwrap(try jsonObject(singbox)["tls"] as? [String: Any])
        XCTAssertNil(tls["insecure"])
        XCTAssertEqual(tls["alpn"] as? [String], ["h2"])
        let stream = try XCTUnwrap(xray["streamSettings"] as? [String: Any])
        let settings = try XCTUnwrap(stream["tlsSettings"] as? [String: Any])
        XCTAssertEqual(settings["pinnedPeerCertSha256"] as? String, "a+=")
        let exported = try ConfigBackup(config: config, includeSecrets: true).encoded()
        var restored = AppConfig()
        _ = try ConfigBackup.decode(exported).restore(into: &restored)
        XCTAssertEqual(restored.profiles.first?.rawURI, updated.rawURI)
        XCTAssertEqual(restored.profiles.first?.outboundJSON, options)

        draft = NodeDraft(updated)
        draft.saveCopy = true
        XCTAssertEqual(try draft.apply(to: &config).rawURI, updated.rawURI)
    }

    func testCannotCopyAnIsolatedRelay() throws {
        let node = ProxyProfile(id: "remote", host: "relay.example", port: 443, feed: "source",
                                outboundJSON: try jsonData(["type": "http", "detour": "gateway"]))
        var config = AppConfig(profiles: [node])
        XCTAssertFalse(NodeDraft.canCopy(node))
        XCTAssertThrowsError(try NodeDraft(node).apply(to: &config))
        XCTAssertEqual(config.profiles, [node])
    }

    func testLocalValidationAndNormalizedEndpoint() throws {
        var draft = NodeDraft()
        XCTAssertFalse(draft.dirty)
        draft.node.host = "https://edge.example/route?sig=private"
        draft.port = "65536"
        draft.node.username = "bad:user"
        draft.node.sni = "two names"
        draft.node.upstreamIP = "10.0.0.300"
        XCTAssertEqual(Set(draft.issues.keys), Set(NodeDraft.Field.allCases))
        XCTAssertFalse(draft.issues.values.joined().contains("private"))
        var current = AppConfig()
        XCTAssertThrowsError(try draft.apply(to: &current))
        XCTAssertTrue(current.profiles.isEmpty)
        for value in ["999.0.0.1", "[::1", "example.com:443", "a-.net"] {
            draft.node.host = value
            XCTAssertNotNil(draft.issues[.host])
        }
        draft.node.password = "bad\tpassword"
        XCTAssertNotNil(draft.issues[.password])
        draft = NodeDraft()
        draft.node.host = " [2001:db8::1] "
        draft.port = " 65535 "
        let added = try draft.apply(to: &current)
        XCTAssertEqual(added.name, "2001:db8::1")
        XCTAssertEqual(added.port, 65535)
        XCTAssertEqual(current.activeProfile?.id, added.id)
        XCTAssertThrowsError(try draft.apply(to: &current))
    }

    func testStaleEditsAndCopiesRespectSource() throws {
        let original = ProxyProfile(id: "manual", host: "manual.test", port: 443, username: "demo", password: "secret")
        var draft = NodeDraft(original)
        draft.node.username = ""
        draft.node.password = ""
        draft.node.host = "new.test"
        var current = AppConfig(mode: .direct, profiles: [original])
        let edited = try draft.apply(to: &current)
        XCTAssertEqual(edited.host, "new.test")
        XCTAssertEqual(edited.username, "")
        XCTAssertEqual(edited.password, "")
        XCTAssertEqual(current.mode, .direct)
        XCTAssertThrowsError(try draft.apply(to: &current))
        current.profiles = []
        XCTAssertThrowsError(try draft.apply(to: &current))
        XCTAssertTrue(current.profiles.isEmpty)

        let feed = SubscriptionFeed(id: "remote", name: "Remote")
        let node = ProxyProfile(id: "r", name: "Tokyo", host: "edge.example", port: 443, source: "flyx", feed: feed.id)
        current = AppConfig(active: node.id, activeFeedID: feed.id, profiles: [node], feeds: [feed])
        draft = NodeDraft(node)
        draft.saveCopy = false
        XCTAssertThrowsError(try draft.apply(to: &current))
        draft.saveCopy = true
        draft.node.sni = "copy.example"
        let copy = try draft.apply(to: &current)
        XCTAssertEqual(current.profiles.first, node)
        XCTAssertEqual(current.active, node.id)
        XCTAssertEqual(current.activeFeedID, feed.id)
        XCTAssertNotEqual(copy.id, node.id)
        XCTAssertEqual(copy.feed, "")
        XCTAssertEqual(copy.sni, "copy.example")
        XCTAssertEqual(copy.name, "Tokyo · 副本")
    }
}
