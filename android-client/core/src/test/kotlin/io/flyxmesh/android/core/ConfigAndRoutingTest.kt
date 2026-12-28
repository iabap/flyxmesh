package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import java.net.InetAddress

class ConfigAndRoutingTest {
    @Test fun previewComparesPrivateSettingsAndSupportsKeepingLocalAppScope() {
        val current = AppConfig(settings = ProxySettings(proxyBypass = "old-private.test"),
            delayTestURL = "https://speed.example.com/204?sig=old-private",
            perAppMode = PerAppMode.INCLUDE, perAppPackages = listOf("org.example.existing"))
        val incoming = AppConfig(settings = ProxySettings(proxyBypass = "new-private.test"),
            delayTestURL = "https://speed.example.com/204?sig=new-private",
            autoFailover = true, ruleFallback = RuleFallback.DIRECT, interruptOnSwitch = true)
        val plan = BackupService.preview(BackupService.export(incoming, includeSecrets = true), current)
        assertTrue(plan.delayChanged && plan.bypassChanged && plan.appsChanged)
        assertEquals(DelayPreset.CUSTOM, plan.before.delayPreset)
        assertEquals(DelayPreset.CUSTOM, plan.after.delayPreset)
        assertEquals(1, plan.before.bypass)
        assertEquals(1, plan.after.bypass)
        assertTrue(plan.after.autoFailover && plan.after.interruptOnSwitch)
        assertFalse(plan.after.insecure)
        assertEquals(RuleFallback.DIRECT, plan.after.fallback)
        assertEquals(PerAppMode.OFF, plan.applyTo(current).perAppMode)
        val kept = plan.applyTo(current, keepAppScope = true)
        assertEquals(current.perAppMode, kept.perAppMode)
        assertEquals(current.perAppPackages, kept.perAppPackages)
        assertEquals(incoming.delayTestURL, kept.delayTestURL)
        assertThrows(IllegalArgumentException::class.java) { plan.applyTo(current.copy(autoFailover = true), keepAppScope = true) }
        val redacted = BackupService.preview(BackupService.export(incoming), current)
        assertEquals(current.perAppPackages, redacted.applyTo(current, keepAppScope = true).perAppPackages)
        val explicit = AppConfig(delayTestURL = AppConfig.DEFAULT_DELAY_URL)
        assertFalse(BackupService.preview(BackupService.export(explicit), AppConfig()).delayChanged)
    }

    @Test fun fullExportRefusesABackupLargerThanTheImportLimit() {
        val huge = ProxyProfile("local", "节点", "proxy.example", 443, password = "测".repeat(BackupService.LIMIT / 5))
        val cfg = AppConfig(profiles = listOf(huge))
        val failure = assertThrows(IllegalArgumentException::class.java) { BackupService.exportBytes(cfg, true) }
        assertEquals("备份超过 8 MiB", failure.message)
        assertTrue(BackupService.exportBytes(cfg, false).size < 2048)
    }

    @Test fun proxySettingsPreserveUnrelatedOptionsAndRoundTripThroughBackups() {
        val original = ProxySettings(allowLAN = true, hotkeys = mapOf("toggle_tun" to "Alt+T"))
        val input = LocalProxyDraft(" 8000 ", "8080", "*.Corp.Test;192.0.2.0/24\n*.corp.test, <local>")
        assertEquals(3, input.entryCount)
        assertNull(input.bypassError)
        val settings = input.applyTo(original)
        assertEquals(original.copy(httpPort = 8000, socksPort = 8080, proxyBypass = "*.corp.test;192.0.2.0/24;<local>"), settings)
        val saved = BackupService.export(AppConfig(settings = settings))
        assertEquals(settings, BackupService.import(saved).settings)
    }

    @Test fun proxyEditorRejectsDuplicateMalformedOrOutOfRangeSettings() {
        for (invalid in listOf("7891", "65536", "0", "3e3", "", "+7890")) {
            val draft = LocalProxyDraft(invalid, "7891", "")
            assertNotNull(draft.portError)
            assertThrows(IllegalArgumentException::class.java) { draft.applyTo(ProxySettings()) }
        }
        for (invalid in listOf("https://corp.example", "inner space", "a".repeat(4097))) {
            assertNotNull(LocalProxyDraft("1", "65535", invalid).bypassError)
        }
    }

    @Test fun nativeProxyBypassSupportsNetworksResolvedIPsAndHostSuffixes() {
        val config = AppConfig(mode = RoutingMode.GLOBAL, settings = ProxySettings(proxyBypass =
            "198.51.100.0/24;2001:db8:1::/48;[2001:db8:2::4];.corp.example;*.sub.example;<local>"))
        val routes = RuleEngine(config)
        for (host in listOf("198.51.100.15", "[2001:db8:1::5]", "2001:db8:2::4", "corp.example", "A.CORP.EXAMPLE.", "a.sub.example")) {
            val (action, rule) = routes.decision(host)
            assertEquals(host, RuleAction.DIRECT, action)
            assertEquals("代理绕过", rule.type)
        }
        for (host in listOf("198.51.101.15", "2001:db8:2::5", "uncorp.example", "sub.example")) {
            assertEquals(host, RuleAction.PROXY, routes.evaluate(host))
        }
        val (_, rule) = routes.decision("sample.example", listOf(InetAddress.getByName("198.51.100.210")))
        assertEquals("198.51.100.0/24", rule.value)
    }

    @Test fun initialSetupIsOnlyForEmptyNonDirectConfigs() {
        val empty = AppConfig()
        assertTrue(empty.needsInitialSetup)
        assertFalse(empty.copy(mode = RoutingMode.DIRECT).needsInitialSetup)
        assertFalse(empty.copy(profiles = listOf(ProxyProfile(host = "example.test", port = 443))).needsInitialSetup)
        assertFalse(empty.copy(feeds = listOf(SubscriptionFeed(id = "one", name = "Home"))).needsInitialSetup)
    }

    @Test fun matchingUngroupedNodesStayVisibleWithoutDuplicatingGroupMembers() {
        val grouped = ProxyProfile("one", "东京", "jp.example", 443)
        val other = grouped.copy(id = "two", name = "大阪")
        val duplicate = grouped.copy(id = "three")
        val nodes = listOf(grouped, other, duplicate)
        val groups = listOf("影音", "常用").map { PolicyGroup(it, GroupKind.SELECTOR, members = listOf("东京")) }
        fun find(text: String = "", only: Boolean = false) = NodeSearch(text).filter(
            nodes, groups, nodes.distinctBy { it.name }.associateBy { it.name }, mapOf(duplicate.id to Result.success(7)),
            setOf(other.id), only, NodeFilter.ALL, true)
        assertEquals(listOf(duplicate, grouped, other), find().nodes)
        assertEquals(listOf(duplicate, other), find().ungrouped)
        assertEquals(listOf(other), find(only = true).ungrouped)
        assertTrue(find("影音").ungrouped.isEmpty())
        assertEquals(listOf(other), find("大阪").ungrouped)
    }

    @Test fun nodeSearchScopesFavoritesAndCombinesGroupAndProtocolTerms() {
        val node = ProxyProfile("shared", "东京", "edge.example.test", 443, password = "secret",
            feed = "east", protocolName = "vless", lineType = "中转")
        val other = node.copy(id = "other", name = "香港")
        val nodes = listOf(node, other)
        val groups = listOf("视频线路", "全部").map {
            PolicyGroup(it, GroupKind.SELECTOR, members = listOf("东京", "香港", "DIRECT"))
        }
        val delays = mapOf(other.id to Result.failure<Int>(java.net.SocketTimeoutException()))
        fun search(text: String, only: Boolean = false, filter: NodeFilter = NodeFilter.ALL, added: Set<String>? = null) =
            NodeSearch(text).filter(nodes, groups, nodes.associateBy { it.name }, delays, setOf(node.id), only, filter, false, added)
        val latest = search("", added = setOf("香港", "DIRECT"))
        assertEquals(listOf(other), latest.nodes)
        assertEquals(listOf(listOf("香港"), listOf("香港")), latest.groups.map { it.second })
        assertEquals(mapOf(NodeFilter.ALL to 1, NodeFilter.TIMEOUT to 1), latest.counts)
        assertTrue(search("", true, added = setOf("香港")).nodes.isEmpty())
        assertTrue(search("", added = emptySet()).groups.isEmpty())
        assertEquals(listOf(node), search("视频", added = setOf("东京")).nodes)
        val result = search("  视频\t东京  VLESS 中转　EDGE.example.test:443  ", true)
        assertEquals(listOf(node), result.nodes)
        assertEquals(listOf("东京"), result.groups.single().second)
        assertTrue(search("secret").nodes.isEmpty())
        assertEquals(1, search("东京").nodes.size)
        assertEquals(2, search("东京").groups.size)
        assertEquals(listOf(node), search("", filter = NodeFilter.IDLE).nodes)
        assertEquals(listOf(other), search("", filter = NodeFilter.TIMEOUT).nodes)
        assertTrue(search("", true, NodeFilter.TIMEOUT).groups.isEmpty())
        assertTrue(search("", filter = NodeFilter.FAILED).nodes.isEmpty())
        assertEquals(NodeFilter.FAILED, NodeFilter.status(Result.failure(IllegalStateException())))
        assertEquals(mapOf(NodeFilter.ALL to 1, NodeFilter.IDLE to 1), result.counts)
        assertEquals(mapOf(NodeFilter.ALL to 2, NodeFilter.IDLE to 1, NodeFilter.TIMEOUT to 1),
            search("", filter = NodeFilter.TIMEOUT).counts)
        assertEquals(mapOf(NodeFilter.ALL to 1, NodeFilter.TIMEOUT to 1), search("视频 香港").counts)
        assertEquals(mapOf(NodeFilter.ALL to 0), search("香港", only = true).counts)
        assertNotEquals(node.favoriteKey(ProxyEngine.XRAY), node.favoriteKey(ProxyEngine.MIHOMO))
        assertNotEquals(node.favoriteKey(ProxyEngine.XRAY), node.copy(feed = "west").favoriteKey(ProxyEngine.XRAY))
    }

    @Test fun wrappedAndNativeTimeoutsNeverCountAsOtherFailures() {
        for (error in listOf(
            IllegalStateException("probe", java.util.concurrent.TimeoutException()),
            Exception("context deadline exceeded"), Exception("I/O TIMEOUT"),
            Exception("request timed out"), Exception("连接超时")
        )) {
            val result = Result.failure<Int>(error)
            assertEquals(NodeFilter.TIMEOUT, NodeFilter.status(result))
        }
        assertEquals(NodeFilter.FAILED, NodeFilter.status(Result.failure(Exception("无法设置上游连接超时"))))
        assertEquals(NodeFilter.OK, NodeFilter.status(Result.success(23)))
        assertEquals(NodeFilter.IDLE, NodeFilter.status(null))
    }

    @Test fun subscriptionUsageRequiresCountersAndClampsOverages() {
        assertNull(SubscriptionMeta(totalBytes = 1_000).remainingBytes)
        assertNull(SubscriptionMeta(uploadBytes = 10, totalBytes = 0).remainingBytes)
        assertEquals(500L, SubscriptionMeta(downloadBytes = 0, totalBytes = 500).remainingBytes)
        assertEquals(2L, SubscriptionMeta(uploadBytes = -5, downloadBytes = 18, totalBytes = 20).remainingBytes)
        val overage = SubscriptionMeta(uploadBytes = Long.MAX_VALUE, downloadBytes = 1, totalBytes = 20)
        assertEquals(Long.MAX_VALUE, overage.used)
        assertEquals(0L, overage.remainingBytes)
        assertNull(SubscriptionMeta(expireTime = 0).expiryMillis)
        assertNull(SubscriptionMeta(expireTime = Long.MAX_VALUE).expiryMillis)
        assertEquals(100_000L, SubscriptionMeta(expireTime = 100).expiryMillis)
    }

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

    @Test fun quickSelectionSkipsNestedNodesAndProtectsAgainstSourceOrModeChanges() {
        val slow = japan.copy(id = "slow", name = "大阪", password = "secret-token")
        val idle = japan.copy(id = "idle", name = "东京")
        val failed = japan.copy(id = "failed", name = "台北")
        val extra = japan.copy(id = "extra", name = "仅自动")
        val main = group.copy(members = listOf(auto.name, failed.name, idle.name, slow.name) + group.members + japan.name)
        val settings = config.activateFeed(feed.id).copy(profiles = config.profiles +
            listOf(slow, idle, failed, extra, japan.copy(id = "duplicate")),
            feeds = listOf(feed.copy(groups = listOf(main, auto.copy(members = listOf(extra.name))))))
        val favorites = setOf(slow.favoriteKey(settings.engine))
        val delays = mapOf(japan.id to Result.success(17), failed.id to Result.failure(IllegalArgumentException()))
        fun plan(input: AppConfig) = QuickNodeSelection(input, hongKong.id, favorites, delays)
        val snapshot = plan(settings)
        assertEquals(listOf(hongKong, slow, japan, idle, failed), snapshot.nodes)
        assertEquals(listOf(slow), snapshot.matching("大阪 HTTPS"))
        assertTrue(snapshot.matching("secret-token").isEmpty())
        assertTrue(snapshot.allows(japan, settings))
        assertFalse(snapshot.allows(extra, settings))
        assertFalse(snapshot.allows(japan, settings.copy(mode = RoutingMode.GLOBAL)))
        assertFalse(snapshot.allows(japan, settings.activateFeed(null)))
        assertTrue(extra in plan(settings.copy(mode = RoutingMode.GLOBAL)).nodes)
        assertFalse(plan(settings.copy(feeds = listOf(feed.copy(groups = listOf(auto))))).canChoose)
        assertFalse(plan(settings.copy(mode = RoutingMode.DIRECT)).canChoose)
    }

    @Test fun membershipChangesAffectOnlyTheChosenGroupAndRejectStaleViews() {
        val visible = config.activateFeed(feed.id)
        val pinned = visible.withGroupSelection(visible, group, japan.name)
        val both = pinned.withGroupSelection(visible, auto, hongKong.name)
        assertEquals(mapOf(group.name to japan.name, auto.name to hongKong.name), both.groupSelections)
        assertEquals(pinned, both.withGroupSelection(both, auto, null))
        assertThrows(IllegalArgumentException::class.java) { visible.withGroupSelection(visible, group, null) }
        assertThrows(IllegalArgumentException::class.java) { visible.withGroupSelection(visible, group, local.name) }
        assertThrows(IllegalArgumentException::class.java) { config.withGroupSelection(visible, group, japan.name) }
        assertThrows(IllegalArgumentException::class.java) {
            visible.copy(engine = ProxyEngine.SINGBOX).withGroupSelection(visible, group, japan.name)
        }
        assertThrows(IllegalArgumentException::class.java) {
            visible.copy(feeds = listOf(feed.copy(excludeKeywords = listOf("东京")))).withGroupSelection(visible, group, japan.name)
        }
    }

    @Test fun targetDirectoryUsesActiveGroupsProtocolsFavoritesAndNamesOnly() {
        val another = japan.copy(id = "jp2", password = "private-token", host = "private.example")
        val profile = config.copy(activeFeedID = feed.id, feeds = listOf(feed.copy(excludeKeywords = listOf("香港"))),
            profiles = config.profiles + another + japan.copy(id = "extra", name = "纽约", feed = "other"))
        val keys = setOf(another.favoriteKey(ProxyEngine.MIHOMO))
        val directory = RuleTargetDirectory(profile, keys)
        assertEquals(listOf(group.name, auto.name, japan.name), directory.select().entries.map { it.name })
        assertEquals(listOf(japan.name, group.name, auto.name), directory.select(preferred = japan.name).entries.map { it.name })
        assertEquals(1, directory.select(preferred = "不存在").counts[RuleTargetDirectory.Filter.FAVORITES])
        assertEquals(listOf(group.name, auto.name),
            directory.select(filter = RuleTargetDirectory.Filter.GROUPS, preferred = japan.name).entries.map { it.name })
        assertTrue(group.name in directory)
        assertFalse("纽约" in directory || local.name in directory || hongKong.name in directory)
        assertEquals(listOf(japan.name), directory.select("  代理\t东京 HttpS ", RuleTargetDirectory.Filter.FAVORITES).entries.map { it.name })
        assertEquals(2, directory.select("自动").counts[RuleTargetDirectory.Filter.ALL])
        assertTrue(directory.select("private").entries.isEmpty())
        val https = RuleTargetDirectory(profile.copy(engine = ProxyEngine.HTTPS), keys)
        assertEquals(listOf(japan.name), https.select().entries.map { it.name })
        assertEquals(listOf(RuleTargetDirectory.Filter.ALL), https.filters)
    }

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

    @Test fun reviewSeparatesFullReplacementFromRedactedSettingsAndProtectsNewerChanges() {
        val current = config.copy(perAppMode = PerAppMode.EXCLUDE, perAppPackages = listOf("com.example.private"))
        val fromFile = AppConfig(mode = RoutingMode.DIRECT, engine = ProxyEngine.XRAY)
        val complete = BackupService.preview(BackupService.export(fromFile, true), current) {
            it.copy(engine = ProxyEngine.HTTPS)
        }
        assertTrue(complete.replacesAll && complete.includesSecrets && !complete.legacy)
        assertEquals(1, complete.before.manual)
        assertEquals(1, complete.feedsRemoved)
        assertEquals(1, complete.manualRemoved)
        assertEquals(0, complete.after.manual)
        assertEquals(RoutingMode.DIRECT, complete.after.mode)
        assertTrue(complete.engineAdjusted)
        assertTrue(complete.appsChanged)
        assertEquals(ProxyEngine.HTTPS, complete.after.engine)
        assertEquals(complete.after.engine, complete.applyTo(current).engine)
        assertTrue(complete.applyTo(current.copy()).feeds.isEmpty())
        assertFalse(complete.isCurrent(current.copy(active = "other")))
        assertThrows(IllegalArgumentException::class.java) { complete.applyTo(current.copy(active = "other")) }
        assertNotNull(complete.exportedAt)
        val broken = current.copy(feeds = listOf(feed.copy(url = "invalid")))
        val recovery = BackupService.preview(BackupService.export(fromFile, true), broken)
        assertTrue(recovery.applyTo(broken).feeds.isEmpty())
        assertThrows(IllegalArgumentException::class.java) {
            BackupService.preview(BackupService.export(broken, true), current)
        }
        val settings = BackupService.preview(BackupService.export(fromFile), current)
        assertFalse(settings.includesSecrets || settings.replacesAll)
        assertEquals(1, settings.after.manual)
        assertEquals(1, settings.after.feeds)
        assertEquals(PerAppMode.OFF, settings.after.appMode)
        assertEquals(3, current.profiles.size)
        assertEquals(1, current.perAppPackages.size)
        val legacy = BackupService.preview("""{"version":1,"feeds":[],"profiles":[]}""", current)
        assertTrue(legacy.legacy && legacy.replacesAll)
        assertEquals(1, legacy.feedsRemoved)
    }

    @Test fun backupReviewMergesDuplicateAddressesAndHandlesBothMobileAndDesktopOfflineKeys() {
        val id = "a".repeat(32)
        val missing = "b".repeat(32)
        val current = config.copy(feeds = listOf(feed.copy(url = "https://sub.example/path?a=1"),
            SubscriptionFeed(id, "旧离线订阅")))
        val raw = """{"format":"flyxmesh-backup","version":1,"includes_secrets":true,"data":{
            "engine":"mihomo","mode":"rule","http_port":7890,"socks_port":7891,
            "profiles":[{"id":"manual","name":"更新","host":"new.example","port":443}],
            "feeds":[{"name":"同一地址","url":"https://SUB.example/path?a=1#unused"},
                     {"name":"新来源","url":"https://other.example/"},
                     {"name":"重命名","url":"https://OTHER.example/"},
                     {"id":"$id","url":"","exclude_keywords":["测试"]},
                     {"id":"$missing","exclude_keywords":["离线"]},
                     {"id":"$missing","url":"","exclude_keywords":["排除"]}]}}"""
        val plan = BackupService.preview(raw, current)
        assertTrue(plan.includesSecrets)
        assertFalse(plan.replacesAll)
        assertEquals(2, plan.feedsUpdated)
        assertEquals(1, plan.manualUpdated)
        assertEquals(1, plan.skippedOffline)
        assertEquals(3, plan.after.feeds)
        assertEquals("旧离线订阅", current.feeds[1].name)
        assertTrue(current.feeds[1].excludeKeywords.isEmpty())
        val next = plan.applyTo(current)
        assertEquals("重命名", next.feeds.last().name)
        assertEquals("同一地址", next.feeds.first().name)
        assertEquals(listOf("测试"), next.feeds[1].excludeKeywords)
        assertEquals("new.example", next.profiles.first { it.id == "manual" }.host)
        assertEquals(next, BackupService.import(raw, current) { assertEquals(1, it) })
    }

    @Test fun offlineReviewUnderstandsMobileIDsAndLeavesDesktopOnlyDnsAlone() {
        val id = "9D8B42EA-6A0E-4D66-A71B-95E7597FB4E5"
        val compact = id.lowercase().replace("-", "")
        val current = AppConfig(feeds = listOf(SubscriptionFeed(id, "Offline", excludeKeywords = listOf("hidden"))))
        val raw = BackupService.export(current, true)
        val data = objectJson(raw).obj("data")!!
        val exported = data["feeds"]!!.jsonArray.single().jsonObject
        assertEquals(compact, exported.string("id"))
        val legacy = current.copy(feeds = listOf(current.feeds.single().copy(url = "")))
        val canonical = BackupService.export(legacy, true)
        assertEquals(exported, objectJson(canonical).obj("data")!!["feeds"]!!.jsonArray.single())
        assertNull(BackupService.import(canonical, legacy).feeds.single().url)
        assertNull(objectJson(BackupService.export(current)).obj("data")!!["feeds"])
        val mobile = BackupService.preview(raw, AppConfig())
        assertTrue(mobile.replacesAll)
        assertEquals(0, mobile.skippedOffline)
        assertEquals(id, mobile.applyTo(AppConfig()).feeds.single().id)
        val desktop = """{"format":"flyxmesh-backup","version":1,"includes_secrets":true,"data":{
            "engine":"https","mode":"rule","http_port":7890,"socks_port":7891,
            "feeds":[{"id":"$compact","use_subscription_dns":true}]}}"""
        val plan = BackupService.preview(desktop, current)
        assertTrue(plan.hasDesktopDNS)
        assertEquals(0, plan.feedsUpdated)
        assertEquals(0, plan.skippedOffline)
        assertEquals(listOf("hidden"), plan.applyTo(current).feeds.single().excludeKeywords)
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
