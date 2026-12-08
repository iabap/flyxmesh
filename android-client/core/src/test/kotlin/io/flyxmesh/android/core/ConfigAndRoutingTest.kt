package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import java.net.InetAddress

class ConfigAndRoutingTest {
    private val local = ProxyProfile("manual", "HK 手动", "manual.example", 443)
    private val hongKong = ProxyProfile("hk", "🇭🇰 香港", "hk.example", 443, source = "clash", feed = "feed")
    private val japan = ProxyProfile("jp", "🇯🇵 东京", "jp.example", 443, source = "clash", feed = "feed")
    private val group = PolicyGroup("代理", GroupKind.SELECTOR, members = listOf(hongKong.name, japan.name, "DIRECT"))
    private val auto = PolicyGroup("自动", GroupKind.URLTEST, members = listOf(hongKong.name, japan.name), interval = 90)
    private val feed = SubscriptionFeed("feed", "订阅", kind = "clash", groups = listOf(group, auto),
        rules = listOf(FeedRule(RuleType.DOMAIN, "feed.example", RuleAction.PROXY, group.name)),
        defaultAction = RuleAction.PROXY, defaultTarget = auto.name)
    private val config = AppConfig(profiles = listOf(local, hongKong, japan), feeds = listOf(feed),
        engine = ProxyEngine.MIHOMO, active = local.id)

    @Test fun sourceSelectionRemembersNodeAndGroup() {
        val changed = config.activateFeed("feed").copy(active = japan.id, groupSelections = mapOf(group.name to "DIRECT"))
        val manual = changed.activateFeed(null)
        assertEquals(local.id, manual.active)
        assertTrue(manual.groupSelections.isEmpty())
        val restored = manual.activateFeed("feed")
        assertEquals(japan.id, restored.active)
        assertEquals("DIRECT", restored.displayedNode())
        assertEquals(null, restored.removeFeed("feed").activeFeedID)
    }

    @Test fun resolvesNestedGroupsUsingLiveAndSavedSelectionsAndStopsAtCycles() {
        val youtube = PolicyGroup("YouTube", GroupKind.SELECTOR, members = listOf(group.name))
        val proxy = group.copy(members = listOf(auto.name, youtube.name, "DIRECT"))
        val nested = config.copy(feeds = listOf(feed.copy(groups = listOf(proxy, auto, youtube)))).activateFeed(feed.id)
        val live = mapOf(auto.name to japan.name)
        assertEquals(group.name, nested.selectedMember(youtube, live))
        assertEquals(japan.name, nested.resolvedMember(youtube, live))
        assertEquals(japan.name, nested.displayedNode(live))
        assertNull(nested.resolvedMember(youtube))

        val pinned = nested.copy(groupSelections = mapOf(auto.name to hongKong.name))
        assertEquals(hongKong.name, pinned.resolvedMember(youtube, live))
        val cycle = nested.copy(groupSelections = mapOf(proxy.name to youtube.name))
        assertNull(cycle.resolvedMember(youtube, live))
        val direct = nested.copy(groupSelections = mapOf(proxy.name to "DIRECT"))
        assertEquals("DIRECT", direct.resolvedMember(youtube, live))
    }

    @Test fun activeFeedFormatChecksVariantsFromTheSelectedSource() {
        val active = config.activateFeed(feed.id)
        assertTrue(active.activeFeedHasEngineFormat())
        for ((engine, source) in listOf(ProxyEngine.SINGBOX to "singbox", ProxyEngine.XRAY to "xray")) {
            val switched = active.copy(engine = engine, profiles = active.profiles + local.copy(source = source))
            assertFalse(switched.activeFeedHasEngineFormat())
            val withVariant = switched.copy(profiles = switched.profiles + japan.copy(id = source, source = source))
            assertTrue(withVariant.activeFeedHasEngineFormat())
        }
        val flyx = active.copy(feeds = listOf(feed.copy(kind = "flyx", groups = emptyList())),
            profiles = listOf(hongKong.copy(source = "flyx")))
        assertFalse(flyx.activeFeedHasEngineFormat())
        assertTrue(flyx.copy(engine = ProxyEngine.HTTPS).activeFeedHasEngineFormat())
    }

    @Test fun variantRankingChoosesOneFormatPerSource() {
        val variants = config.copy(profiles = config.profiles + hongKong.copy(id = "sing", source = "singbox") +
            hongKong.copy(id = "flyx", source = "flyx")).activateFeed("feed")
        assertEquals(listOf("hk", "jp"), variants.profilesFor(ProxyEngine.MIHOMO).map { it.id })
        assertEquals(listOf("sing"), variants.profilesFor(ProxyEngine.SINGBOX).map { it.id })
        assertEquals(listOf("flyx"), variants.profilesFor(ProxyEngine.HTTPS).map { it.id })
    }

    @Test fun onlineSyncRecordsUniqueNamesAndSavedSelectionChange() {
        val current = config.copy(engine = ProxyEngine.HTTPS, profiles = listOf(
            local, hongKong.copy(source = "flyx"), japan.copy(source = "flyx")
        )).activateFeed(feed.id).copy(active = hongKong.id)
        val online = feed.copy(url = "https://subscription.example/feed")
        val node = hongKong.copy(id = "oslo", name = "Oslo", host = "oslo.example", source = "flyx")
        val next = SubscriptionImport(online, listOf(node, node.copy(id = "oslo-variant"))).apply(current)
        val changes = requireNotNull(next.activeFeed?.syncNodeChanges)
        assertEquals(listOf("Oslo"), changes.added)
        assertEquals(setOf(hongKong.name, japan.name), changes.removed.toSet())
        assertTrue(next.activeFeed?.syncSummary.orEmpty().contains("${hongKong.name} → Oslo"))
        assertEquals("Oslo", next.displayedNode())
        val rule = RuleEngine(current).decision("feed.example").second
        assertEquals(feed.id, rule.feedID)
        assertTrue(rule.matches(RuleType.DOMAIN, "feed.example"))
    }

    @Test fun readsSwiftAndAndroidConfigKeys() {
        val document = """{"version":2,"engine":"https","active":"manual","mode":"rule","profiles":[{"id":"manual","host":"Station.Example","port":443}],"sourceStates":{"":{"nodeID":"manual","groupMembers":{}}},"rules":[{"type":"domain","value":"mail.example","action":"reject","enabled":true}]}"""
        val decoded = BackupService.import(document)
        assertEquals("station.example", decoded.activeProfile?.host)
        assertEquals("manual", decoded.sourceSelections[""]?.nodeID)
        assertEquals(PerAppMode.OFF, decoded.perAppMode)
        assertEquals(RuleType.DOMAIN, decoded.customRules.single().type)
        val swift = objectJson(flyxJson.encodeToString(decoded))
        assertTrue(swift.containsKey("sourceSelections"))
        assertTrue(swift.containsKey("customRules"))
    }

    @Test fun migratesOlderActiveFeedAndKeepsDates() {
        val old = config.copy(version = 1, active = japan.id, activeFeedID = null,
            feeds = listOf(feed.copy(syncedAt = 321.25)))
        val imported = BackupService.import(flyxJson.encodeToString(old))
        assertEquals("feed", imported.activeFeedID)
        assertEquals(2, imported.version)
        assertEquals(321.25, imported.activeFeed?.syncedAt ?: 0.0, .001)
    }

    @Test fun fullBackupContainsDesktopEnvelopeAndRoundTripsAndroidFields() {
        val original = config.activateFeed("feed").copy(active = japan.id, perAppMode = PerAppMode.EXCLUDE,
            perAppPackages = listOf("com.example.test"), groupSelections = mapOf(group.name to japan.name),
            profiles = config.profiles.map { if (it === local) it.copy(username = "user", password = "password") else it })
        val exported = BackupService.export(original, includeSecrets = true)
        val root = objectJson(exported)
        assertEquals("flyxmesh-backup", root.string("format"))
        assertTrue(root.bool("includes_secrets"))
        assertNotNull(root.obj("data")?.get("http_port"))
        assertEquals(original, BackupService.import(exported))
    }

    @Test fun redactedBackupDoesNotContainEndpointsOrAppList() {
        val input = config.copy(profiles = listOf(local.copy(username = "hidden", password = "private")),
            feeds = listOf(feed.copy(url = "https://example.com/?secret=token")),
            perAppMode = PerAppMode.INCLUDE, perAppPackages = listOf("com.example.secret"))
        val output = BackupService.export(input)
        assertFalse(output.contains("private") || output.contains("com.example.secret") || output.contains("secret=token") || output.contains("manual.example"))
        val updated = BackupService.import(output, input)
        assertEquals(input.profiles, updated.profiles)
        assertEquals(PerAppMode.OFF, updated.perAppMode)
    }

    @Test fun desktopBackupRestoreDefaultsAndroidFields() {
        val document = """{"format":"flyxmesh-backup","version":1,"exported_at":"2026-12-06T12:00:00Z","includes_secrets":true,"data":{"engine":"mihomo","mode":"rule","http_port":17900,"socks_port":17901,"profiles":[{"id":"m","name":"日本","host":"jp.example","port":443}],"feeds":[{"url":"https://sub.example/","kind":"mihomo","auto_sync":false,"name":"订阅"}]}}"""
        val imported = BackupService.import(document)
        assertEquals(17900, imported.settings.httpPort)
        assertEquals("m", imported.active)
        assertEquals(PerAppMode.OFF, imported.perAppMode)
        assertEquals(false, imported.feeds.single().autoSync)
    }

    @Test fun acceptsDesktopRawConfigWithSwiftDateConversionAndLegacyRuleLabels() {
        val raw = """{"version":1,"engine":"mihomo","mode":"rule","http_port":17900,"socks_port":17901,
            "settings":{"proxy_bypass":"*.local"},"active":"n","mihomo_feed":"f",
            "profiles":[{"id":"n","host":"proxy.example","port":443,"source":"clash","feed":"f"}],
            "feeds":[{"id":"f","name":"Desktop","url":"https://subscription.example","auto_sync":true,"synced_at":"2001-01-01T00:03:00Z"}],
            "custom_rules":[{"id":"r","type":"DOMAIN-SUFFIX","value":"example.com","action":"block","enabled":true}]}"""
        val decoded = BackupService.import(raw)
        assertEquals("f", decoded.activeFeedID)
        assertEquals("n", decoded.active)
        assertEquals(180.0, decoded.activeFeed?.syncedAt ?: 0.0, .001)
        assertEquals(17900, decoded.settings.httpPort)
        assertEquals("*.local", decoded.settings.proxyBypass)
        assertEquals(RuleAction.REJECT, decoded.customRules.single().action)
    }

    @Test fun backupFailsBeforeChangingCurrentConfiguration() {
        val invalid = """{"format":"flyxmesh-backup","version":1,"includes_secrets":false,"data":{"engine":"https","mode":"rule","http_port":8080,"socks_port":8080}}"""
        assertThrows(IllegalArgumentException::class.java) { BackupService.import(invalid, config) }
        assertEquals(7890, config.settings.httpPort)
        assertEquals(local.id, config.active)
        val falseRedaction = """{"format":"flyxmesh-backup","version":1,"data":{"engine":"https","mode":"rule","http_port":7890,"socks_port":7891,"profiles":[{"host":"x.com","port":443}]}}"""
        assertThrows(IllegalArgumentException::class.java) { BackupService.import(falseRedaction) }
    }

    @Test fun rulesRespectProtectionModeAndOrder() {
        val source = config.activateFeed("feed")
        val routes = RuleEngine(source.copy(settings = ProxySettings(proxyBypass = "*.bypass.example"),
            customRules = listOf(
                CustomRule("a", RuleType.DOMAIN, "feed.example", RuleAction.REJECT, true),
                CustomRule("b", RuleType.DOMAIN_SUFFIX, "*.test.example", RuleAction.DIRECT, true),
                CustomRule("c", RuleType.DOMAIN_KEYWORD, "blocked", RuleAction.REJECT, true),
                CustomRule("d", RuleType.IP_CIDR, "203.0.113.67/24", RuleAction.REJECT, true)
            )))
        assertEquals(RuleAction.REJECT, routes.evaluate("feed.example"))
        assertEquals(RuleAction.DIRECT, routes.evaluate("www.test.example"))
        assertEquals(RuleAction.REJECT, routes.evaluate("blocked.example"))
        assertEquals(RuleAction.REJECT, routes.evaluate("203.0.113.9"))
        assertEquals(RuleAction.REJECT, routes.evaluate("test.example.net", listOf(InetAddress.getByName("203.0.113.9"))))
        assertEquals(RuleAction.DIRECT, routes.evaluate("sub.bypass.example"))
        assertEquals(RuleAction.DIRECT, routes.evaluate("localhost"))
        assertEquals(RuleAction.DIRECT, routes.evaluate("public.test", listOf(InetAddress.getByName("192.168.1.4"))))
        assertEquals(RuleAction.PROXY, routes.evaluate("unknown.example"))
        assertEquals(RuleAction.DIRECT, RuleEngine(AppConfig()).evaluate("unknown.example"))
        assertEquals(RuleAction.PROXY, RuleEngine(AppConfig(mode = RoutingMode.GLOBAL)).evaluate("unknown.example"))
    }

    @Test fun flagsHandleCountryAliasesAndExistingSymbols() {
        assertEquals("🇹🇼", CountryFlag.flag("台北 家宽"))
        assertEquals("🇳🇱", CountryFlag.flag("鹿特丹港"))
        assertEquals("🇲🇽", CountryFlag.flag("Mexico City"))
        assertEquals("🇬🇧", CountryFlag.flagForCountryCode("uk"))
        assertEquals("🇨🇦 Montréal", CountryFlag.labeledName("🇨🇦 Montréal"))
        assertEquals("东京", CountryFlag.unflaggedName("🇯🇵 东京"))
        assertEquals("🎯", CountryFlag.flag("DIRECT"))
        assertEquals("🚫", CountryFlag.flag("REJECT-DROP"))
        assertEquals("🌐", CountryFlag.flag("自定义节点"))
    }

    @Test fun mihomoUsesTunAndLoopbackControllerAndPinsGroup() {
        val compiled = MihomoConfigCompiler.compile(config.activateFeed("feed").copy(
            groupSelections = mapOf(group.name to japan.name)), controllerPort = 19090, secret = "token", tunFd = 42)
        val root = objectJson(compiled.configuration)
        assertEquals("127.0.0.1:19090", root.string("external-controller"))
        assertEquals("gvisor", root.obj("tun")?.string("stack"))
        assertEquals(42, root.obj("tun")?.int("file-descriptor"))
        assertFalse(root.obj("tun")?.bool("auto-route") ?: true)
        val control = compiled.groupTargets.getValue(group.name)
        assertEquals(compiled.proxyTags.getValue(japan.id), control.members[japan.name])
        assertNotNull(compiled.groupTargets[auto.name]?.automaticMember)
        assertEquals("MATCH,自动", root.words("rules").last())
    }

    @Test fun singboxBuildsMixedAndTunAndSwitchableAutomaticGroup() {
        val base = config.activateFeed("feed").copy(engine = ProxyEngine.SINGBOX, groupSelections = mapOf(auto.name to hongKong.name))
        val compiled = SingboxConfigCompiler.compile(base, 19091, "secret")
        val root = objectJson(compiled.configuration)
        assertEquals(listOf("tun", "mixed"), root.array("inbounds").map { it.jsonObject.string("type") })
        assertEquals("127.0.0.1", root.array("inbounds").last().jsonObject.string("listen"))
        assertEquals("127.0.0.1:19091", root.obj("experimental")?.obj("clash_api")?.string("external_controller"))
        val control = compiled.groupTargets.getValue(auto.name)
        val selector = root.array("outbounds").map { it.jsonObject }.single { it.string("tag") == control.controllerTag }
        assertEquals("selector", selector.string("type"))
        assertEquals(hongKong.name, selector.string("default"))
        assertTrue(selector.words("outbounds").contains(control.automaticMember))
    }

    @Test fun xrayBuildsStatCountersAndLoopbackInbounds() {
        val compiled = XrayConfigCompiler.compile(config.activateFeed("feed").copy(engine = ProxyEngine.XRAY))
        val root = objectJson(compiled.configuration)
        assertEquals(listOf("http", "socks"), root.array("inbounds").map { it.jsonObject.string("tag") })
        assertTrue(root.obj("policy")?.obj("system")?.bool("statsInboundUplink") == true)
        assertEquals("127.0.0.1", root.array("inbounds").first().jsonObject.string("listen"))
        assertNotNull(root.obj("stats"))
        assertTrue(root.obj("routing")?.array("rules").orEmpty().any { it.jsonObject.string("outboundTag") == "direct" })
    }
}
