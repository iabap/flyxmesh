package io.flyxmesh.android.core

/** The row already shows both counts. Preserve any change to the saved selection. */
val SubscriptionFeed.syncDetail: String?
    get() {
        val changes = syncNodeChanges ?: return syncSummary
        val counts = "新增 ${changes.added.size} · 移除 ${changes.removed.size}"
        return syncSummary?.takeUnless { it == counts }?.removePrefix("$counts · ")
    }

/** Display-name changes at the last successful sync, across all formats in one feed. */
class NodeChangeDirectory(changes: SubscriptionNodeChanges) {
    enum class Filter(val title: String) { ALL("全部"), ADDED("新增"), REMOVED("移除") }

    class Row(val id: Int, val name: String, val kind: Filter) {
        internal val text = name.lowercase()
    }

    class Selection(val rows: List<Row>, val counts: Map<Filter, Int>)

    val rows = buildList {
        changes.added.forEach { add(Row(size, it, Filter.ADDED)) }
        changes.removed.forEach { add(Row(size, it, Filter.REMOVED)) }
    }

    fun select(query: String = "", filter: Filter = Filter.ALL): Selection {
        val terms = query.lowercase().split(Regex("[\\s\\p{Z}]+")).filter(String::isNotEmpty)
        val counts = mutableMapOf<Filter, Int>()
        val matches = rows.filter { row ->
            if (!terms.all(row.text::contains)) return@filter false
            counts[Filter.ALL] = (counts[Filter.ALL] ?: 0) + 1
            counts[row.kind] = (counts[row.kind] ?: 0) + 1
            filter == Filter.ALL || filter == row.kind
        }
        return Selection(matches, counts)
    }
}
