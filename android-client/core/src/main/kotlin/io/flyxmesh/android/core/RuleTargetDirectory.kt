package io.flyxmesh.android.core

/** Targets resolve by name, with groups taking precedence over identically named nodes. */
class RuleTargetDirectory(config: AppConfig, favoriteKeys: Set<String> = emptySet()) {
    enum class Filter(val title: String) { ALL("全部"), FAVORITES("收藏"), GROUPS("策略组"), NODES("节点") }

    class Entry internal constructor(
        val name: String,
        val group: Boolean,
        val favorite: Boolean,
        val detail: String,
        internal val fields: List<String>
    )

    class Selection(val entries: List<Entry>, val counts: Map<Filter, Int>)

    val source = config.engine.title + " · " + (config.activeFeed?.name ?: "手动节点")
    private val names = hashSetOf<String>()
    private val entries = buildList {
        val parents = mutableMapOf<String, MutableList<String>>()
        fun eligible(name: String) = name.isNotBlank() && name.none { it.isISOControl() } && names.add(name)
        val nodes = config.activeProfiles
        for (group in supportedGroups(config.activeGroups, nodes)) {
            if (!eligible(group.name)) continue
            val type = if (group.type == GroupKind.SELECTOR) "手动选择" else group.type.title
            val key = group.name.lowercase()
            group.members.toSet().forEach { parents.getOrPut(it) { mutableListOf() } += key }
            add(Entry(group.name, true, false, "$type · ${group.members.size} 个成员", listOf(key, type, "策略组")))
        }
        val starred = if (favoriteKeys.isEmpty()) emptySet() else nodes.asSequence()
            .filter { it.favoriteKey(config.engine) in favoriteKeys }.mapTo(hashSetOf()) { it.name }
        for (node in nodes) {
            if (!eligible(node.name)) continue
            val protocol = node.protocolName.ifBlank { "https" }.uppercase()
            val memberships = parents[node.name].orEmpty()
            val detail = if (memberships.isEmpty()) protocol else "$protocol · ${memberships.size} 个策略组"
            add(Entry(node.name, false, node.name in starred, detail, listOf(node.name.lowercase(), protocol.lowercase(), "节点") + memberships))
        }
    }

    val filters = buildList {
        add(Filter.ALL)
        if (entries.any { it.favorite }) add(Filter.FAVORITES)
        if (entries.any { it.group }) { add(Filter.GROUPS); add(Filter.NODES) }
    }

    operator fun contains(name: String) = name in names

    fun select(query: String = "", filter: Filter = Filter.ALL, preferred: String? = null): Selection {
        val terms = query.lowercase().split(Regex("""[\s\p{Z}]+""")).filter(String::isNotEmpty)
        val counts = Filter.entries.associateWith { 0 }.toMutableMap()
        val matches = entries.filterTo(mutableListOf()) { entry ->
            if (!terms.all { term -> entry.fields.any { term in it } }) return@filterTo false
            val kind = if (entry.group) Filter.GROUPS else Filter.NODES
            counts[Filter.ALL] = counts.getValue(Filter.ALL) + 1
            counts[kind] = counts.getValue(kind) + 1
            if (entry.favorite) counts[Filter.FAVORITES] = counts.getValue(Filter.FAVORITES) + 1
            filter == Filter.ALL || filter == kind || (filter == Filter.FAVORITES && entry.favorite)
        }
        if (preferred != null) {
            val index = matches.indexOfFirst { it.name == preferred }
            if (index > 0) matches.add(0, matches.removeAt(index))
        }
        return Selection(matches, counts)
    }
}
