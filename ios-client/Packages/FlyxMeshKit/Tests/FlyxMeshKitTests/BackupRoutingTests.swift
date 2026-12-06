import Foundation
import XCTest
@testable import FlyxMeshKit

final class BackupRoutingTests: XCTestCase {
    private let desktop = """
    {
      "format":"flyxmesh-backup","version":1,"exported_at":"2026-12-05T04:36:22.162110437Z",
      "includes_secrets":true,
      "data":{
        "engine":"singbox","mode":"rule","delay_test_url":"https://DELAY.example.com/test#fragment",
        "auto_failover":true,"theme":"","http_port":7890,"socks_port":7891,"allow_lan":true,
        "custom_rules":[{"id":"","type":"domain-suffix","value":" *.Example.com. ","action":"proxy","enabled":true},
                        {"id": "app","type":"process-name","value":" Browser.exe ","action":"direct","enabled":true}],
        "rule_fallback":"auto","proxy_bypass":"localhost,127.*;LOCALHOST",
        "hotkeys":{"cycle_mode":"shift+ctrl+m"},"xray_groups":{"Proxy":"Node"},
        "profiles":[{"id":"manual","name":"Home","host":"node.invalid","port":443,"username":"user",
                     "password":"fixture-password","source":"manual","upstream_ip":"203.0.113.6"}],
        "feeds":[{"name":"Updated","url":"https://feed.invalid/open_api/sub/id?token=fixture#ignored","kind":"flyx","auto_sync":true},
                 {"name":"First","url":"https://new.invalid/sub","kind":"auto","auto_sync":true},
                 {"name":"Last","url":"https://NEW.invalid/sub#ignored","kind":"mihomo","auto_sync":false}]
      }
    }
    """

    func testDesktopRoundTripAndRestoreMergesWithoutLosingNodePins() throws {
        let backup = try ConfigBackup.decode(Data(desktop.utf8))
        let roundTrip = try ConfigBackup.decode(backup.encoded())
        XCTAssertEqual(try backup.validated(), try roundTrip.validated())
        XCTAssertEqual(try roundTrip.validated().hotkeys, ["cycle_mode": "Ctrl+Shift+M"])
        XCTAssertEqual(try roundTrip.validated().ruleFallback, "")
        var config = AppConfig(settings: ProxySettings(httpPort: 8000, socksPort: 8001), active: "cached", activeFeedID: "original",
                               profiles: [ProxyProfile(id: "cached", host: "cached.invalid", port: 443, feed: "original")],
                               feeds: [SubscriptionFeed(id: "original", name: "Old",
                                                        url: "https://FEED.invalid/open_api/sub/id?token=fixture&format=singbox", kind: "flyx",
                                                        meta: SubscriptionMeta(totalBytes: 92))])
        let summary = try roundTrip.restore(into: &config, isRunning: true)
        XCTAssertEqual(summary.customRules, 2)
        XCTAssertEqual(summary.profiles, 1)
        XCTAssertEqual(summary.feedsAdded, 1)
        XCTAssertEqual(summary.feedsExisting, 1)
        XCTAssertTrue(summary.portsKeptRunning)
        XCTAssertEqual(config.settings.httpPort, 8000)
        XCTAssertEqual(config.settings.proxyBypass, "localhost;127.*")
        XCTAssertEqual(config.delayTestURL, "https://delay.example.com/test")
        XCTAssertTrue(config.autoFailover)
        XCTAssertEqual(config.theme, .system)
        XCTAssertEqual(config.customRules.map(\.value), ["example.com", "Browser.exe"])
        XCTAssertEqual(config.profiles.last?.password, "fixture-password")
        XCTAssertEqual(config.profiles.last?.upstreamIP, "203.0.113.6")
        XCTAssertEqual(config.active, "cached")
        XCTAssertEqual(config.feeds[0].id, "original")
        XCTAssertEqual(config.feeds[0].name, "Updated")
        XCTAssertEqual(config.feeds[0].meta?.totalBytes, 92)
        XCTAssertEqual(config.feeds[1].name, "Last")
        let repeated = try backup.restore(into: &config)
        XCTAssertEqual(repeated.feedsAdded, 0)
        XCTAssertEqual(repeated.feedsExisting, 2)

        let redacted = try ConfigBackup(config: config).encoded()
        let output = String(decoding: redacted, as: UTF8.self)
        for secret in ["profiles", "feeds", "fixture-password", "token=fixture", "node.invalid", "cached.invalid"] {
            XCTAssertFalse(output.contains(secret))
        }
        let exported = try ConfigBackup(config: config, includeSecrets: true).encoded()
        let decoded = try ConfigBackup.decode(exported)
        XCTAssertEqual(decoded.data.profiles?.map(\.id), ["manual"])
        XCTAssertEqual(decoded.data.feeds?.count, 2)
    }

    func testBackupValidationAndConflictAreAtomic() throws {
        func replacing(_ find: String, with replacement: String) throws -> ConfigBackup {
            try ConfigBackup.decode(Data(desktop.replacingOccurrences(of: find, with: replacement).utf8))
        }
        XCTAssertThrowsError(try replacing("\"version\":1", with: "\"version\":2"))
        XCTAssertThrowsError(try replacing("\"includes_secrets\":true", with: "\"includes_secrets\":false"))
        XCTAssertThrowsError(try replacing("\"http_port\":7890", with: "\"http_port\":7891"))
        XCTAssertThrowsError(try replacing("*.Example.com.", with: "192.0.2.3"))
        XCTAssertThrowsError(try replacing("https://new.invalid/sub", with: "file:///tmp/config"))
        XCTAssertThrowsError(try replacing("https://DELAY.example.com/test", with: "http://127.0.0.1/test"))
        let backup = try ConfigBackup.decode(Data(desktop.utf8))
        var config = AppConfig(profiles: [ProxyProfile(id: "manual", host: "other.invalid", port: 443, feed: "subscribed")])
        let previous = config
        XCTAssertThrowsError(try backup.restore(into: &config))
        XCTAssertEqual(config, previous)
    }

    func testIOSManualNodeExtensionKeepsDesktopProfilesCompatible() throws {
        let profile = try ShareURIParser.parse("trojan://example-password@edge.example.org#Edge")
        let original = AppConfig(engine: .singbox, profiles: [profile])
        let data = try ConfigBackup(config: original, includeSecrets: true).encoded()
        let decoded = try ConfigBackup.decode(data)
        XCTAssertNil(decoded.data.profiles)
        XCTAssertEqual(decoded.data.iosProfiles?.first?.rawURI, profile.rawURI)
        var config = AppConfig()
        try decoded.restore(into: &config)
        XCTAssertEqual(config.activeProfile?.protocolName, "trojan")
        XCTAssertEqual(config.activeProfile?.source, "manual")
    }

    func testRoutingPrecedenceAndCIDRs() throws {
        let custom = [
            CustomRule(type: .domain, value: "https://match.example.org:443/path", action: .reject),
            CustomRule(type: .domainSuffix, value: "*.EXAMPLE.org.", action: .proxy),
            CustomRule(type: .domainKeyword, value: "blocked", action: .reject, enabled: false),
            CustomRule(type: .ipCIDR, value: "203.0.113.245/24", action: .reject),
            CustomRule(type: .ipCIDR, value: "2001:db8:1::123/48", action: .proxy)
        ]
        let feed = [
            FeedRule(type: .domainSuffix, value: "example.org", action: .direct),
            FeedRule(type: .domainKeyword, value: "blocked", action: .reject, target: "REJECT")
        ]
        let engine = RuleEngine(customRules: custom, feedRules: feed, feedDefault: .proxy, feedDefaultTarget: "Nodes")
        XCTAssertEqual(engine.evaluate(host: "MATCH.example.org.").action, .reject)
        XCTAssertEqual(engine.evaluate(host: "a.example.org").layer, .custom)
        XCTAssertEqual(engine.evaluate(host: "a.example.org").action, .proxy)
        XCTAssertEqual(engine.evaluate(host: "blocked.example.net").layer, .feed)
        XCTAssertEqual(engine.evaluate(host: "none.example.net").target, "Nodes")
        XCTAssertEqual(engine.evaluate(host: "203.0.113.1").action, .reject)
        XCTAssertEqual(engine.evaluate(host: "dns.example.net", resolvedAddresses: ["203.0.113.8"]).action, .reject)
        XCTAssertEqual(engine.evaluate(host: "[2001:db8:1::9]").layer, .custom)
        XCTAssertEqual(engine.evaluate(host: "2001:db8:2::9").layer, .fallback)
        XCTAssertEqual(try custom[3].normalized().value, "203.0.113.0/24")
        XCTAssertEqual(try custom[4].normalized().value, "2001:db8:1::/48")
        XCTAssertEqual(try CustomRule(type: .ipCIDR, value: "::ffff:203.0.113.1", action: .direct).normalized().value, "203.0.113.1/32")
        for host in ["localhost", "test.localhost", "test.local", "100.64.0.1", "169.254.2.3", "127.0.0.1",
                     "10.5.3.4", "::", "::1", "::ffff:192.168.1.2", "fe80::a", "fc01::ffff"] {
            XCTAssertEqual(engine.evaluate(host: host).layer, .protection, host)
            XCTAssertEqual(RuleEngine(mode: .global).evaluate(host: host).action, .direct, host)
        }
        XCTAssertEqual(engine.evaluate(host: "public.example.org", resolvedAddresses: ["192.168.2.1"]).layer, .protection)
        XCTAssertEqual(RuleEngine(mode: .global, customRules: custom).evaluate(host: "match.example.org").action, .proxy)
        XCTAssertEqual(RuleEngine(mode: .direct, customRules: custom).evaluate(host: "match.example.org").action, .direct)
        XCTAssertEqual(RuleEngine(fallback: .direct, feedDefault: .proxy).evaluate(host: "example.com").action, .direct)
        XCTAssertEqual(RuleEngine().evaluate(host: "example.com").action, .direct)
    }
}
