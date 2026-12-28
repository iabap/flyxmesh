package io.flyxmesh.android.core

import com.sun.net.httpserver.HttpServer
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class SubscriptionRegressionTest {
    @Test fun outdatedSyncAndDeleteRequestsPreserveManualNodes() {
        val feed = SubscriptionFeed("daily", "Daily", "https://example.test/sub", "flyx", syncedAt = 10.0)
        val local = ProxyProfile("local", "Local", "local.example", 443)
        val cfg = AppConfig(profiles = listOf(local, local.copy(id = "remote", feed = feed.id)), feeds = listOf(feed)).activateFeed(feed.id)
        assertTrue(cfg.canSync(feed.copy(autoSync = true)))
        assertFalse(cfg.canSync(feed.copy(url = "https://example.test/other")))
        assertFalse(cfg.canSync(feed.copy(syncedAt = 9.0)))
        assertThrows(IllegalArgumentException::class.java) { cfg.removeFeed("") }
        assertThrows(IllegalArgumentException::class.java) { cfg.removeFeed(feed.copy(name = "Before")) }
        val removed = cfg.removeFeed(feed)
        assertEquals(listOf(local), removed.profiles)
        assertNull(removed.activeFeedID)
        assertFalse(removed.canSync(feed))
    }

    private val service = SubscriptionService()
    private val clash = """
        proxies:
          - {name: Alpha, type: socks5, server: 192.0.2.1, port: 1080}
          - {name: Beta, type: socks5, server: 192.0.2.2, port: 1080}
        proxy-groups:
          - {name: PROXY, type: select, proxies: [Alpha, Beta]}
        rule-providers:
          ads: {type: http, url: https://rules.example/domain.mrs, path: /unsafe/path, behavior: domain, format: mrs, proxy: PROXY}
          local: {type: inline, behavior: classical, payload: ["DOMAIN,local.example"]}
        rules:
          - DOMAIN,Before.Example,REJECT
          - RULE-SET,ads,REJECT
          - AND,((NETWORK,TCP),(DST-PORT,443)),Beta
          - RULE-SET,local,DIRECT,no-resolve
          - MATCH,PROXY
          - DOMAIN,late.example,REJECT
    """.trimIndent()
    private val chain = """
        {"outbounds":[
          {"type":"selector","tag":"PROXY","outbounds":["Exit","Relay"]},
          {"type":"selector","tag":"Hop","outbounds":["Relay"]},
          {"type":"shadowsocks","tag":"Exit","method":"aes-256-gcm","password":"example","detour":"Outer"},
          {"type":"shadowtls","tag":"Outer","version":3,"password":"example","server":"192.0.2.2","server_port":8443,
           "tls":{"enabled":true,"server_name":"example.org"},"detour":"Hop"},
          {"type":"socks","tag":"Relay","server":"192.0.2.1","server_port":1080}
        ],"route":{"final":"PROXY"}}
    """.trimIndent()

    private fun mihomo(config: AppConfig) =
        objectJson(MihomoConfigCompiler.compile(config, controllerPort = 9090, secret = "test").configuration)

    private fun AppConfig.excluding(vararg names: String) =
        copy(feeds = feeds.map { it.copy(excludeKeywords = names.toList()) })

    @Test fun nativeMihomoRulesSurviveRoundTripAndRespectOrderingAndOverrides() {
        val config = service.importOffline(clash).apply(AppConfig(engine = ProxyEngine.MIHOMO))
        val restored = BackupService.import(BackupService.export(config, includeSecrets = true))
        val compiled = mihomo(restored.copy(disabledFeedRules = listOf("DOMAIN,before.example"), customRules = listOf(
            CustomRule("override", RuleType.DOMAIN, "first.example", RuleAction.PROXY, true, "Beta")
        )))
        val rules = compiled.words("rules")
        assertEquals(listOf("DOMAIN,first.example,Beta", "RULE-SET,ads,REJECT",
            "AND,((NETWORK,TCP),(DST-PORT,443)),Beta", "RULE-SET,local,DIRECT,no-resolve", "MATCH,PROXY"), rules.takeLast(5))
        assertFalse(rules.any { it.contains("late.example") || it.contains("Before.Example") })
        val providers = requireNotNull(compiled.obj("rule-providers"))
        assertEquals(setOf("ads", "local"), providers.keys)
        assertTrue(providers.obj("ads")!!.string("path")!!.startsWith("rule-providers/"))
        assertEquals("PROXY", providers.obj("ads")!!.string("proxy"))
        assertFalse("path" in providers.obj("local")!!)
        assertFalse(mihomo(config.copy(disabledFeedRules = listOf("RULE-SET,ads"))).words("rules").any { "RULE-SET,ads" in it })
        assertEquals("MATCH,DIRECT", mihomo(config.copy(ruleFallback = RuleFallback.DIRECT)).words("rules").last())
        assertThrows(IllegalStateException::class.java) { service.importOffline(clash.replace("type: http,", "type: file,")) }
    }

    @Test fun mihomoPreservesRelayAndRefusesAnUnresolvedOrEmptiedDialer() {
        val data = clash.replace("name: Alpha,", "name: Alpha, dialer-proxy: Hop, routing-mark: 7, interface-name: old,")
            .replace("proxy-groups:", "proxy-groups:\n  - {name: Hop, type: select, proxies: [Beta]}")
        val config = service.importOffline(data).apply(AppConfig(engine = ProxyEngine.MIHOMO))
        val proxy = mihomo(config).array("proxies").first().jsonObject
        assertEquals("Hop", proxy.string("dialer-proxy"))
        val preview = NodeFilterPreview(config, config.activeFeedID!!, listOf("Beta"))
        assertTrue(preview.blocked.orEmpty().contains("中转"))
        assertEquals(listOf("Beta"), preview.hiddenExamples)
        assertNull(proxy["routing-mark"])
        assertNull(proxy["interface-name"])
        assertThrows(IllegalArgumentException::class.java) { mihomo(config.excluding("Beta")) }
        val directHop = service.importOffline(data.replace("dialer-proxy: Hop", "dialer-proxy: Beta")).apply(AppConfig())
        assertThrows(IllegalArgumentException::class.java) { mihomo(directHop.excluding("Beta")) }
        assertTrue(mihomo(directHop.excluding("Alpha")).array("proxies").size == 1)
        val unknown = service.importOffline(data.replace("dialer-proxy: Hop", "dialer-proxy: unknown")).apply(AppConfig())
        assertThrows(IllegalArgumentException::class.java) { mihomo(unknown) }
    }

    @Test fun shadowTlsKeepsBothLayersAndRequiresRelayForRuntimeAndDiagnostics() {
        val config = service.importOffline(chain).apply(AppConfig(engine = ProxyEngine.SINGBOX))
        val exit = config.activeProfiles.single { it.name == "Exit" }
        assertEquals(8443, exit.port)
        val compiled = SingboxConfigCompiler.compile(config, 9090, "test", subscriptionJson = chain)
        val outbounds = objectJson(compiled.configuration).array("outbounds").associate { it.jsonObject.string("tag") to it.jsonObject }
        assertEquals("Outer", outbounds.getValue("Exit").string("detour"))
        assertNull(outbounds.getValue("Exit")["server"])
        assertNull(outbounds.getValue("Exit")["server_port"])
        assertEquals("Hop", outbounds.getValue("Outer").string("detour"))
        assertEquals(listOf("Exit", "Relay"), outbounds.getValue("PROXY").words("outbounds"))
        val diagnostics = flyxJson.parseToJsonElement(SingboxConfigCompiler.diagnosticOutbounds(config, exit)).jsonArray
        assertEquals(setOf("shadowsocks", "shadowtls", "socks"), diagnostics.map { it.jsonObject.string("type") }.toSet())
        for (name in listOf("Relay", "Outer")) {
            assertThrows(IllegalArgumentException::class.java) {
                SingboxConfigCompiler.compile(config.excluding(name), 9090, "test", subscriptionJson = chain)
            }
        }
        val direct = chain.replace("\"detour\":\"Hop\"", "\"detour\":\"Relay\"")
        val simpler = service.importOffline(direct).apply(AppConfig(engine = ProxyEngine.SINGBOX))
        assertThrows(IllegalArgumentException::class.java) { SingboxConfigCompiler.compile(simpler.excluding("Relay"), 9090, "test") }
        assertThrows(IllegalArgumentException::class.java) { SingboxConfigCompiler.outboundJSON(exit) }
    }

    @Test fun desktopSelectionMigratesOnceAndDoesNotPinAnotherSubscription() {
        val backup = """{"format":"flyxmesh-backup","version":1,"data":{"engine":"xray","mode":"rule","http_port":7890,
            "socks_port":7891,"xray_groups":{"PROXY":"Beta"}}}"""
        val initial = service.importOffline(clash).apply(BackupService.import(backup))
        assertEquals("Beta", initial.displayedNode())
        assertTrue(initial.xrayGroups.isEmpty())
        val switched = initial.copy(groupSelections = mapOf("PROXY" to "Alpha"))
        val runtime = objectJson(XrayConfigCompiler.compile(switched).configuration)
        assertEquals("Alpha", switched.displayedNode())
        assertEquals("Alpha", runtime.obj("routing")!!.array("rules").last().jsonObject.string("outboundTag"))
        assertEquals("Alpha", initial.copy(groupSelections = emptyMap()).migrated().displayedNode())
        val another = service.importOffline(clash)
        val next = another.apply(initial).activateFeed(another.feed.id)
        assertEquals("Alpha", next.displayedNode())
        assertEquals("Beta", next.activateFeed(initial.activeFeedID).displayedNode())
    }

    @Test fun offlineDesktopOverridesMatchOnlyExistingOfflineIdsAndDoNotBlockManualRestore() {
        val id = "0123456789abcdef0123456789abcdef"
        val backup = """{"format":"flyxmesh-backup","version":1,"includes_secrets":true,"data":{
            "engine":"https","mode":"rule","http_port":7890,"socks_port":7891,
            "profiles":[{"id":"manual","host":"proxy.example","port":443}],
            "feeds":[{"id":"$id","kind":"mihomo","exclude_keywords":["quota"],"disabled_feed_rules":["DOMAIN,ads.example"]}]}}"""
        var skipped = 0
        val imported = BackupService.import(backup) { skipped = it }
        assertEquals(1, skipped)
        assertEquals("manual", imported.profiles.single().id)
        assertTrue(imported.feeds.isEmpty())
        val existing = AppConfig(feeds = listOf(SubscriptionFeed(id, "Offline")))
        val matched = BackupService.import(backup, existing).feeds.single()
        assertEquals(listOf("quota"), matched.excludeKeywords)
        assertEquals(listOf("DOMAIN,ads.example"), matched.disabledFeedRules)
        assertThrows(IllegalArgumentException::class.java) { BackupService.import(backup.replace(id, "bad")) }
        assertThrows(IllegalArgumentException::class.java) { BackupService.import(backup.replace("\"kind\":", "\"url\":\"file:///bad\",\"kind\":")) }
        assertThrows(IllegalArgumentException::class.java) { BackupService.import(backup.replace("true", "false")) }
    }

    @Test fun transientPartialSyncRetainsTheWorkingSnapshotAndExplicitDenialFails() {
        val status = AtomicInteger(200)
        val links = AtomicReference("socks5://192.0.2.5:1080#First")
        val server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
        server.createContext("/open_api/sub/") { exchange ->
            val format = query(exchange.requestURI.rawQuery, form = true)["format"]
            val text = when (format) {
                "pxlocal" -> """{"version":1,"name":"Panel","nodes":[]}"""
                "clash" -> clash
                "singbox" -> chain
                else -> base64(links.get())
            }
            val data = text.toByteArray()
            exchange.sendResponseHeaders(if (format == "pxlocal") 200 else status.get(), data.size.toLong())
            exchange.responseBody.use { it.write(data) }
        }
        server.start()
        try {
            val host = server.address.address.hostAddress.let { if (':' in it) "[$it]" else it }
            val url = "http://$host:${server.address.port}/open_api/sub/test"
            val initial = service.pull(url).apply(AppConfig(engine = ProxyEngine.XRAY))
            assertEquals(1, initial.activeProfiles.size)
            assertTrue("RULE-SET,ads,REJECT" in mihomo(initial).words("rules"))
            status.set(503)
            val partial = service.pull(url, existing = initial.activeFeed)
            val after = partial.apply(initial)
            assertEquals(initial.profiles, after.profiles)
            assertEquals(initial.active, after.active)
            assertEquals(initial.activeFeed?.syncedAt, after.activeFeed?.syncedAt)
            assertNotNull(after.activeFeed?.syncError)
            assertEquals(1, XrayConfigCompiler.compile(after).proxyTags.size)
            assertNotNull(partial.apply(AppConfig()).activeFeed?.syncError)
            status.set(403)
            assertThrows(IllegalStateException::class.java) { service.pull(url, existing = after.activeFeed) }
            status.set(200)
            assertNull(service.pull(url, existing = after.activeFeed).apply(after).activeFeed?.syncError)
            for (bad in listOf("<html>gateway error</html>", "naive+https://missing@edge.example:443")) {
                links.set(bad)
                val broken = service.pull(url, existing = after.activeFeed)
                assertNotNull(broken.refreshFailure(after))
                assertEquals(after.profiles, broken.apply(after).profiles)
            }
            for (valid in listOf("naive+https://user:pass@edge.example:443#Other", "")) {
                links.set(valid)
                val replacement = service.pull(url, existing = after.activeFeed)
                assertTrue(replacement.formatErrors.isEmpty())
                assertFalse(replacement.apply(after).profiles.any { it.source == "xray" })
                assertThrows(IllegalArgumentException::class.java) { ShareURIParser.parseList(base64(valid)) }
            }
        } finally {
            server.stop(0)
        }
    }
}
