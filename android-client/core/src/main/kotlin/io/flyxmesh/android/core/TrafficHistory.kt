package io.flyxmesh.android.core

import kotlinx.serialization.Serializable
import kotlin.math.abs

@Serializable
data class TrafficSample(val upload: Long, val download: Long, val measuredAt: Long? = null)

/** Totals from a real reading, never reconstructed by integrating the chart. */
data class SessionUsage(val totals: TrafficTotals, val measuredAt: Long, val seconds: Long) {
    val downloadFraction: Float get() {
        val total = totals.downloadedBytes.toDouble() + totals.uploadedBytes.toDouble()
        return if (total == 0.0) 0f else (totals.downloadedBytes / total).toFloat()
    }
}

/** Owned by FlyxState. Holds at most one measurement and is deliberately not serializable. */
class TrafficSession {
    private var start: Long? = null
    private var latest: SessionUsage? = null
    var last: SessionUsage? = null
        private set

    fun running(startedAt: Long?, totals: TrafficTotals, measuredAt: Long?) {
        if (startedAt == null || startedAt <= 0) return
        if (start != startedAt) {
            start = startedAt
            last = null
            latest = null
        }
        if (measuredAt == null || measuredAt < startedAt || totals.uploadedBytes < 0 || totals.downloadedBytes < 0) return
        latest?.let {
            if (measuredAt <= it.measuredAt || totals.uploadedBytes < it.totals.uploadedBytes ||
                totals.downloadedBytes < it.totals.downloadedBytes) return
        }
        latest = SessionUsage(totals, measuredAt, (measuredAt - startedAt) / 1000)
    }

    fun finish() {
        if (start == null) return
        last = latest
        latest = null
        start = null
    }

    fun clear(expected: SessionUsage) {
        if (last === expected) last = null
    }
}

/** One VPN session. Use elapsed time for rates and wall time only to position and label samples. */
class TrafficHistory(private var elapsedAt: Long) {
    private var previous = TrafficTotals()
    var totals = TrafficTotals()
        private set
    var samples: List<TrafficSample> = emptyList()
        private set

    fun record(counters: TrafficTotals?, elapsedNow: Long, wallNow: Long) {
        val elapsed = elapsedNow - elapsedAt
        if (counters == null || elapsed <= 0 || counters.uploadedBytes < 0 || counters.downloadedBytes < 0) {
            // A missed reading is not zero traffic. Keep the time base for the next valid delta.
            samples = emptyList()
            return
        }
        // A core reload can reset one or both counters without ending the VPN session.
        fun delta(value: Long, last: Long) = if (value >= last) value - last else value
        val up = delta(counters.uploadedBytes, previous.uploadedBytes)
        val down = delta(counters.downloadedBytes, previous.downloadedBytes)
        fun add(total: Long, change: Long) = total + change.coerceAtMost(Long.MAX_VALUE - total)
        totals = TrafficTotals(add(totals.uploadedBytes, up), add(totals.downloadedBytes, down))
        previous = counters
        elapsedAt = elapsedNow
        val last = samples.lastOrNull()?.measuredAt
        val continuous = last != null && wallNow - last in 1..5500 && elapsed <= 5500
        fun rate(bytes: Long) = (bytes.toDouble() * 1000.0 / elapsed).toLong()
        val sample = TrafficSample(rate(up), rate(down), wallNow)
        samples = if (continuous) (samples + sample).takeLast(60) else listOf(sample)
    }
}

/** Stable horizontal coordinates for rendering and hit testing, including legacy untimed data. */
class TrafficTimeline(samples: List<TrafficSample>) {
    private val positions: FloatArray

    init {
        val times = samples.mapNotNull { it.measuredAt }
        val timed = times.size == samples.size && times.size >= 2 && times.zipWithNext().all { (a, b) -> a < b }
        positions = FloatArray(samples.size) { index ->
            if (timed) (times[index] - times.first()).toFloat() / (times.last() - times.first())
            else index.toFloat() / samples.lastIndex.coerceAtLeast(1)
        }
    }

    operator fun get(index: Int) = positions[index]
    fun nearest(fraction: Float): Int? = positions.indices.minByOrNull { abs(positions[it] - fraction) }
}
