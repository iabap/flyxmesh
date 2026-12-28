package io.flyxmesh.android.core

import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.Executors

class FailoverPlanTest {
    private val pool = Executors.newFixedThreadPool(3)
    private val primary = ProxyProfile("main", "当前", "edge.test", 443, feed = "a")
    private val fast = primary.copy(id = "fast", name = "备用一")
    private val slow = primary.copy(id = "slow", name = "备用二")
    private val feed = SubscriptionFeed(id = "a", name = "A")
    private val source = AppConfig(active = primary.id, activeFeedID = feed.id, autoFailover = true,
        profiles = listOf(primary, slow, fast), feeds = listOf(feed))

    @After fun stop() { pool.shutdownNow() }

    @Test fun disabledDirectAutomaticAndSingleNodeDoNotProbe() {
        val group = PolicyGroup("选择", GroupKind.SELECTOR, members = listOf(primary.name, fast.name))
        val grouped = source.copy(engine = ProxyEngine.MIHOMO, feeds = listOf(feed.copy(kind = "clash", groups = listOf(group))))
        val single = source.copy(profiles = listOf(primary, fast.copy(feed = "b"), slow.copy(protocolName = "vless")))
        for (config in listOf(source.copy(autoFailover = false), source.copy(mode = RoutingMode.DIRECT),
                source.copy(delayTestURL = "https://127.0.0.1:8000/private"), grouped, single)) {
            val plan = FailoverPlan(config)
            assertFalse(plan.enabled)
            assertNull(plan.select(pool, { true }) { fail("unexpected probe"); 1 })
        }
        assertTrue(FailoverPlan(grouped).description.contains("策略组"))
        assertTrue(FailoverPlan(single).description.contains("备用节点"))
    }

    @Test fun filteredForeignAndDuplicateNodesNeverEnterTheEightCandidates() {
        val candidates = (1..16).map { primary.copy(id = "n$it", name = "线路 $it") }
        val config = source.copy(profiles = listOf(primary, slow, fast.copy(feed = "b"), candidates[0]) + candidates,
            feeds = listOf(feed.copy(excludeKeywords = listOf(slow.name))))
        assertEquals(candidates.take(8), FailoverPlan(config).candidates)
    }

    @Test fun retryRecoveryAndStaleRunsNeverTouchTheBackups() {
        val plan = FailoverPlan(source)
        var calls = 0
        val result = plan.select(pool, { true }) {
            assertEquals(primary, it)
            if (++calls == 1) throw IllegalStateException("transient failure")
            12
        }
        assertNull(result)
        assertEquals(2, calls)
        calls = 0
        assertNull(plan.select(pool, { calls == 0 }) { calls++; null })
        assertEquals(1, calls)
    }

    @Test fun selectsFastestPositiveMeasurementAndRejectsAnInterveningEdit() {
        val plan = FailoverPlan(source)
        val calls = ConcurrentLinkedQueue<String>()
        val winner = plan.select(pool, { true }) {
            calls.add(it.id)
            when (it) { fast -> 14; slow -> 65; else -> 0 }
        }
        assertEquals(fast, winner)
        assertEquals(listOf(primary.id, primary.id), calls.take(2))
        assertEquals(4, calls.size)
        assertEquals(fast.id, plan.updateIfCurrent(source, fast)?.active)
        assertNull(plan.updateIfCurrent(source.copy(active = slow.id), fast))
        assertNull(plan.updateIfCurrent(source.copy(autoFailover = false).copy(autoFailover = true), fast))
        assertNull(plan.updateIfCurrent(source, primary))
        assertNull(plan.select(pool, { true }) { if (it == fast) -1 else null })
    }
}
