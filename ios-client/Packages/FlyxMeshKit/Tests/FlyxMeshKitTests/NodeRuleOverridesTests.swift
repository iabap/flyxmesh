import Foundation
import XCTest
import Yams
@testable import FlyxMeshKit

final class NodeRuleOverridesTests: XCTestCase {
    func testDisablingARuleOnlyChangesItsOwnSubscription() {
        let rule = FeedRule(type: .domain, value: "ads.example.com", action: .reject)
        let first = SubscriptionFeed(name: "First", rules: [rule])
        let second = SubscriptionFeed(name: "Second", rules: [rule])
        var config = AppConfig(activeFeedID: first.id, feeds: [first, second])
        config.setFeedRuleDisabled(true, rule: rule)
        XCTAssertTrue(config.enabledFeedRules(in: config.activeFeed).isEmpty)
        config.activateFeed(second.id)
        XCTAssertEqual(config.enabledFeedRules(in: config.activeFeed), [rule])
    }

    func testLegacyDecodingAndBackupRoundTrip() throws {
        let legacy = Data(#"{"version":2,"feeds":[{"id":"old","name":"Legacy","kind":"clash"}]}"#.utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: legacy)
        XCTAssertFalse(decoded.interruptOnSwitch)
        XCTAssertEqual(decoded.disabledFeedRules, [])
        XCTAssertEqual(decoded.feeds.first?.excludeKeywords, [])
        let legacyBackup = Data(#"{"engine":"https","mode":"rule","http_port":7890,"socks_port":7891,"feeds":[{"url":"https://example.com/sub"}]}"#.utf8)
        let legacyData = try JSONDecoder().decode(BackupData.self, from: legacyBackup)
        XCTAssertFalse(legacyData.interruptOnSwitch)
        XCTAssertEqual(legacyData.disabledFeedRules, [])
        XCTAssertEqual(legacyData.feeds?.first?.excludeKeywords, [])

        let feed = SubscriptionFeed(name: "Feed", url: "https://example.com/sub", excludeKeywords: [" Promo ", "/^usage/"])
        let proxy = CustomRule(type: .domainSuffix, value: "*.Example.com", action: .proxy, target: " Alternate ")
        var direct = CustomRule(type: .domain, value: "direct.example.com", action: .proxy, target: "Unused")
        direct.action = .direct
        let config = AppConfig(feeds: [feed], customRules: [proxy, direct], interruptOnSwitch: true,
                               disabledFeedRules: ["domain_suffix, .Ads.Example.com."])
        let wire = try jsonObject(JSONEncoder().encode(config))
        XCTAssertEqual(wire["interrupt_on_switch"] as? Bool, true)
        XCTAssertNotNil(wire["disabled_feed_rules"])
        XCTAssertEqual((wire["feeds"] as? [[String: Any]])?.first?["exclude_keywords"] as? [String], feed.excludeKeywords)
        let backup = try ConfigBackup.decode(ConfigBackup(config: config, includeSecrets: true).encoded())
        var restored = AppConfig()
        try backup.restore(into: &restored)
        XCTAssertTrue(restored.interruptOnSwitch)
        XCTAssertEqual(restored.disabledFeedRules, ["DOMAIN-SUFFIX,ads.example.com"])
        XCTAssertEqual(restored.feeds.first?.excludeKeywords, ["Promo", "/^usage/"])
        XCTAssertEqual(restored.customRules[0].target, "Alternate")
        XCTAssertNil(restored.customRules[1].target)
        XCTAssertEqual(FeedRule.signature(type: .ipCIDR, value: "2001:DB8::1/32"), "IP-CIDR,2001:db8::/32")
    }

    func testFilteringKeepsRawNodesAndProtectsBuiltinsAndGroupsAcrossSync() throws {
        let feed = SubscriptionFeed(id: "feed", name: "Feed", kind: "clash", groups: [
            .init(name: "Promo Group", type: .selector, members: ["PROMO notice", "usage 42"]),
            .init(name: "Main", type: .selector, members: ["Promo Group", "DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS", "Keep"])
        ])
        let nodes = ["PROMO notice", "usage 42", "Keep"].map {
            ProxyProfile(id: $0, name: $0, host: "example.com", port: 443, feed: feed.id)
        }
        var config = AppConfig(engine: .mihomo, active: nodes[0].id, activeFeedID: feed.id, profiles: nodes, feeds: [feed])
        XCTAssertThrowsError(try config.setExcludeKeywords(["/[/"], forFeedID: feed.id)) {
            XCTAssertEqual($0.localizedDescription, "无效的正则表达式：/[/")
        }
        try config.setExcludeKeywords(["promo", "/^USAGE [0-9]+$/", "/^(direct|reject.*|compatible|pass)$/"], forFeedID: feed.id)
        XCTAssertEqual(config.excludedNodeNames(in: try XCTUnwrap(config.activeFeed)), ["PROMO notice", "usage 42"])
        XCTAssertEqual(config.activeProfiles.map(\.name), ["Keep"])
        XCTAssertEqual(config.active, nodes[2].id)
        XCTAssertEqual(config.activePolicyGroups.first?.members, ["DIRECT"])
        XCTAssertEqual(config.activePolicyGroups.last?.members, feed.groups.last?.members)
        XCTAssertEqual(config.profiles, nodes)

        SubscriptionImport(feed: feed, profiles: nodes, bodies: [:], formatErrors: [:]).apply(to: &config)
        XCTAssertEqual(config.activeFeed?.excludeKeywords.count, 3)
        try config.setExcludeKeywords([], forFeedID: feed.id)
        XCTAssertEqual(config.activeProfiles, nodes)
        XCTAssertEqual(config.activePolicyGroups, feed.groups)
    }

    func testMihomoFiltersRawNodesAndRulesAndResolvesOverrideTargets() throws {
        let raw = Data("""
        proxies:
          - {name: Promo notice, type: http, server: promo.example.com, port: 80}
          - {name: Keep, type: http, server: keep.example.com, port: 80}
        proxy-groups:
          - {name: Promo Group, type: select, proxies: [Promo notice]}
          - {name: PROXY, type: select, proxies: [Promo Group, Keep, REJECT-DROP, PASS]}
        rules:
          - DOMAIN-SUFFIX,Ads.Example.com,REJECT
          - DOMAIN,other.example.com,Promo notice
          - MATCH,PROXY
        """.utf8)
        var config = AppConfig(engine: .mihomo)
        let imported = try SubscriptionService().importOffline(raw, format: .clash)
        imported.apply(to: &config)
        try config.setExcludeKeywords(["/promo/"], forFeedID: imported.feed.id)
        config.disabledFeedRules = ["DOMAIN-SUFFIX,ads.example.com"]
        config.customRules = [
            .init(type: .domain, value: "alt.example.com", action: .proxy, target: "Promo Group"),
            .init(type: .domain, value: "stale.example.com", action: .proxy, target: "Promo notice")
        ]

        let data = try MihomoConfigCompiler.compile(config: config, clashYAML: raw)
        let root = try XCTUnwrap(Yams.load(yaml: String(decoding: data, as: UTF8.self)) as? [String: Any])
        XCTAssertEqual((root["proxies"] as? [[String: Any]])?.compactMap { $0["name"] as? String }, ["Keep"])
        let groups = try XCTUnwrap(root["proxy-groups"] as? [[String: Any]])
        XCTAssertEqual(groups[0]["proxies"] as? [String], ["DIRECT"])
        XCTAssertEqual(groups[1]["proxies"] as? [String], ["Promo Group", "Keep", "REJECT-DROP", "PASS"])
        let rules = try XCTUnwrap(root["rules"] as? [String])
        XCTAssertFalse(rules.contains { $0.lowercased().contains("ads.example.com") })
        XCTAssertTrue(rules.contains("DOMAIN,alt.example.com,Promo Group"))
        XCTAssertTrue(rules.contains("DOMAIN,stale.example.com,PROXY"))
        XCTAssertTrue(rules.contains("DOMAIN,other.example.com,PROXY"))
        XCTAssertEqual(RuleEngine(config: config).evaluate(host: "alt.example.com").target, "Promo Group")
        XCTAssertEqual(RuleEngine(config: config).evaluate(host: "stale.example.com").target, "PROXY")
        XCTAssertEqual(RuleEngine(config: config).evaluate(host: "ads.example.com").layer, .fallback)
    }

    func testSingboxStripsOnlyDisabledEntriesAndNeverProducesAnEmptySelectorOrCatchAll() throws {
        let raw = Data("""
        {"outbounds":[
          {"type":"http","tag":"Usage","server":"usage.example.com","server_port":80},
          {"type":"http","tag":"Keep","server":"keep.example.com","server_port":80},
          {"type":"selector","tag":"Usage Group","outbounds":["Usage"],"default":"Usage"},
          {"type":"selector","tag":"PROXY","outbounds":["Keep","Usage Group"],"default":"Keep"}],
         "route":{"final":"PROXY","rules":[
           {"domain_suffix":[".ads.example.com","keep.example.com"],"action":"reject"},
           {"domain":["ads.example.com"],"domain_keyword":["safe"],"outbound":"Usage"},
           {"ip_cidr":["203.0.113.8/24","8.8.8.8/32"],"outbound":"PROXY"},
           {"process_name":["blocked","allowed"],"outbound":"PROXY"},
           {"domain":["ads.example.com"],"port":[443],"action":"reject"}]}}
        """.utf8)
        let imported = try SubscriptionService().importOffline(raw, format: .singbox)
        var config = AppConfig(engine: .singbox)
        imported.apply(to: &config)
        try config.setExcludeKeywords(["usage"], forFeedID: imported.feed.id)
        config.disabledFeedRules = ["DOMAIN-SUFFIX,ads.example.com", "DOMAIN,ads.example.com",
                                    "IP-CIDR,203.0.113.0/24", "PROCESS-NAME,blocked"]
        config.customRules = [.init(type: .domain, value: "override.example.com", action: .proxy, target: "Usage Group")]

        let compiled = try SingboxConfigCompiler.compileWithControlTargets(config: config, singboxJSON: raw)
        let root = try jsonObject(compiled.configuration)
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        XCTAssertFalse(outbounds.contains { $0["tag"] as? String == "Usage" })
        let selector = try XCTUnwrap(outbounds.first { $0["tag"] as? String == "Usage Group" })
        XCTAssertEqual(selector["outbounds"] as? [String], ["flyxmesh-direct"])
        XCTAssertNil(selector["default"])
        XCTAssertEqual(compiled.groupTargets["Usage Group"]?.members["DIRECT"], "flyxmesh-direct")
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first { $0["domain"] as? [String] == ["override.example.com"] }?["outbound"] as? String, "Usage Group")
        XCTAssertEqual(rules.first { $0["action"] as? String == "reject" }?["domain_suffix"] as? [String], ["keep.example.com"])
        XCTAssertEqual(rules.first { $0["domain_keyword"] as? [String] == ["safe"] }?["outbound"] as? String, "PROXY")
        XCTAssertTrue(rules.contains { $0["ip_cidr"] as? [String] == ["8.8.8.8/32"] })
        XCTAssertTrue(rules.contains { $0["process_name"] as? [String] == ["allowed"] })
        XCTAssertFalse(rules.contains { $0["port"] != nil })
    }

    func testXrayUsesNamedGroupAndFallsBackWhenTargetIsFiltered() throws {
        let feed = SubscriptionFeed(id: "feed", name: "Feed", groups: [
            .init(name: "Alternate", type: .selector, members: ["Promo", "Second"])
        ], rules: [
            .init(type: .domain, value: "disabled.example.com", action: .reject)
        ])
        let nodes = ["Promo", "Primary", "Second"].map { name in
            ProxyProfile(id: name, name: name, host: "\(name.lowercased()).example.com", port: 443, feed: feed.id)
        }
        var config = AppConfig(engine: .xray, active: nodes[0].id, activeFeedID: feed.id, profiles: nodes, feeds: [feed],
                               customRules: [
                                   .init(type: .domain, value: "alt.example.com", action: .proxy, target: "Alternate"),
                                   .init(type: .domain, value: "stale.example.com", action: .proxy, target: "Promo")
                               ], xrayGroups: ["Alternate": "Promo"], disabledFeedRules: ["DOMAIN,disabled.example.com"])
        try config.setExcludeKeywords(["promo"], forFeedID: feed.id)
        XCTAssertEqual(config.active, "Primary")
        let root = try jsonObject(XrayConfigCompiler.compile(config: config))
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        let route = try XCTUnwrap(root["routing"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let exit = try XCTUnwrap(rules.first { $0["domain"] as? [String] == ["full:alt.example.com"] }?["outboundTag"] as? String)
        XCTAssertTrue(exit.hasPrefix("node-"))
        let alternate = try XCTUnwrap(outbounds.first { $0["tag"] as? String == exit })
        let settings = try XCTUnwrap(alternate["settings"] as? [String: Any])
        XCTAssertEqual(settings["address"] as? String, "second.example.com")
        XCTAssertEqual(rules.first { $0["domain"] as? [String] == ["full:stale.example.com"] }?["outboundTag"] as? String, "proxy")
        XCTAssertFalse(rules.contains { $0["domain"] as? [String] == ["full:disabled.example.com"] })
    }

    func testTraceResolvesLiveAndSavedGroupsAndDetectsCycles() {
        let feed = SubscriptionFeed(id: "trace", name: "Trace", kind: "clash", groups: [
            .init(name: "PROXY", type: .selector, members: ["Auto"]),
            .init(name: "Auto", type: .urltest, members: ["First", "Second", "PROXY"])
        ])
        let nodes = ["First", "Second"].map { ProxyProfile(name: $0, host: "proxy.example.com", port: 443, feed: feed.id) }
        let config = AppConfig(engine: .mihomo, mode: .global, activeFeedID: feed.id, groupSelections: ["Auto": "First"],
                               profiles: nodes, feeds: [feed])
        let decision = RuleEngine(config: config).evaluate(host: "example.com")
        XCTAssertEqual(DiagnosticsService.traceRoute(decision, config: config, liveMembers: [:]).chain, ["PROXY", "Auto", "First"])
        let live = DiagnosticsService.traceRoute(decision, config: config, liveMembers: ["Auto": "Second"])
        XCTAssertEqual(live.chain, ["PROXY", "Auto", "Second"])
        XCTAssertEqual(live.exitProtocol, "https")
        let cycle = DiagnosticsService.traceRoute(decision, config: config, liveMembers: ["Auto": "PROXY"])
        XCTAssertEqual(cycle.status, .failed)
        XCTAssertEqual(cycle.chain, ["PROXY", "Auto", "PROXY"])
    }
}
