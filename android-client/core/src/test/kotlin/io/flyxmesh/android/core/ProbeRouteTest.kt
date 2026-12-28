package io.flyxmesh.android.core

import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.*
import org.junit.Test

class ProbeRouteTest {
    private val exit = ProxyProfile("a", "Exit", "edge.example", 443, source = "singbox", feed = "feed",
        outboundJSON = base64("""{"type":"http","detour":"Route"}"""))
    private val relay = ProxyProfile("b", "Relay", "relay.example", 8443, source = "singbox", feed = "feed")
    private val feed = SubscriptionFeed("feed", "Test", kind = "singbox", groups = listOf(
        PolicyGroup("Route", GroupKind.SELECTOR, members = listOf("Inner")),
        PolicyGroup("Inner", GroupKind.SELECTOR, members = listOf("Other", "Relay"))
    ))
    private val config = AppConfig(engine = ProxyEngine.SINGBOX, activeFeedID = "feed",
        profiles = listOf(exit, relay, relay.copy(id = "c", port = 9000), relay.copy(id = "d", name = "Other")),
        groupSelections = mapOf("Inner" to "Relay"), feeds = listOf(feed))

    @Test fun relayIsNeverReducedToAnIsolatedExit() {
        assertFalse(exit.compatible(ProxyEngine.HTTPS))
        assertFalse(exit.compatible(ProxyEngine.XRAY))
        assertThrows(IllegalArgumentException::class.java) { MihomoConfigCompiler.diagnosticProxy(exit) }
        val rows = flyxJson.parseToJsonElement(SingboxConfigCompiler.diagnosticOutbounds(config, exit)).jsonArray
        assertEquals(2, rows.size)
        val first = rows.first { it.jsonObject.string("tag") == "proxy" }.jsonObject
        val hop = rows.first { it.jsonObject.string("tag") == first.string("detour") }
        assertEquals("8443", hop.jsonObject["server_port"].toString())
        val isolated = objectJson(MihomoConfigCompiler.diagnosticProxy(relay)).array("proxies").single().jsonObject
        assertEquals("proxy", isolated.string("name"))
        assertEquals("relay.example", isolated.string("server"))
    }

    @Test fun rejectStaleOrUnresolvableSources() {
        val changed = config.copy(profiles = listOf(exit.copy(sni = "new.example"), relay))
        assertFalse(changed.sameProbeSource(config))
        assertFalse(config.copy(groupSelections = emptyMap()).sameProbeSource(config))
        assertFalse(config.copy(engine = ProxyEngine.MIHOMO).sameProbeSource(config))
        assertThrows(IllegalArgumentException::class.java) { SingboxConfigCompiler.diagnosticOutbounds(changed, exit) }
        val cycle = config.copy(feeds = listOf(feed.copy(groups = listOf(
            PolicyGroup("Route", GroupKind.SELECTOR, members = listOf("Route"))
        ))))
        assertThrows(IllegalArgumentException::class.java) { SingboxConfigCompiler.diagnosticOutbounds(cycle, exit) }
        val excluded = config.copy(feeds = listOf(feed.copy(excludeKeywords = listOf("Relay", "Other"))))
        assertThrows(IllegalArgumentException::class.java) { SingboxConfigCompiler.diagnosticOutbounds(excluded, exit) }
    }

    @Test fun statusMustBe204EvenWhenWebsiteIsReachable() {
        assertTrue(ProbeResult(404, 20).reachable)
        for (code in listOf(200, 301, 302, 403, 404, 407, 500)) {
            assertThrows(IllegalStateException::class.java) { ProbeResult(code, 20).verifiedDelay() }
        }
        assertEquals(1, ProbeResult(204, 0).verifiedDelay())
        assertEquals(14, ProbeResult(204, 14).verifiedDelay())
    }
}
