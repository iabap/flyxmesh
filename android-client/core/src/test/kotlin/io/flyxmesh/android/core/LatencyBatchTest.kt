package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test
import java.net.SocketTimeoutException

class LatencyBatchTest {
    @Test fun resumeOnlyPendingThenRetryOnlyUnhealthy() {
        val batch = LatencyBatch(listOf("a", "b", "c", "a", "d", "e"))
        batch.record("a", Result.success(21))
        batch.record("d", Result.failure(SocketTimeoutException()))
        batch.record("b", Result.failure(Exception("connect failed")))
        batch.record("other", Result.success(31))
        assertEquals(LatencyBatch.Summary(5, 3, 1, 1), batch.summary)
        assertEquals(1, batch.summary.available)
        assertEquals(listOf("c", "e"), batch.nextIDs)
        batch.restart(batch.nextIDs)
        batch.record("e", Result.success(18))
        batch.record("c", Result.success(41))
        assertEquals(listOf("b", "d"), batch.nextIDs)
        batch.restart(batch.nextIDs)
        assertEquals(LatencyBatch.Summary(5, 3, 0, 0), batch.summary)
        batch.record("d", Result.success(42))
        assertEquals(listOf("b"), batch.nextIDs)
        batch.record("b", Result.success(50))
        batch.record("b", Result.success(51))
        assertEquals(5, batch.summary.available)
        assertEquals(0, batch.summary.retryCount)
        assertTrue(batch.nextIDs.isEmpty())
        batch.record("b", Result.failure(SocketTimeoutException()))
        assertEquals(4, batch.summary.available)
        assertEquals(listOf("b"), batch.nextIDs)
    }

    @Test fun unrelatedChangesDoNotInvalidateTheTestedSource() {
        val manual = ProxyProfile("a", host = "host.test", port = 443)
        val other = manual.copy(feed = "news", id = "b")
        val config = AppConfig(active = "a", profiles = listOf(manual, other), feeds = listOf(SubscriptionFeed("news", "News")))
        assertTrue(config.sameProbeSource(config.copy(profiles = listOf(manual, other.copy(name = "new")))))
        assertFalse(config.sameProbeSource(config.copy(profiles = listOf(manual.copy(port = 8443), other))))
        assertFalse(config.sameProbeSource(config.copy(engine = ProxyEngine.MIHOMO)))
        assertFalse(config.sameProbeSource(config.activateFeed("news")))
    }
}
