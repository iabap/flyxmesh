package io.flyxmesh.android.core

/** Retain IDs and outcomes only. The original order is independent of the visible filters. */
class LatencyBatch(ids: List<String>) {
    data class Summary(val total: Int, val completed: Int, val timeout: Int, val failed: Int) {
        val remaining get() = total - completed
        val available get() = completed - timeout - failed
        val retryCount get() = if (remaining > 0) remaining else timeout + failed
    }

    private val states = ids.associateWithTo(LinkedHashMap()) { NodeFilter.IDLE }
    private val counts = IntArray(NodeFilter.entries.size).apply { this[NodeFilter.IDLE.ordinal] = states.size }

    val summary get() = Summary(states.size, states.size - counts[NodeFilter.IDLE.ordinal],
        counts[NodeFilter.TIMEOUT.ordinal], counts[NodeFilter.FAILED.ordinal])

    val nextIDs: List<String> get() {
        val pending = summary.remaining > 0
        return states.keys.filter { if (pending) states[it] == NodeFilter.IDLE else states[it] != NodeFilter.OK }
    }

    fun restart(ids: Collection<String>) = ids.forEach { update(it, NodeFilter.IDLE) }

    fun record(id: String, result: Result<Int>) = update(id, NodeFilter.status(result))

    private fun update(id: String, next: NodeFilter) {
        val current = states[id] ?: return
        if (current == next) return
        counts[current.ordinal]--
        counts[next.ordinal]++
        states[id] = next
    }
}
