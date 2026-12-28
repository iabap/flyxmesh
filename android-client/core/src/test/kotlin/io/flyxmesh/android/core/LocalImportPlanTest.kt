package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class LocalImportPlanTest {
    private val link = "https://member:secret@edge.example:443#Tokyo"
    private val second = "https://other:secret@osaka.example:443?insecure=1#Osaka"
    private val subscription = "https://sub.example/subscription?token=private"
    private val json = """{"outbounds":[{"type":"http","tag":"Test","server":"edge.example","server_port":443,"tls":{"enabled":true}}]}"""

    @Test fun countOnlyNewUniqueLinksAndKeepLocalEdits() {
        val local = ShareURIParser.parse(link).copy(name = "Edited", upstreamIP = "192.0.2.4")
        val source = AppConfig(active = local.id, profiles = listOf(local))
        val raw = listOf("# ignored", "", link, link, "broken", subscription, second, second).joinToString("\r\n")
        val plan = LocalImportPlan.shares(base64(raw), source)
        assertEquals(1, plan.count)
        assertEquals(1, plan.existing)
        assertEquals(2, plan.repeated)
        assertEquals(1, plan.invalid)
        assertEquals(1, plan.subscriptionLinks)
        assertEquals("HTTPS 1", plan.protocols)
        assertEquals(1, plan.insecure)
        val next = plan.applying(source, false)
        assertEquals(local, next.profiles.first())
        assertEquals(local.id, next.active)
        assertEquals(2, next.profiles.size)
        assertThrows(IllegalArgumentException::class.java) { plan.applying(next, false) }
        val duplicate = LocalImportPlan.shares(link, next)
        assertFalse(duplicate.canSave)
        assertThrows(IllegalArgumentException::class.java) { duplicate.applying(next, true) }
    }

    @Test fun activationIsExplicitAndRequiresCompatibleNodes() {
        val old = ShareURIParser.parse(second).copy(feed = "current")
        val source = AppConfig(active = old.id, activeFeedID = old.feed, profiles = listOf(old),
            feeds = listOf(SubscriptionFeed(old.feed, "Current")))
        val plan = LocalImportPlan.shares(link, source)
        assertTrue(plan.canActivate)
        assertFalse(plan.activateInitially)
        assertEquals("current", plan.applying(source, false).activeFeedID)
        val switched = plan.applying(source, true)
        assertNull(switched.activeFeedID)
        assertEquals("edge.example", switched.activeProfile?.host)
        assertEquals(old.id, switched.sourceSelections["current"]?.nodeID)
        val unsupported = LocalImportPlan.shares("socks5://socks.example:1080", source)
        assertFalse(unsupported.canActivate)
        assertEquals("current", unsupported.applying(source, true).activeFeedID)
    }

    @Test fun offlinePlansAreAdditiveAndCheckForExistingContent() {
        val feed = SubscriptionFeed("f", "Offline", kind = "singbox")
        val source = AppConfig(feeds = listOf(feed))
        val duplicate = LocalImportPlan.offline(json, source, name = "Different") { _, _ -> json + "\n" }
        assertFalse(duplicate.canSave)
        assertThrows(IllegalArgumentException::class.java) { duplicate.applying(source, true) }
        val plan = LocalImportPlan.offline(json, source, name = "Offline")
        assertTrue(plan.renamed)
        assertEquals("Offline 2", plan.subscription?.feed?.name)
        assertEquals(1, plan.compatible)
        val stored = plan.applying(source, false)
        assertEquals(feed, stored.feeds.first())
        assertNull(stored.activeFeedID)
        assertEquals(plan.subscription?.feed?.id, plan.applying(source, true).activeFeedID)
    }

    @Test fun offlineDocumentDoesNotRetainSignedAddressesOrExposePrivateLabels() {
        for (address in listOf(subscription, "https://sub.test/?%74oken=private", "https://sub.test/?X-Amz-Signature=private")) {
            val mixed = "$link\n$address\n"
            assertThrows(IllegalArgumentException::class.java) { ShareURIParser.parse(address) }
            for (input in listOf(mixed, java.util.Base64.getEncoder().encodeToString(mixed.toByteArray()))) {
                val error = assertThrows(IllegalArgumentException::class.java) { LocalImportPlan.offline(input, AppConfig()) }
                assertTrue(error.message.orEmpty().contains("订阅地址"))
                assertFalse(error.message.orEmpty().contains("private"))
            }
        }
        for (label in listOf("Token=private", "x/signature", "password: private", "c".repeat(40))) {
            assertEquals("离线订阅", LocalImportPlan.offline(json, AppConfig(), name = label).subscription?.feed?.name)
        }
        assertEquals(1, LocalImportPlan.offline(second, AppConfig()).count)
        val malformed = LocalImportPlan.shares("$link\nhttps://edge.test/?%x1=private", AppConfig())
        assertEquals(1, malformed.invalid)
    }

    @Test fun rejectSubscriptionAddressesAndKeepErrorsPrivate() {
        val plan = LocalImportPlan.shares(listOf(subscription, "https://sub.test/?%74oken=secret",
            "https://edge.test/api/private").joinToString("\n"), AppConfig())
        assertEquals(3, plan.subscriptionLinks)
        assertFalse(plan.canSave)
        val error = assertThrows(IllegalArgumentException::class.java) {
            LocalImportPlan.offline("{\"password\":\"secret\"", AppConfig())
        }
        assertFalse(error.message.orEmpty().contains("secret"))
    }
}
