import XCTest
@testable import FlyxMeshKit

final class ActiveSourceTests: XCTestCase {
    func testRemovalProtectsManualNodesAndIgnoresOutdatedSync() throws {
        let feed = SubscriptionFeed(id: "daily", name: "Daily", url: "https://example.test/sub", kind: "flyx", syncedAt: Date())
        let local = ProxyProfile(id: "local", host: "home.example", port: 443)
        var config = AppConfig(profiles: [local, ProxyProfile(id: "remote", host: "remote.example", port: 443, feed: feed.id)],
                               feeds: [feed])
        config.activateFeed(feed.id)
        var previous = feed
        previous.autoSync.toggle()
        XCTAssertTrue(config.canSync(previous))
        previous.url = "https://example.test/other"
        XCTAssertFalse(config.canSync(previous))
        XCTAssertThrowsError(try config.removeFeed(previous))
        previous = feed
        previous.syncedAt = nil
        XCTAssertFalse(config.canSync(previous))
        XCTAssertThrowsError(try config.removeFeed(SubscriptionFeed(id: "", name: "Invalid")))
        try config.removeFeed(feed)
        XCTAssertEqual(config.profiles, [local])
        XCTAssertNil(config.activeFeedID)
        XCTAssertFalse(config.canSync(feed))
    }

    func testQuickSwitchUsesDirectMembersAndAStableFavoriteThenDelayOrder() {
        let nodes = ["东京", "香港", "温哥华", "柏林", "奥斯陆", "台北", "香港", "仅自动"].enumerated().map {
            ProxyProfile(id: "n\($0.offset)", name: $0.element, host: "edge.test", port: 443, password: "secret-token",
                         source: "clash", feed: "east")
        }
        let primary = PolicyGroup(name: "代理", type: .selector, members: ["自动", "DIRECT", "东京", "奥斯陆", "温哥华", "柏林", "台北", "香港", "香港"])
        let auto = PolicyGroup(name: "自动", type: .urltest, members: ["东京", "仅自动"])
        let feed = SubscriptionFeed(id: "east", name: "A", kind: "clash", groups: [primary, auto])
        var config = AppConfig(engine: .mihomo, activeFeedID: "east", profiles: nodes, feeds: [feed])
        let keys: Set = [nodes[1].favoriteKey(for: .mihomo)]
        let latencies: [String: NodeLatencyResult] = [
            "n0": .init(profileID: "n0", latencyMS: 100),
            "n2": .init(profileID: "n2", latencyMS: 20),
            "n3": .init(profileID: "n3", latencyMS: 20),
            "n4": .init(profileID: "n4", error: "timeout")
        ]
        func plan() -> QuickNodeSelection {
            QuickNodeSelection(config: config, currentID: "n0", favorites: keys, latencies: latencies)
        }
        let snapshot = plan()
        XCTAssertEqual(snapshot.nodes.map(\.id), ["n0", "n1", "n2", "n3", "n5", "n4"])
        XCTAssertEqual(snapshot.matching("香港  HTTPS  edge").map(\.id), ["n1"])
        XCTAssertTrue(snapshot.matching("secret-token").isEmpty)
        XCTAssertTrue(snapshot.allows(nodes[1], in: config))
        XCTAssertFalse(snapshot.allows(nodes[6], in: config))
        config.feeds[0].groups = [auto]
        XCTAssertFalse(plan().canChoose)
        XCTAssertFalse(snapshot.allows(nodes[1], in: config))
        config.mode = .direct
        XCTAssertFalse(plan().canChoose)
    }

    func testStatusCountsRespectSearchAndFavoritesAcrossGroups() {
        let tokyo = ProxyProfile(id: "a", name: "东京", host: "jp.example", port: 443)
        let hongKong = ProxyProfile(id: "b", name: "香港", host: "hk.example", port: 443)
        let london = ProxyProfile(id: "c", name: "伦敦", host: "uk.example", port: 443)
        let groups = ["视频", "常用"].map { PolicyGroup(name: $0, type: .selector, members: ["东京", "香港", "DIRECT"]) }
        let results = ["a": NodeLatencyResult(profileID: "a", latencyMS: 73),
                       "b": NodeLatencyResult(profileID: "b", error: "timeout")]
        func find(_ query: String, favorites: Bool = false, status: NodeSearch.Status = .all,
                  added: Set<String>? = nil) -> NodeSearch.Matches {
            NodeSearch(query).filter([hongKong, tokyo, london], groups: groups, latencies: results, favoriteIDs: ["a"],
                                     favoritesOnly: favorites, status: status, sortByLatency: true, addedNames: added)
        }
        let latest = find("", added: ["东京", "伦敦", "DIRECT"])
        XCTAssertEqual(latest.nodes, [tokyo, london])
        XCTAssertEqual(latest.ungrouped, [london])
        XCTAssertEqual(find("伦敦").ungrouped, [london])
        XCTAssertTrue(find("", favorites: true).ungrouped.isEmpty)
        XCTAssertTrue(find("视频").ungrouped.isEmpty)
        XCTAssertEqual(latest.counts, [.all: 2, .available: 1, .idle: 1])
        XCTAssertEqual(latest.groups.map(\.1), [["东京"], ["东京"]])
        XCTAssertTrue(find("", favorites: true, added: ["香港"]).nodes.isEmpty)
        XCTAssertTrue(find("", added: []).groups.isEmpty)
        XCTAssertEqual(find("视频", added: ["东京"]).nodes, [tokyo])
        XCTAssertEqual(find("").nodes, [tokyo, hongKong, london])
        XCTAssertEqual(find("").counts, [.all: 3, .available: 1, .idle: 1, .timeout: 1])
        let timedOut = find("视频", status: .timeout)
        XCTAssertEqual(timedOut.nodes, [hongKong])
        XCTAssertEqual(timedOut.groups.map(\.1), [["香港"]])
        XCTAssertEqual(timedOut.counts, [.all: 2, .available: 1, .timeout: 1])
        XCTAssertEqual(find("视频", favorites: true).counts, [.all: 1, .available: 1])
        XCTAssertEqual(find("香港", favorites: true).counts, [.all: 0])
        XCTAssertTrue(find("", favorites: true, status: .timeout).groups.isEmpty)
    }

    func testNodeTimeoutsIncludeNativeAndSystemErrors() {
        for error in ["context deadline exceeded", "read: i/o timeout", "Timed Out", "超时", "NSURLErrorDomain -1001"] {
            XCTAssertTrue(NodeLatencyResult(profileID: "a", error: error).isTimeout)
        }
        XCTAssertFalse(NodeLatencyResult(profileID: "a", latencyMS: 23).isTimeout)
        XCTAssertFalse(NodeLatencyResult(profileID: "a", error: "无法设置上游连接超时").isTimeout)
        XCTAssertFalse(NodeLatencyResult(profileID: "a", error: "TLS 协商失败").isTimeout)
    }

    func testNodeSearchCombinesFieldsAndKeepsFavoritesScoped() {
        let node = ProxyProfile(id: "a", name: "东京", host: "edge.example.test", port: 443,
                                password: "private-token", feed: "east", protocolName: "vless", lineType: "中转")
        let query = NodeSearch("  视频\t东京  VLESS 中转  EDGE.example.test:443  ")
        XCTAssertTrue(query.matches(node, member: node.name, group: "视频线路"))
        XCTAssertFalse(query.matches(node, member: node.name))
        XCTAssertTrue(NodeSearch("  ").matches(nil, member: "DIRECT"))
        XCTAssertFalse(NodeSearch("private-token").matches(node, member: node.name))
        var renamed = node
        renamed.name = "改名后"
        XCTAssertEqual(node.favoriteKey(for: .xray), renamed.favoriteKey(for: .xray))
        XCTAssertNotEqual(node.favoriteKey(for: .xray), node.favoriteKey(for: .mihomo))
        renamed.feed = "west"
        XCTAssertNotEqual(node.favoriteKey(for: .xray), renamed.favoriteKey(for: .xray))
    }

    func testRuleTargetsSearchOnlyActiveDisplayFieldsAndProtectUnavailableSelections() {
        let groups = [
            PolicyGroup(name: "影音", type: .selector, members: ["东京 01", "香港", "DIRECT"]),
            PolicyGroup(name: "日常", type: .urltest, members: ["东京 01"])
        ]
        let feed = SubscriptionFeed(id: "a", name: "A", kind: "clash", groups: groups, excludeKeywords: ["香港"])
        let node = ProxyProfile(id: "1", name: "东京 01", host: "private-host.test", port: 443, password: "private-token",
                                source: "clash", feed: "a")
        var duplicate = node
        duplicate.id = "2"
        var hidden = node
        hidden.name = "香港"
        hidden.id = "3"
        var other = node
        other.feed = "b"
        other.name = "纽约"
        other.id = "4"
        var config = AppConfig(engine: .mihomo, activeFeedID: "a", profiles: [node, duplicate, hidden, other], feeds: [feed])
        let keys = Set([duplicate.favoriteKey(for: .mihomo)])
        let targets = RuleTargetDirectory(config: config, favoriteKeys: keys)
        XCTAssertEqual(targets.select().entries.map(\.name), ["影音", "日常", "东京 01"])
        XCTAssertEqual(targets.select(preferred: node.name).entries.map(\.name), ["东京 01", "影音", "日常"])
        XCTAssertEqual(targets.select(preferred: "不存在").counts[.favorites], 1)
        XCTAssertEqual(targets.select(filter: .groups, preferred: node.name).entries.map(\.name), ["影音", "日常"])
        XCTAssertEqual(targets.select("影音").counts[.all], 2)
        XCTAssertEqual(targets.select("  日常  东京\tHttps", filter: .favorites).entries.map(\.name), ["东京 01"])
        XCTAssertEqual(targets.select("自动", filter: .groups).entries.map(\.name), ["日常"])
        XCTAssertFalse(targets.contains("香港"))
        XCTAssertFalse(targets.contains("纽约"))
        XCTAssertTrue(targets.select("private").entries.isEmpty)
        config.engine = .https
        let https = RuleTargetDirectory(config: config, favoriteKeys: keys)
        XCTAssertEqual(https.select().entries.map(\.name), ["东京 01"])
        XCTAssertEqual(https.filters, [.all])
    }

    func testSubscriptionUsageRequiresCountersAndClampsOverages() {
        XCTAssertNil(SubscriptionMeta(totalBytes: 1_000).remainingBytes)
        XCTAssertNil(SubscriptionMeta(uploadBytes: 10, totalBytes: 0).remainingBytes)
        XCTAssertEqual(SubscriptionMeta(downloadBytes: 0, totalBytes: 500).remainingBytes, 500)
        XCTAssertEqual(SubscriptionMeta(uploadBytes: -5, downloadBytes: 18, totalBytes: 20).remainingBytes, 2)
        let overage = SubscriptionMeta(uploadBytes: .max, downloadBytes: 1, totalBytes: 20)
        XCTAssertEqual(overage.usedBytes, .max)
        XCTAssertEqual(overage.remainingBytes, 0)
        XCTAssertNil(SubscriptionMeta(expireTime: 0).expiryDate)
        XCTAssertNil(SubscriptionMeta(expireTime: .max).expiryDate)
        XCTAssertEqual(SubscriptionMeta(expireTime: 100).expiryDate, Date(timeIntervalSince1970: 100))
    }

    func testScopedProfilesMatchFullFilterAcrossSources() {
        var settings = config()
        settings.feeds[0].excludeKeywords = ["香港"]
        settings.feeds[1].excludeKeywords = ["狮城"]
        for engine in [ProxyEngine.https, .mihomo, .singbox, .xray] {
            let all = settings.profiles(for: engine)
            for source in ["", "daily", "other"] {
                settings.activeFeedID = source.isEmpty ? nil : source
                XCTAssertEqual(settings.activeProfiles(for: engine), all.filter { $0.feed == source })
            }
        }
    }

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
