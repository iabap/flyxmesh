package io.flyxmesh.android.core

import io.flyxmesh.android.core.SubscriptionDirectory.Filter
import io.flyxmesh.android.core.SubscriptionDirectory.Order
import org.junit.Assert.*
import org.junit.Test

class SubscriptionDirectoryTest {
    @Test fun nodeChangesAcceptOneSidedRecordsAndKeepQueryCounts() {
        val added = flyxJson.decodeFromString<SubscriptionNodeChanges>("""{"added":["东京 A"]}""")
        val removed = flyxJson.decodeFromString<SubscriptionNodeChanges>("""{"removed":["东京 B"],"added":null}""")
        assertTrue(added.removed.isEmpty())
        assertTrue(removed.added.isEmpty())
        val changes = NodeChangeDirectory(SubscriptionNodeChanges(listOf("东京 A", "香港", "东京 B"), listOf("东京 b 02", "东京 b 02")))
        val matches = changes.select("B　东 京", NodeChangeDirectory.Filter.REMOVED)
        assertEquals(mapOf(NodeChangeDirectory.Filter.ALL to 3, NodeChangeDirectory.Filter.ADDED to 1,
            NodeChangeDirectory.Filter.REMOVED to 2), matches.counts)
        assertEquals(listOf(3, 4), matches.rows.map { it.id })
        assertEquals(listOf("东京 A", "东京 B"), changes.select("东京", NodeChangeDirectory.Filter.ADDED).rows.map { it.name })
        assertTrue(changes.select("东京 London").rows.isEmpty())
        assertEquals(5, changes.select().rows.size)
        val feed = feeds[0].copy(syncNodeChanges = added, syncSummary = "新增 1 · 移除 0")
        assertNull(feed.syncDetail)
        assertEquals("保存的节点选择：A → B", feed.copy(syncSummary = "新增 1 · 移除 0 · 保存的节点选择：A → B").syncDetail)
        assertEquals("其他说明", feed.copy(syncSummary = "其他说明").syncDetail)
    }

    private val now = 2_000_000_000_000L
    private val feeds = listOf(
        SubscriptionFeed("a", "Delta", "https://edge.example/sensitive?a=secret", "clash",
            SubscriptionMeta(50, 40, 100, 2_000_604_800), syncedAt = 100.0, syncError = "同步失败"),
        SubscriptionFeed("b", "Alpha", kind = "singbox", meta = SubscriptionMeta(totalBytes = 50, expireTime = 0), syncError = " "),
        SubscriptionFeed("c", "Beta", "https://other.test/abc", "flyx",
            SubscriptionMeta(downloadBytes = 2, totalBytes = 0, expireTime = 1_999_999_999), syncedAt = 130.0),
        SubscriptionFeed("d", "Coast", meta = SubscriptionMeta(Long.MAX_VALUE, 1, 1, 253_402_300_800))
    )

    @Test fun overlappingIssuesAndMissingCountersAreHandledExplicitly() {
        val list = SubscriptionDirectory(feeds, "b", filter = Filter.ATTENTION, now = now)
        assertEquals(listOf("a", "c", "d"), list.sources.map { it.id })
        assertFalse(list.showsManual)
        assertEquals(mapOf(Filter.ALL to 4, Filter.ATTENTION to 3, Filter.EXPIRING to 2, Filter.FAILED to 1,
            Filter.LOW to 2, Filter.OFFLINE to 2), list.counts)
        val future = SubscriptionFeed(name = "Future",
            meta = SubscriptionMeta(downloadBytes = 89, totalBytes = 100, expireTime = 2_000_604_801))
        assertNull(SubscriptionDirectory(listOf(future), null, now = now).counts[Filter.ATTENTION])
    }

    @Test fun rankingIsStableAndSearchExcludesCredentialsAndPaths() {
        fun ids(order: Order = Order.STANDARD, text: String = "") =
            SubscriptionDirectory(feeds, "c", text, order = order, now = now).sources.map { it.id }
        assertEquals(listOf("c", "a", "b", "d"), ids())
        assertEquals(listOf("c", "a", "b", "d"), ids(Order.EXPIRY))
        assertEquals(listOf("d", "a", "b", "c"), ids(Order.REMAINING))
        assertEquals(listOf("c", "a", "b", "d"), ids(Order.RECENT))
        assertEquals(listOf("b", "c", "d", "a"), ids(Order.NAME))
        assertEquals(listOf("a"), ids(text = "edge.EXAMPLE　DElta YAML"))
        assertEquals(listOf("b"), ids(text = "离线 sing-box"))
        assertTrue(ids(text = "sensitive").isEmpty())
        assertTrue(ids(text = "secret").isEmpty())
        assertTrue(SubscriptionDirectory(feeds, null, query = "手动 节点").showsManual)
    }

    @Test fun signedRequestsKeepPathAndQueryOrderAndUseFirstFormat() {
        val saved = listOf(SubscriptionFeed("signed", "Signed", "https://origin.test/sub?a=1&b=2", "clash"))
        fun match(suffix: String) = SubscriptionPreview.from("https://origin.test/$suffix", null, saved)?.existingID
        assertEquals("signed", match("sub?a=1&b=2#fragment"))
        assertNull(match("sub?b=2&a=1"))
        assertNull(match("x/../sub?a=1&b=2"))
        assertNull(match("x/%2E%2E/sub?a=1&b=2"))
        assertTrue(isFlyx(subscriptionURI("https://origin.test/sub?format=pxlocal&format=clash")))
        assertFalse(isFlyx(subscriptionURI("https://origin.test/sub?format=clash&format=pxlocal")))
        for (space in listOf("\u00a0", "\u0085", "\u3000")) {
            assertNull(SubscriptionPreview.from("https://origin.test/bad" + space + "url", null, saved))
        }
    }

    @Test fun previewOmitsSecretsAndFindsEquivalentMultiFormatLinks() {
        val links = listOf(SubscriptionFeed("saved", "Home", "https://provider.test/open_api/sub/PRIVATE?format=pxlocal&token=a%2Bb"))
        val value = SubscriptionPreview.from(" HTTPS://provider.test/open_api/sub/PRIVATE?token=a%2Bb&format=clash#fragment ", null, links)
        assertEquals(SubscriptionPreview("provider.test", true, "saved"), value)
        assertFalse(value.toString().contains("PRIVATE"))
        assertEquals(SubscriptionPreview("[::1]:8080", false, null),
            SubscriptionPreview.from("http://[::1]:8080/v1?key=secret", null, links))
        for (text in listOf("https://user:pass@example.test/path", "https://host:0/", "ftp://example.test", "bad")) {
            assertNull(SubscriptionPreview.from(text, null, links))
        }
    }
}
