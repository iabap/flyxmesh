package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class TrafficHistoryTest {
    @Test fun lastUsageRequiresAnObservedSessionAndSurvivesAFailedAttempt() {
        val session = TrafficSession()
        session.finish()
        session.running(1000, TrafficTotals(), null)
        session.finish()
        assertNull(session.last)
        session.running(5000, TrafficTotals(), 5600)
        session.finish()
        assertEquals(SessionUsage(TrafficTotals(), 5600, 0), session.last)
        val idle = session.last!!
        assertEquals(0f, idle.downloadFraction)
        session.finish()
        assertSame(idle, session.last)
        session.running(6500, TrafficTotals(), null)
        assertNull(session.last)
        session.running(6500, TrafficTotals(25, 75), 9450)
        session.running(6500, TrafficTotals(30, 85), null)
        session.running(6500, TrafficTotals(40, 120), 9150)
        session.running(6500, TrafficTotals(24, 74), 10000)
        session.finish()
        session.clear(idle)
        assertEquals(SessionUsage(TrafficTotals(25, 75), 9450, 2), session.last)
        assertEquals(.75f, session.last!!.downloadFraction)
        session.clear(session.last!!)
        session.finish()
        assertNull(session.last)
    }

    @Test fun restartingWithoutAnIntermediateStopCannotMixStats() {
        val session = TrafficSession()
        session.running(1000, TrafficTotals(100, 200), 2000)
        session.running(3000, TrafficTotals(100, 200), 2000)
        session.running(3000, TrafficTotals(-1, 0), 4000)
        session.finish()
        assertNull(session.last)
        session.running(5000, TrafficTotals(Long.MAX_VALUE, Long.MAX_VALUE), 7000)
        session.finish()
        assertEquals(.5f, session.last!!.downloadFraction)
    }

    @Test fun missedSampleDoesNotProduceAZeroOrATrafficSpike() {
        val trace = TrafficHistory(20)
        trace.record(TrafficTotals(200, 400), 1020, 1000)
        val held = trace.samples
        trace.record(null, 2020, 2000)
        assertTrue(trace.samples.isEmpty())
        trace.record(TrafficTotals(600, 1400), 3020, 3000)
        assertEquals(TrafficSample(200, 500, 3000), trace.samples.single())
        assertEquals(TrafficSample(200, 400, 1000), held.single())
        trace.record(TrafficTotals(100, 1500), 4020, 4000)
        assertEquals(TrafficTotals(700, 1500), trace.totals)
        assertEquals(TrafficSample(100, 100, 4000), trace.samples.last())
    }

    @Test fun discontinuitiesStartANewWindowAndCountersRemainBounded() {
        val history = TrafficHistory(0)
        for (i in 1L..100) history.record(TrafficTotals(i, i), i * 1000, i * 1000)
        assertEquals(60, history.samples.size)
        history.record(TrafficTotals(200, 200), 101000, 100000)
        assertEquals(1, history.samples.size)
        history.record(TrafficTotals(300, 300), 108000, 107000)
        assertEquals(1, history.samples.size)
        history.record(TrafficTotals(0, 0), 109000, 99000)
        assertEquals(1, history.samples.size)
        history.record(TrafficTotals(Long.MAX_VALUE, 0), 110000, 100000)
        assertEquals(Long.MAX_VALUE, history.totals.uploadedBytes)
        assertEquals(Long.MAX_VALUE, history.samples.last().upload)
    }

    @Test fun irregularReadingsUseTheSameTimeScaleForDrawingAndSelection() {
        val points = listOf(500L, 1500L, 5500L).map { TrafficSample(0, 100, it) }
        val scale = TrafficTimeline(points)
        assertEquals(.2f, scale[1], .001f)
        assertEquals(0, scale.nearest(-.1f))
        assertEquals(1, scale.nearest(.55f))
        assertEquals(2, scale.nearest(1.5f))
        assertNull(TrafficTimeline(emptyList()).nearest(1f))
        assertEquals(.5f, TrafficTimeline(points.map { it.copy(measuredAt = null) })[1], .001f)
    }
}
