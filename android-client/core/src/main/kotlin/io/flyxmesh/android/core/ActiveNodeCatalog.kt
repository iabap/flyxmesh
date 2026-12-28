package io.flyxmesh.android.core

/**
 * Lazy derived data for one immutable snapshot of nodes and group definitions.
 * Choices, routing mode and runtime state belong to AppConfig, never to this index.
 */
internal class ActiveNodeCatalog(
    private val engine: ProxyEngine,
    private val profiles: List<ProxyProfile>,
    private val activeFeedID: String?,
    private val activeFeed: SubscriptionFeed?
) {
    val sourceNodes by lazy { profiles.filter { it.feed == activeFeedID.orEmpty() } }
    val activeProfiles by lazy { selectProfiles(engine) }
    val nodeLabels by lazy { NodeLabels(activeProfiles) }
    val nodeSearchIndex by lazy { NodeSearchIndex(activeProfiles, nodeLabels) }
    val nodesByID: Map<String, ProxyProfile> by lazy {
        buildMap { for (node in activeProfiles) if (node.id !in this) put(node.id, node) }
    }
    val nodesByName: Map<String, ProxyProfile> by lazy {
        buildMap { for (node in activeProfiles) if (node.name !in this) put(node.name, node) }
    }
    val activeGroups by lazy { selectGroups(engine) }
    val hasRelayNodes by lazy { activeProfiles.any { !it.standalone } }
    val primaryGroup by lazy { primaryGroupIn(activeGroups, activeFeed) }
    val groupsByName by lazy { activeGroups.associateBy { it.name } }
    val activeExcludedNames by lazy { activeFeed?.let(::excludedNodeNames).orEmpty() }

    fun excludedNodeNames(feed: SubscriptionFeed): Set<String> {
        val matchers = feed.excludeKeywords.map(String::trim).filter(String::isNotEmpty)
            .mapNotNull { runCatching { NodeExclusions.matcher(it) }.getOrNull() }
        if (matchers.isEmpty()) return emptySet()
        val protected = (feed.groups + feed.clashGroups.orEmpty()).mapTo(mutableSetOf()) { it.name }
        return profiles.asSequence().filter { it.feed == feed.id }.map { it.name }.distinct()
            .filter { name -> name !in protected && name.uppercase() !in NodeExclusions.builtins && matchers.any { it(name) } }
            .toSet()
    }

    fun profilesFor(engine: ProxyEngine) = if (engine == this.engine) activeProfiles else selectProfiles(engine)
    fun groupsFor(engine: ProxyEngine) = if (engine == this.engine) activeGroups else selectGroups(engine)

    private fun selectProfiles(engine: ProxyEngine): List<ProxyProfile> {
        val candidates = sourceNodes.filter { it.name !in activeExcludedNames && it.compatible(engine) }
        if (activeFeedID == null) return candidates
        fun rank(profile: ProxyProfile) = engine.sources.indexOf(profile.source).let { if (it < 0) engine.sources.size else it }
        val best = candidates.minOfOrNull(::rank)
        return candidates.filter { rank(it) == best }
    }

    private fun selectGroups(engine: ProxyEngine): List<PolicyGroup> {
        val feed = activeFeed ?: return emptyList()
        val groups = when (engine) {
            ProxyEngine.HTTPS -> emptyList()
            ProxyEngine.MIHOMO -> feed.clashGroups ?: feed.groups.takeIf { feed.kind in setOf("clash", "singbox") }.orEmpty()
            ProxyEngine.SINGBOX -> if (feed.kind == "flyx" && sourceNodes.none { it.source == "singbox" }) {
                feed.clashGroups ?: feed.groups
            } else feed.groups
            ProxyEngine.XRAY -> feed.clashGroups ?: feed.groups
        }
        if (activeExcludedNames.isEmpty()) return groups
        val available = profilesFor(engine).map { it.name }.toSet() + groups.map { it.name } + NodeExclusions.builtins
        return groups.map { group ->
            val members = group.members.filterNot { it in activeExcludedNames }
            if (members.size == group.members.size) group else {
                val remaining = members.filter { it in available }.ifEmpty { listOf("DIRECT") }
                group.copy(members = remaining, current = group.current?.takeIf { it in remaining })
            }
        }
    }
}
