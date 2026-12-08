import XCTest
@testable import FlyxMeshKit

final class ActiveSourceTests: XCTestCase {
    private let home = PolicyGroup(name: "代理", type: .selector, members: ["日常-香港", "日常-狮城", "DIRECT"])
    private let gemini = PolicyGroup(name: "Gemini / Chat", type: .selector, members: ["代理", "日常-狮城", "REJECT"])
    private let automatic = PolicyGroup(name: "最快", type: .urltest, members: ["日常-香港", "日常-狮城"])

    private func node(_ id: String, _ name: String, feed: String = "") -> ProxyProfile {
        ProxyProfile(id: id, name: name, host: "\(id).example.net", port: 443, feed: feed)
    }

    private func config() -> AppConfig {
        let groups = [home, gemini, automatic]
        let daily = SubscriptionFeed(id: "daily", name: "日常 + AI", kind: "clash", groups: groups,
                                     rules: [FeedRule(type: .domain, value: "gemini.example", action: .proxy, target: gemini.name)],
                                     defaultAction: .proxy, defaultTarget: home.name)
        let other = SubscriptionFeed(id: "other", name: "美西", kind: "clash", groups: groups)
        return AppConfig(engine: .mihomo, active: "manual-b", profiles: [
            node("manual-a", "Manual A"),
            node("manual-b", "Manual B"),
            node("hk", "日常-香港", feed: "daily"),
            node("sg", "日常-狮城", feed: "daily"),
            node("other-sg", "日常-狮城", feed: "other")
        ], feeds: [daily, other])
    }

    func testActivationIsExclusiveAndRemembersEachSourcesChoices() throws {
        var config = config()
        XCTAssertNil(config.activeFeed)
        XCTAssertEqual(config.activeProfiles.map(\.id), ["manual-a", "manual-b"])
        config.activateFeed("daily")
        XCTAssertEqual(config.activeProfiles.map(\.id), ["hk", "sg"])
        XCTAssertEqual(config.primaryPolicyGroup, home)
        config.active = "sg"
        XCTAssertTrue(config.selectGroupMember("日常-狮城", in: home.name))
        XCTAssertTrue(config.selectGroupMember("REJECT", in: gemini.name))
        XCTAssertEqual(config.displayedNodeName, "日常-狮城")
        XCTAssertNil(config.selectedGroup)

        config.activateFeed("other")
        XCTAssertEqual(config.activeProfile?.id, "other-sg")
        XCTAssertTrue(config.groupSelections.isEmpty)
        XCTAssertEqual(config.selectedMember(in: gemini), "代理")
        XCTAssertTrue(config.selectGroupMember("DIRECT", in: home.name))

        config.activateFeed(nil)
        XCTAssertEqual(config.activeProfile?.id, "manual-b")
        XCTAssertTrue(config.activePolicyGroups.isEmpty)
        config = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        config.activateFeed("daily")
        XCTAssertEqual(config.activeProfile?.id, "sg")
        XCTAssertEqual(config.groupSelections, [home.name: "日常-狮城", gemini.name: "REJECT"])
        config.activateFeed("other")
        XCTAssertEqual(config.displayedNodeName, "DIRECT")
        config.feeds.removeAll { $0.id == "other" }
        config.removeFeedSelection("other")
        XCTAssertNil(config.activeFeedID)
        XCTAssertEqual(config.activeProfile?.id, "manual-b")
    }

    func testGroupChangeCannotAlterRulesOrAnotherSubscription() throws {
        var config = config()
        config.activateFeed("daily")
        let original = config
        XCTAssertFalse(config.selectGroupMember("other-sg", in: home.name))
        XCTAssertFalse(config.selectGroupMember("日常-狮城", in: "Missing"))
        XCTAssertTrue(config.selectGroupMember("日常-狮城", in: gemini.name))
        let change = try XCTUnwrap(config.groupSelectionChange(from: original))
        XCTAssertEqual(change.group, gemini.name)
        XCTAssertEqual(change.member, "日常-狮城")
        XCTAssertEqual(config.selectedMember(in: home), "日常-香港")
        config.feeds[1].name = "美西备用"
        config.profiles[4].name = "美国-备用"
        XCTAssertEqual(config.groupSelectionChange(from: original)?.group, gemini.name)
        XCTAssertTrue(config.selectGroupMember("日常-狮城", in: automatic.name))
        XCTAssertNil(config.groupSelectionChange(from: original))
        let pinned = config
        XCTAssertTrue(config.selectGroupMember(nil, in: automatic.name))
        XCTAssertEqual(config.groupSelectionChange(from: pinned)?.group, automatic.name)
        XCTAssertNil(config.selectedMember(in: automatic))
        XCTAssertEqual(config.selectedMember(in: automatic, liveMembers: [automatic.name: "日常-香港"]), "日常-香港")
    }

    func testDisplayedNodeResolvesAutomaticGroupWithoutUsingTheGroupName() {
        var config = config()
        config.activateFeed("daily")
        config.feeds[0].groups[0].members = [automatic.name, "日常-狮城"]
        XCTAssertNil(config.displayedNodeName)
        XCTAssertEqual(config.displayedNodeName(liveMembers: [automatic.name: "日常-香港"]), "日常-香港")
        XCTAssertTrue(config.selectGroupMember("日常-狮城", in: home.name))
        XCTAssertEqual(config.displayedNodeName(liveMembers: [automatic.name: "日常-香港"]), "日常-狮城")
        config.mode = .direct
        XCTAssertEqual(config.displayedNodeName, "DIRECT")
    }

    func testImportActivatesOnlyWhenManualAndSyncKeepsCurrentSource() throws {
        let first = try SubscriptionService().importOffline(Data("https://first.example.net#First".utf8))
        let second = try SubscriptionService().importOffline(Data("https://second.example.net#Second".utf8))
        var config = AppConfig(profiles: [node("manual-a", "Manual")])
        first.apply(to: &config)
        second.apply(to: &config)
        XCTAssertEqual(config.activeFeedID, first.feed.id)
        XCTAssertEqual(config.activeProfiles.map(\.name), ["First"])
        config.activateFeed(nil)
        first.apply(to: &config, activateIfNeeded: false)
        XCTAssertNil(config.activeFeedID)
        XCTAssertEqual(config.activeProfile?.name, "Manual")
    }

    func testOnlineSyncRecordsUniqueNamesAndSavedSelectionChange() throws {
        var config = config()
        config.engine = .https
        config.activateFeed("daily")
        config.active = "hk"
        var feed = try XCTUnwrap(config.activeFeed)
        feed.url = "https://subscription.example/daily"
        let decision = RuleEngine(config: config).evaluate(host: "gemini.example")
        XCTAssertEqual(decision.feedID, feed.id)
        XCTAssertEqual(decision.ruleType, .domain)

        let updated = node("tokyo", "东京", feed: feed.id)
        SubscriptionImport(feed: feed, profiles: [updated, updated], bodies: [:], formatErrors: [:]).apply(to: &config)
        XCTAssertEqual(config.activeFeed?.syncNodeChanges?.added, ["东京"])
        XCTAssertEqual(Set(config.activeFeed?.syncNodeChanges?.removed ?? []), ["日常-香港", "日常-狮城"])
        XCTAssertTrue(config.activeFeed?.syncSummary?.contains("日常-香港 → 东京") == true)
        XCTAssertEqual(config.displayedNodeName, "东京")
    }

    func testLegacyStorageKeepsThePreviouslySelectedSubscription() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        var old = config()
        old.version = 1
        old.active = "hk"
        old.selectedGroup = gemini.name
        old.groupSelections = [gemini.name: "REJECT"]
        try store.saveConfig(old)
        var migrated = try store.loadOrCreateConfig()
        XCTAssertEqual(migrated.activeFeedID, "daily")
        XCTAssertNil(migrated.selectedGroup)
        XCTAssertEqual(migrated.groupSelections[gemini.name], "REJECT")
        migrated.activateFeed(nil)
        try store.saveConfig(migrated)
        XCTAssertNil(try store.loadConfig().activeFeedID)
    }

    func testCompilersPreserveRuleTargetsAndOnlyExposeActiveNodes() throws {
        var config = config()
        config.activateFeed("daily")
        XCTAssertTrue(config.selectGroupMember("日常-狮城", in: gemini.name))
        let mihomo = try MihomoConfigCompiler.compileWithControlTargets(config: config)
        let clash = try ClashYAMLParser.parse(mihomo.configuration)
        XCTAssertEqual(Set(mihomo.proxyTags.keys), ["hk", "sg"])
        XCTAssertEqual(clash.rules.first { $0.value == "gemini.example" }?.target, gemini.name)
        XCTAssertEqual(clash.defaultTarget, home.name)
        XCTAssertEqual(mihomo.groupTargets[gemini.name]?.members["日常-狮城"], "日常-狮城")
        XCTAssertEqual(mihomo.groupTargets[automatic.name]?.canResetAutomatically, true)

        config.engine = .singbox
        let singbox = try SingboxConfigCompiler.compileWithControlTargets(config: config)
        let parsed = try SingboxParser.parse(singbox.configuration)
        XCTAssertEqual(Set(singbox.proxyTags.keys), ["hk", "sg"])
        XCTAssertEqual(parsed.groups.first { $0.name == gemini.name }?.current, "日常-狮城")
        XCTAssertEqual(parsed.defaultTarget, home.name)
        XCTAssertEqual(singbox.groupTargets[gemini.name]?.members["REJECT"], "flyxmesh-reject")
        let automaticTarget = try XCTUnwrap(singbox.groupTargets[automatic.name])
        let automaticGroup = try XCTUnwrap(automaticTarget.automaticGroup)
        XCTAssertEqual(automaticTarget.automaticMember, automaticGroup)
        XCTAssertEqual(automaticTarget.members["日常-香港"], "日常-香港")
        XCTAssertEqual(parsed.groups.first { $0.name == automatic.name }?.current, automaticGroup)
        XCTAssertEqual(parsed.groups.first { $0.name == automaticGroup }?.type, .urltest)

        XCTAssertTrue(config.selectGroupMember("日常-香港", in: automatic.name))
        let pinned = try SingboxConfigCompiler.compileWithControlTargets(config: config)
        let pinnedGroups = try SingboxParser.parse(pinned.configuration).groups
        XCTAssertEqual(pinnedGroups.first { $0.name == automatic.name }?.current, "日常-香港")
        XCTAssertEqual(pinned.groupTargets[automatic.name], automaticTarget)

        config.activateFeed(nil)
        XCTAssertNil(config.activeFeed)
        let manual = try SingboxConfigCompiler.compileWithControlTargets(config: config)
        XCTAssertEqual(Set(manual.proxyTags.keys), ["manual-a", "manual-b"])
    }

    func testNativeSingboxURLTestKeepsItsRoutingTagAndAutomaticSettings() throws {
        let json = Data("""
        {
          "outbounds":[{"type":"urltest","tag":"测速 / 自动","outbounds":["Tokyo","Oslo"],
                        "url":"https://example.net/delay","interval":"10m","tolerance":42},
                       {"type":"http","tag":"Tokyo","server":"example.com","server_port":80},
                       {"type":"socks","tag":"Oslo","server":"example.net","server_port":1080}],
          "route":{"final":"测速 / 自动"}
        }
        """.utf8)
        let subscription = try SubscriptionService().importOffline(json, format: .singbox)
        var config = AppConfig(engine: .singbox)
        subscription.apply(to: &config)
        let compiled = try SingboxConfigCompiler.compileWithControlTargets(config: config, singboxJSON: json)
        let target = try XCTUnwrap(compiled.groupTargets["测速 / 自动"])
        let auto = try XCTUnwrap(target.automaticGroup)
        let parsed = try SingboxParser.parse(compiled.configuration)
        XCTAssertEqual(parsed.defaultTarget, "测速 / 自动")
        XCTAssertEqual(parsed.groups.first { $0.name == "测速 / 自动" }?.members, [auto, "Tokyo", "Oslo"])
        XCTAssertEqual(parsed.groups.first { $0.name == auto }?.testURL, "https://example.net/delay")
        XCTAssertEqual(parsed.groups.first { $0.name == auto }?.tolerance, 42)
    }
}
