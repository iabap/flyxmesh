package io.flyxmesh.android.core

import kotlinx.serialization.encodeToString
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SubscriptionDocumentsTest {
    @get:Rule val folder = TemporaryFolder()
    private val feed = SubscriptionFeed("test-source", "Test", url = "https://subscriptions.example/path")
    private val clash = SubscriptionFormat.CLASH
    private val share = SubscriptionFormat.BASE64
    private fun bundle(vararg bodies: Pair<SubscriptionFormat, String>) =
        SubscriptionImport(feed, emptyList(), mapOf(*bodies))

    @Test fun configAndBodiesUseTheSameRevision() {
        val docs = SubscriptionDocuments(folder.root)
        val legacy = docs.file(feed, clash)
        legacy.parentFile!!.mkdirs()
        legacy.writeText("legacy")
        val initial = AppConfig(activeFeedID = feed.id, feeds = listOf(feed))
        val committed = docs.publish(bundle(clash to "one", share to "backup")) { it.apply(initial) }
        val reloaded = flyxJson.decodeFromString<AppConfig>(flyxJson.encodeToString(committed))
        val old = reloaded.activeFeed!!
        assertNotNull(old.bodyRevision)
        assertEquals("one", docs.file(old, clash).readText())
        assertFalse(legacy.exists())
        val partial = bundle(clash to "incomplete").copy(formatErrors = mapOf(share to "lost"))
        assertNotNull(partial.refreshFailure(committed) { docs.contains(old, it) })
        val latest = docs.publish(bundle(clash to "two")) { it.apply(reloaded) }
        val next = latest.activeFeed!!
        assertNotEquals(old.bodyRevision, next.bodyRevision)
        assertEquals("two", docs.file(next, clash).readText())
        assertFalse(docs.contains(old, clash))
        assertFalse(docs.contains(next, share))
        assertFalse(latest.canSync(old))
        assertThrows(IllegalArgumentException::class.java) { docs.file(next.copy(bodyRevision = "../other"), clash) }
        assertThrows(IllegalArgumentException::class.java) { docs.file(feed.copy(id = "../other"), clash) }
    }

    @Test fun failedConfigOrOversizedVariantCannotReplaceTheLastDownload() {
        val docs = SubscriptionDocuments(folder.root)
        val committed = docs.publish(bundle(clash to "old")) { it.apply(AppConfig()) }
        val old = committed.activeFeed!!
        assertThrows(IllegalStateException::class.java) {
            docs.publish(bundle(clash to "new")) {
                assertEquals("old", docs.file(old, clash).readText())
                assertEquals("new", docs.file(it.feed, clash).readText())
                error("config write failed")
            }
        }
        assertThrows(IllegalStateException::class.java) { docs.publish(bundle(clash to "ignored")) { committed } }
        val format = SubscriptionFormat.PXLOCAL
        assertThrows(IllegalArgumentException::class.java) {
            docs.publish(bundle(clash to "new", format to "x".repeat(format.limit + 1))) { error("not reached") }
        }
        assertEquals("old", docs.file(old, clash).readText())
        assertEquals(1, docs.file(old, clash).parentFile!!.parentFile!!.listFiles()!!.size)
    }
}
