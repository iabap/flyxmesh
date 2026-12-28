import Foundation
import XCTest
@testable import FlyxMeshKit

final class BackupRoutingTests: XCTestCase {
    func testBackupPlanComparesPrivateSettingsWithoutExposingValues() throws {
        let current = AppConfig(settings: .init(proxyBypass: "old-private.test"),
                                delayTestURL: "https://speed.example.com/204?sig=old-private")
        let next = AppConfig(settings: .init(proxyBypass: "new-private.test"),
                             delayTestURL: "https://speed.example.com/204?sig=new-private",
                             autoFailover: true, ruleFallback: .direct, interruptOnSwitch: true)
        let plan = try BackupPlan(backup: ConfigBackup(config: next, includeSecrets: true), current: current, isRunning: false)
        XCTAssertTrue(plan.delayChanged && plan.bypassChanged)
        XCTAssertEqual(plan.before.delayPreset, .custom)
        XCTAssertEqual(plan.after.delayPreset, .custom)
        XCTAssertEqual(plan.before.bypass, 1)
        XCTAssertEqual(plan.after.bypass, 1)
        XCTAssertTrue(plan.after.autoFailover && plan.after.interruptOnSwitch)
        XCTAssertFalse(plan.after.insecure)
        XCTAssertEqual(plan.after.fallback, .direct)
        let visible = String(reflecting: [plan.before, plan.after])
        XCTAssertFalse(visible.contains("private") || visible.contains("speed.example.com"))
        let explicit = AppConfig(delayTestURL: "https://www.gstatic.com/generate_204")
        let unchanged = try BackupPlan(backup: ConfigBackup(config: explicit), current: AppConfig(), isRunning: false)
        XCTAssertFalse(unchanged.delayChanged)
        XCTAssertEqual(unchanged.after.delayPreset, .gstatic)
    }

    func testListenerEditorAndBackupAgreeOnSettings() throws {
        let original = ProxySettings(allowLAN: true, hotkeys: ["toggle_tun": "Alt+T"])
        var draft = LocalProxyDraft(settings: original)
        draft.http = " 18080 "
        draft.socks = "65535"
        draft.bypass = "*.Example.test;10.0.0.0/8\r\n*.example.test,<local>"
        let next = try draft.applying(to: original, running: false)
        XCTAssertEqual(next, ProxySettings(httpPort: 18080, socksPort: 65535, allowLAN: true,
                                           proxyBypass: "*.Example.test;10.0.0.0/8;<local>", hotkeys: original.hotkeys))
        let backup = ConfigBackup(config: AppConfig(settings: next))
        var restored = AppConfig()
        _ = try backup.restore(into: &restored)
        XCTAssertEqual(restored.settings, next)
        XCTAssertThrowsError(try draft.applying(to: original, running: true))
        draft.http = "7890"
        draft.socks = "7891"
        XCTAssertEqual(try draft.applying(to: original, running: true).proxyBypass, next.proxyBypass)
    }

    func testListenerEditorRejectsPortCollisionsAndInvalidBypass() {
        let original = ProxySettings()
        var draft = LocalProxyDraft(settings: original)
        for input in ["0", "65536", "7891", "-1", "+1", "1.5", ""] {
            draft.http = input
            XCTAssertThrowsError(try draft.applying(to: original, running: false))
        }
        draft.http = "7890"
        for value in ["a b", "https://example.test", String(repeating: "a", count: 4097)] {
            draft.bypass = value
            XCTAssertThrowsError(try draft.applying(to: original, running: false))
        }
    }

    func testTunnelSnapshotDecodesOldHTTPOnlyAndTracksBoundSocksPort() throws {
        var snapshot = TunnelSnapshot(state: .running, engine: .xray, localProxyPort: 17001)
        let previous = try JSONEncoder().encode(snapshot)
        XCTAssertNil(try JSONDecoder().decode(TunnelSnapshot.self, from: previous).connectionStatus.localSOCKSPort)
        snapshot.localSOCKSPort = 17003
        let decoded = try JSONDecoder().decode(TunnelSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded.connectionStatus.localSOCKSPort, 17003)
    }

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

    func testReviewUsesTheSameCandidateAndGuardsNewerSettingsAndPorts() throws {
        let backup = try ConfigBackup.decode(Data(desktop.utf8))
        let config = AppConfig(settings: ProxySettings(httpPort: 8080, socksPort: 8081),
                               feeds: [.init(name: "Pending", url: "https://pending.example/sub", autoSync: true)])
        let plan = try BackupPlan(backup: backup, current: config, isRunning: true)
        XCTAssertEqual(plan.before.feeds, 1)
        XCTAssertEqual(plan.after.feeds, 3)
        XCTAssertEqual(plan.after.httpPort, plan.before.httpPort)
        XCTAssertEqual(plan.after.socksPort, plan.before.socksPort)
        XCTAssertTrue(plan.summary.portsKeptRunning)
        XCTAssertTrue(plan.includesSecrets)
        XCTAssertTrue(plan.rulesChanged)
        XCTAssertNotNil(plan.exportedAt)
        XCTAssertEqual(plan.after.engine, .singbox)
        XCTAssertEqual(plan.after.manual, 1)
        let candidate = try plan.applying(to: config, isRunning: true, syncNewFeeds: true)
        let paused = try plan.applying(to: config, isRunning: true, syncNewFeeds: false)
        XCTAssertEqual(candidate.feeds.map(\.id), paused.feeds.map(\.id))
        XCTAssertEqual(candidate.customRules.map(\.id), paused.customRules.map(\.id))
        XCTAssertEqual(paused.feeds.map(\.autoSync), [true, false, false])
        XCTAssertEqual(config.feeds.count, 1)
        XCTAssertTrue(config.profiles.isEmpty)
        var changed = config
        changed.mode = .direct
        XCTAssertFalse(plan.isCurrent(changed, isRunning: true))
        XCTAssertThrowsError(try plan.applying(to: config, isRunning: false, syncNewFeeds: true))
        XCTAssertThrowsError(try plan.applying(to: changed, isRunning: true, syncNewFeeds: true))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let shared = try SharedStore(directory: directory)
        try shared.saveConfig(config)
        try shared.saveConfig(paused, ifUnchanged: config)
        try shared.saveConfig(changed)
        XCTAssertThrowsError(try shared.saveConfig(candidate, ifUnchanged: config))
        XCTAssertEqual(try shared.loadConfig().mode, .direct)
    }

    func testReviewMatchesOfflineSettingsByCompactIDAndCountsMissingOnlyOnce() throws {
        let original = SubscriptionFeed(name: "Offline", excludeKeywords: ["hide"])
        let saved = ConfigBackup(config: AppConfig(feeds: [original]), includeSecrets: true)
        var backup = try ConfigBackup.decode(saved.encoded())
        let compact = try XCTUnwrap(backup.data.feeds?.first?.id)
        XCTAssertEqual(compact, original.id.lowercased().replacingOccurrences(of: "-", with: ""))
        let missing = BackupFeed(url: "", excludeKeywords: ["unknown"], id: String(repeating: "a", count: 32))
        backup.data.feeds?.append(contentsOf: [missing, missing])
        var offline = original
        offline.excludeKeywords = []
        let current = AppConfig(feeds: [offline])
        let plan = try BackupPlan(backup: backup, current: current, isRunning: false)
        XCTAssertEqual(plan.summary.skippedOfflineFeeds, 1)
        XCTAssertEqual(plan.summary.feedsExisting, 1)
        XCTAssertEqual(plan.summary.feedsAdded, 0)
        let next = try plan.applying(to: current, isRunning: false, syncNewFeeds: false)
        XCTAssertEqual(next.feeds.first?.excludeKeywords, ["hide"])
        XCTAssertEqual(next.feeds.first?.id, original.id)
        var desktopOnly = BackupFeed(url: "", id: compact)
        desktopOnly.useSubscriptionDNS = true
        backup.data.feeds = [desktopOnly]
        let dnsPlan = try BackupPlan(backup: backup, current: next, isRunning: false)
        XCTAssertTrue(dnsPlan.hasDesktopDNS)
        XCTAssertEqual(try dnsPlan.applying(to: next, isRunning: false, syncNewFeeds: false).feeds, next.feeds)
        XCTAssertNil(ConfigBackup(config: next).data.feeds)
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
