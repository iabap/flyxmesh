package io.flyxmesh.android.core

// Resolve once on opening. Changes in live delays must not move a row under the user's finger.
class QuickNodeSelection(
    val source: AppConfig, val currentID: String?, favorites: Set<String>, delays: Map<String, Result<Int>>
) {
    private val groups = if (source.mode == RoutingMode.RULE) source.activeGroups else emptyList()
    val group = primaryGroupIn(groups, source.activeFeed)
    val nodes: List<ProxyProfile>

    init {
        val eligible = when {
            source.mode == RoutingMode.DIRECT -> emptyList()
            group == null -> if (groups.isEmpty()) source.activeProfiles else emptyList()
            group.type != GroupKind.SELECTOR -> emptyList()
            else -> {
                val byName = source.nodesByName
                val used = groups.mapTo(hashSetOf()) { it.name }.apply { addAll(NodeExclusions.builtins) }
                group.members.mapNotNull { if (used.add(it)) byName[it] else null }
            }
        }
        nodes = eligible.map { node ->
            val rank = when {
                node.id == currentID -> 0
                favorites.isNotEmpty() && node.favoriteKey(source.engine) in favorites -> 1
                else -> 2
            }
            val score = delays[node.id]?.let { it.getOrNull() ?: Int.MAX_VALUE } ?: (Int.MAX_VALUE - 1)
            Triple(node, rank, score)
        }.sortedWith(compareBy({ it.second }, { it.third })).map { it.first }
    }

    val canChoose get() = nodes.any { it.id != currentID }

    fun matching(text: String): List<ProxyProfile> {
        if (text.isBlank()) return nodes
        val search = NodeSearch(text)
        val index = source.nodeSearchIndex
        return nodes.filter { search.matches(index, it) }
    }

    fun allows(node: ProxyProfile, config: AppConfig): Boolean {
        if (config.activeFeedID != source.activeFeedID || config.engine != source.engine || config.mode != source.mode ||
            node !in nodes || config.activeProfiles != source.activeProfiles ||
            (config.mode == RoutingMode.RULE && config.primaryGroup != group)) return false
        return if (group == null) node in config.activeProfiles
        else config.activeProfiles.firstOrNull { it.name == node.name } == node
    }
}
