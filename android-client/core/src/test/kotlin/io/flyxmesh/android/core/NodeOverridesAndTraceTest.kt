package io.flyxmesh.android.core

import com.sun.net.httpserver.HttpServer
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.*
import org.junit.Test
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.util.concurrent.CancellationException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class NodeOverridesAndTraceTest {
    @Test fun cancelledTraceStopsAfterResolutionBeforeAnyHandshake() {
        var checks = 0
        assertThrows(CancellationException::class.java) {
            Diagnostics.traceDomain("192.0.2.1", AppConfig(), checkActive = {
                if (++checks == 2) throw CancellationException("cancelled")
            })
        }
        assertEquals(2, checks)
    }

    private val notice = ProxyProfile("notice", "TRAFFIC available", "notice.example", 443, feed = "subscription")
    private val reset = notice.copy(id = "reset", name = "Reset: 22")
    private val exit = notice.copy(id = "exit", name = "Tokyo", host = "tokyo.example")
    private val primary = PolicyGroup("PROXY", GroupKind.SELECTOR, members = listOf("Traffic policy", exit.name, "Backup"))
    private val nested = PolicyGroup("Traffic policy", GroupKind.SELECTOR, members = listOf(notice.name))
    private val alternate = PolicyGroup("Backup", GroupKind.SELECTOR, members = listOf(exit.name, "PASS"))
    private val blocked = FeedRule(RuleType.DOMAIN_SUFFIX, ".ADS.Example.com", RuleAction.REJECT)
    private val feed = SubscriptionFeed("subscription", "Example", url = "https://feed.example/config", kind = "clash",
        groups = listOf(primary, nested, alternate), rules = listOf(blocked),
        defaultAction = RuleAction.PROXY, excludeKeywords = listOf("traffic", "/^reset:/", "/^(direct|pass)$/"))
    private val config = AppConfig(engine = ProxyEngine.MIHOMO, activeFeedID = feed.id, active = notice.id,
        profiles = listOf(notice, reset, exit), feeds = listOf(feed))

    @Test fun previewCountsUniqueNamesAndRestoresWithoutSaving() {
        val demo = config.copy(engine = ProxyEngine.HTTPS, active = exit.id,
            profiles = config.profiles + listOf(exit.copy(id = "again"), exit.copy(id = "direct", name = "DIRECT"),
                exit.copy(id = "other", feed = "b", name = "Tokyo Other")))
        val preview = NodeFilterPreview(demo, feed.id, listOf(" /TOK/ ", "/TOK/"))
        assertEquals(3, preview.total)
        assertEquals(listOf("/TOK/"), preview.keywords)
        assertEquals(listOf(exit.name), preview.hiddenExamples)
        assertEquals(setOf(notice.name, reset.name), preview.restoredExamples.toSet())
        assertEquals(exit.name, preview.selected)
        assertNull(preview.blocked)
        assertEquals(2, NodeFilterPreview(demo, feed.id, emptyList()).restored)
        assertThrows(IllegalArgumentException::class.java) { NodeFilterPreview(demo, feed.id, listOf("/[/")) }
        assertThrows(IllegalArgumentException::class.java) { NodeFilterPreview(demo, "b", emptyList()) }
        assertEquals(2, demo.filteredNodeCount(feed))
    }

    @Test fun filtersNamesWithoutMutatingFeedAndKeepsSelectionAndGroupUsable() {
        assertEquals(listOf(exit), config.activeProfiles)
        assertEquals(exit, config.activeProfile)
        assertEquals(2, config.filteredNodeCount(feed))
        assertEquals(listOf(notice, reset, exit), config.sourceNodes)
        assertEquals(listOf(notice.name), config.activeFeed?.groups?.single { it.name == nested.name }?.members)
        assertEquals(listOf("DIRECT"), config.activeGroups.single { it.name == nested.name }.members)
        assertEquals(primary.members, config.primaryGroup?.members)
        assertEquals(listOf(exit.name, "PASS"), config.activeGroups.single { it.name == alternate.name }.members)
        assertEquals(listOf("DIRECT"), compileMihomo(config).groupTargets.getValue(nested.name).members.keys.toList())
        assertEquals(listOf("DIRECT"), compileSingbox(config).groupTargets.getValue(nested.name).members.keys.toList())
        assertTrue(compileXray(config).proxyTags.keys == setOf(exit.id))
        assertTrue(runCatching { NodeExclusions.normalize(listOf("/[/")) }.exceptionOrNull()?.message.orEmpty().contains("正则表达式无效"))
    }

    @Test fun preservesPreferencesWhenSyncingAndThroughBothBackupFormats() {
        val signature = blocked.signature()
        assertEquals("DOMAIN-SUFFIX,ads.example.com", signature)
        val custom = CustomRule("override", RuleType.DOMAIN, "override.example", RuleAction.PROXY, true, " Backup ")
        val original = config.copy(interruptOnSwitch = true, disabledFeedRules = listOf(signature), customRules = listOf(custom))
        val synced = SubscriptionImport(feed.copy(excludeKeywords = emptyList()), original.sourceNodes).apply(original)
        assertEquals(feed.excludeKeywords, synced.activeFeed?.excludeKeywords)
        assertEquals(exit.id, synced.active)
        val full = BackupService.import(BackupService.export(original, includeSecrets = true))
        assertEquals(feed.excludeKeywords, full.activeFeed?.excludeKeywords)
        assertEquals("Backup", full.customRules.single().target)
        assertTrue(full.interruptOnSwitch)
        assertEquals(listOf(signature), full.disabledFeedRules)
        val redacted = BackupService.import(BackupService.export(original))
        assertTrue(redacted.interruptOnSwitch)
        assertEquals(listOf(signature), redacted.disabledFeedRules)
        assertEquals("Backup", redacted.customRules.single().target)
        assertNull(custom.copy(action = RuleAction.DIRECT).normalized().target)
    }

    @Test fun disablingARuleOnlyChangesItsOwnSubscription() {
        val another = feed.copy(id = "another", url = "https://other.example/config")
        val updated = config.copy(feeds = listOf(feed.copy(disabledFeedRules = listOf(blocked.signature())), another))
        assertTrue(updated.enabledFeedRules().isEmpty())
        assertEquals(listOf(blocked), updated.copy(activeFeedID = another.id).enabledFeedRules())
        val synced = SubscriptionImport(feed, updated.sourceNodes).apply(updated)
        assertTrue(synced.enabledFeedRules().isEmpty())
    }

    @Test fun customTargetsUseNamedManualNodesAndFallBackWithoutChangingAction() {
        val main = ProxyProfile("main", "Main", "primary.example", 443)
        val other = ProxyProfile("other", "Tokyo", "alternate.example", 443)
        val reserved = other.copy(id = "reserved", name = "DIRECT")
        val nodes = listOf(main, other, reserved, notice)
        val custom = listOf(other.name, reserved.name, notice.name, "REJECT", null).mapIndexed { index, name ->
            CustomRule("r$index", RuleType.DOMAIN, "r$index.example", RuleAction.PROXY, true, name)
        }
        val settings = AppConfig(active = main.id, profiles = nodes, customRules = custom)
        val expected = listOf(other.name, reserved.name, main.name, main.name, main.name)
        for (engine in ProxyEngine.entries) {
            val routing = RuleEngine(settings.copy(engine = engine))
            assertEquals(expected, custom.map { routing.decision(it.value).second.target })
            val global = RuleEngine(settings.copy(engine = engine, mode = RoutingMode.GLOBAL))
            assertEquals(main.name, global.decision(custom.first().value).second.target)
        }
        val mihomo = objectJson(compileMihomo(settings).configuration).words("rules")
        val singbox = objectJson(compileSingbox(settings).configuration).obj("route")!!.array("rules").map { it.jsonObject }
        val xray = objectJson(compileXray(settings).configuration).obj("routing")!!.array("rules").map { it.jsonObject }
        custom.zip(expected).forEach { (rule, target) ->
            val host = rule.value
            val tag = if (target == reserved.name) "DIRECT 2" else target
            assertTrue("DOMAIN,$host,$tag" in mihomo)
            assertEquals(target, singbox.single { host in it.words("domain") }.string("outbound"))
            assertEquals(target, xray.single { "full:$host" in it.words("domain") }.string("outboundTag"))
        }
    }

    @Test fun routesOverridesAndSkipsDisabledFeedRulesInEveryCompiler() {
        val override = CustomRule("override", RuleType.DOMAIN, "override.example", RuleAction.PROXY, true, alternate.name)
        val missing = override.copy(id = "missing", value = "missing.example", target = notice.name)
        val updated = config.copy(disabledFeedRules = listOf(blocked.signature()), customRules = listOf(override, missing))
        val routes = RuleEngine(updated)
        assertEquals(alternate.name, routes.decision(override.value).second.target)
        assertEquals("custom", routes.decision(override.value).second.source)
        assertEquals(primary.name, routes.decision(missing.value).second.target)
        assertEquals("fallback", routes.decision("sub.ads.example.com").second.source)
        assertEquals(RuleAction.REJECT, RuleEngine(config).evaluate("sub.ads.example.com"))

        val mihomo = objectJson(compileMihomo(updated).configuration).words("rules")
        assertTrue(mihomo.contains("DOMAIN,override.example,Backup"))
        assertTrue(mihomo.contains("DOMAIN,missing.example,PROXY"))
        assertFalse(mihomo.any { "ads.example.com" in it })
        val singbox = objectJson(compileSingbox(updated).configuration).obj("route")!!.array("rules").map { it.jsonObject }
        assertEquals(alternate.name, singbox.single { override.value in it.words("domain") }.string("outbound"))
        assertEquals(primary.name, singbox.single { missing.value in it.words("domain") }.string("outbound"))
        assertFalse(singbox.any { "ads.example.com" in it.words("domain_suffix") })
        val xray = objectJson(compileXray(updated).configuration).obj("routing")!!.array("rules").map { it.jsonObject }
        assertEquals(exit.name, xray.single { "full:${override.value}" in it.words("domain") }.string("outboundTag"))
        assertEquals("direct", xray.single { "full:${missing.value}" in it.words("domain") }.string("outboundTag"))
        assertFalse(xray.any { "domain:ads.example.com" in it.words("domain") })
    }

    @Test fun skipsIndividualValuesInCachedSingboxRules() {
        val raw = """{"route":{"rules":[
            {"domain_suffix":[".ads.example.com","news.example.com"],"outbound":"Backup"},
            {"domain_suffix":"ads.example.com","action":"reject"},
            {"network":["tcp"],"outbound":"Backup"}
        ]}}"""
        val updated = config.copy(disabledFeedRules = listOf(blocked.signature()))
        val rules = objectJson(compileSingbox(updated, raw).configuration).obj("route")!!.array("rules").map { it.jsonObject }
        assertEquals(listOf("news.example.com"), rules.single { it.words("domain_suffix").contains("news.example.com") }.words("domain_suffix"))
        assertFalse(rules.any { it.string("action") == "reject" || it.string("domain_suffix") == "ads.example.com" })
        assertTrue(rules.any { it.words("network") == listOf("tcp") })
    }

    @Test fun tracesProxyWithNonPublicDnsAndHonorsLiveNestedGroupSelection() {
        val portProbe = Executors.newSingleThreadExecutor()
        val url = "http://198.51.100.24/trace"
        val updated = config.copy(groupSelections = mapOf(primary.name to alternate.name))
        try {
            ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { proxy ->
                proxy.soTimeout = 5000
                val request = portProbe.submit<String> {
                    proxy.accept().use { peer ->
                        peer.soTimeout = 5000
                        val lines = peer.getInputStream().bufferedReader()
                        val requestLine = lines.readLine()
                        while (!lines.readLine().isNullOrEmpty()) Unit
                        peer.getOutputStream().write("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n".toByteArray())
                        requestLine
                    }
                }
                val trace = Diagnostics.traceDomain(url, updated, proxy.localPort, mapOf(alternate.name to "PASS"))
                assertEquals("GET $url HTTP/1.1", request.get(5, TimeUnit.SECONDS))
                assertTrue(trace.ok)
                assertEquals(listOf("198.51.100.24"), trace.dns.ips)
                assertNotNull(trace.dns.warning)
                assertEquals("fallback", trace.rule?.layer)
                assertEquals(listOf(primary.name, alternate.name, "PASS"), trace.route?.chain)
                assertEquals(204, trace.handshake?.status)
            }
        } finally {
            portProbe.shutdownNow()
        }
    }

    @Test fun reportsInvalidInputRejectedRulesAndUnconnectedProxyAtTheirStages() {
        assertEquals("dns", Diagnostics.traceDomain("https://user@host.example", config).failedStage)
        val ip = "198.51.100.24"
        val reject = CustomRule("reject", RuleType.IP_CIDR, "$ip/32", RuleAction.REJECT, true)
        val rejected = Diagnostics.traceDomain(ip, config.copy(engine = ProxyEngine.HTTPS, customRules = listOf(reject)))
        assertEquals("rule", rejected.failedStage)
        assertEquals("custom", rejected.rule?.layer)
        assertNull(rejected.handshake)
        val estimated = Diagnostics.traceDomain(ip, config.copy(customRules = listOf(reject)))
        assertTrue(estimated.rule?.estimated == true)
        assertEquals("handshake", estimated.failedStage)
        val disconnected = Diagnostics.traceDomain(ip, config)
        assertEquals("handshake", disconnected.failedStage)
        assertNotNull(disconnected.handshake?.error)
    }

    @Test fun bandwidthProbeChecksForCancellationAndHonorsByteLimit() {
        val origin = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val bytes = ByteArray(48 * 1024) { 1 }
        origin.createContext("/test") { it.use { request ->
            request.sendResponseHeaders(200, bytes.size.toLong())
            request.responseBody.write(bytes)
        } }
        origin.start()
        try {
            val url = "http://127.0.0.1:${origin.address.port}/test"
            var checks = 0
            val cancelled = runCatching {
                Diagnostics.probe(url, bytesLimit = bytes.size) {
                    if (++checks == 3) throw CancellationException("stop")
                }
            }
            assertTrue(cancelled.exceptionOrNull() is CancellationException)
            assertEquals(3, checks)
            val next = Diagnostics.probe(url, bytesLimit = 12345)
            assertEquals(12345L, next.bytes)
            assertTrue(next.bytesPerSecond > 0)
        } finally {
            origin.stop(0)
        }
    }

    @Test fun probeHintsDoNotEchoCredentialsOrNativeMessages() {
        val privateURL = "https://user:token@private.example/path?auth=abc"
        assertTrue(Exception("x509: $privateURL").probeHint().contains("TLS"))
        assertTrue(Exception("I/O timeout: $privateURL").probeHint().contains("超时"))
        assertTrue(java.net.UnknownHostException(privateURL).probeHint().contains("DNS"))
        assertFalse(Exception("connection failed $privateURL").probeHint().contains("token"))
    }

    @Test fun tracesDirectHttpAndReportsAnUpstreamStatusFailure() {
        val origin = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        origin.createContext("/ok") { it.use { request -> request.sendResponseHeaders(204, -1) } }
        origin.createContext("/fail") { it.use { request -> request.sendResponseHeaders(503, -1) } }
        origin.start()
        try {
            val base = "http://127.0.0.1:${origin.address.port}"
            val direct = config.copy(mode = RoutingMode.DIRECT)
            val success = Diagnostics.traceDomain("$base/ok", direct, localPort = 1)
            assertTrue(success.ok)
            assertEquals("mode", success.rule?.layer)
            assertEquals(listOf("DIRECT"), success.route?.chain)
            assertNull(success.dns.warning)
            val failed = Diagnostics.traceDomain("$base/fail", direct)
            assertFalse(failed.ok)
            assertEquals("handshake", failed.failedStage)
            assertEquals("HTTP 503", failed.handshake?.error)
        } finally {
            origin.stop(0)
        }
    }

    private fun compileMihomo(config: AppConfig) = MihomoConfigCompiler.compile(config, controllerPort = 19090, secret = "test")
    private fun compileSingbox(config: AppConfig, raw: String? = null) =
        SingboxConfigCompiler.compile(config, 19090, "test", subscriptionJson = raw)
    private fun compileXray(config: AppConfig) = XrayConfigCompiler.compile(config)
}
