import XCTest
@testable import FlyxMeshKit

final class SubscriptionContinuityTests: XCTestCase {
    private let feed = SubscriptionFeed(id: "source", name: "Source")
    private func node(_ id: String, source: String = "flyx", ip: String = "") -> ProxyProfile {
        ProxyProfile(id: id, name: "Tokyo", host: "edge.test", port: 443,
                     username: id, password: "pass", upstreamIP: ip, source: source, feed: feed.id)
    }

    private func refresh(_ nodes: [ProxyProfile], in config: inout AppConfig) -> [String: String] {
        var moved: [String: String] = [:]
        let incoming = SubscriptionImport(feed: feed, profiles: nodes, bodies: [:], formatErrors: [:])
        XCTAssertTrue(incoming.apply(to: &config) { moved[$0] = $1 })
        return moved
    }

    func testOnlyEmptyClientsAutomaticallySelectANewSubscription() {
        var online = feed
        online.url = "https://subscriptions.example/private"
        let incoming = SubscriptionImport(feed: online, profiles: [node("new")], bodies: [:], formatErrors: [:])
        var first = AppConfig()
        XCTAssertTrue(incoming.applyDownload(to: &first, allowFirstSource: true))
        XCTAssertEqual(first.activeFeedID, feed.id)

        var manual = node("manual")
        manual.feed = ""
        var existing = AppConfig(active: manual.id, profiles: [manual])
        XCTAssertTrue(incoming.applyDownload(to: &existing, allowFirstSource: true))
        XCTAssertNil(existing.activeFeedID)
        XCTAssertEqual(existing.active, manual.id)
        XCTAssertEqual(existing.feeds.map(\.id), [feed.id])

        var inactive = AppConfig(feeds: [.init(id: "earlier", name: "Saved")])
        XCTAssertTrue(incoming.applyDownload(to: &inactive, allowFirstSource: true))
        XCTAssertNil(inactive.activeFeedID)
        var changedDuringDownload = AppConfig()
        XCTAssertTrue(incoming.applyDownload(to: &changedDuringDownload, allowFirstSource: false))
        XCTAssertNil(changedDuringDownload.activeFeedID)
    }

    func testRotatedCredentialsKeepDormantSelectionAndScopedFavorites() {
        let selected = node("old", ip: "192.0.2.1")
        let updated = node("new")
        var unrelated = node("other")
        unrelated.name = "Osaka"
        var manual = selected
        manual.id = "manual"
        manual.feed = ""
        var config = AppConfig(active: selected.id, activeFeedID: feed.id, profiles: [manual, unrelated, selected], feeds: [feed])
        config.activateFeed(nil)
        let moved = refresh([unrelated, updated], in: &config)
        XCTAssertEqual(moved, ["old": "new"])
        XCTAssertEqual(config.active, manual.id)
        XCTAssertEqual(config.profiles.last?.upstreamIP, selected.upstreamIP)
        config.activateFeed(feed.id)
        XCTAssertEqual(config.active, updated.id)
        let original = selected.favoriteKey(for: .https)
        let another = "https:8:source:x:old"
        let keys: Set<String> = [original, updated.favoriteKey(for: .https), selected.favoriteKey(for: .xray), another]
        XCTAssertEqual(ProxyProfile.remapFavorites(keys, feed: feed.id, replacements: moved),
                       [updated.favoriteKey(for: .https), updated.favoriteKey(for: .xray), another])
    }

    func testExactMatchWinsAndAmbiguousEndpointsNeverShareAPin() {
        let old = node("old", ip: "192.0.2.1")
        let first = node("a"), second = node("b")
        var config = AppConfig(active: old.id, activeFeedID: feed.id, profiles: [old], feeds: [feed])
        XCTAssertTrue(refresh([first, node("old")], in: &config).isEmpty)
        XCTAssertEqual(config.profiles.map(\.upstreamIP), ["", old.upstreamIP])
        XCTAssertEqual(config.active, old.id)
        XCTAssertTrue(refresh([second], in: &config).isEmpty)
        XCTAssertEqual(config.profiles.first?.upstreamIP, "")
        config.profiles = [old]
        XCTAssertTrue(refresh([first, second], in: &config).isEmpty)
        XCTAssertEqual(config.profiles.map(\.upstreamIP), ["", ""])
    }

    func testFormatsMatchIndependentlyAndLegacyShareRequiresAnUnambiguousEndpoint() {
        let old = node("old", source: "share", ip: "192.0.2.1")
        let xray = node("x", source: "xray")
        let clash = node("c", source: "clash", ip: "192.0.2.2")
        var config = AppConfig(profiles: [old], feeds: [feed])
        XCTAssertEqual(refresh([xray], in: &config), [old.id: xray.id])
        XCTAssertEqual(config.profiles.first?.upstreamIP, old.upstreamIP)
        config.profiles = [old]
        XCTAssertTrue(refresh([xray, clash], in: &config).isEmpty)
        XCTAssertEqual(config.profiles.map(\.upstreamIP), ["", clash.upstreamIP])
        config.profiles = [old, clash]
        XCTAssertEqual(refresh([xray, node("c2", source: "clash")], in: &config), ["c": "c2"])
        XCTAssertEqual(config.profiles.map(\.upstreamIP), ["", clash.upstreamIP])
    }
}
