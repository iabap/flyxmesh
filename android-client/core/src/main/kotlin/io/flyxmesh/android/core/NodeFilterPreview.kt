package io.flyxmesh.android.core

/** Compare the saved and draft filters using the same rules as the active configuration. */
class NodeFilterPreview(config: AppConfig, feedID: String, input: List<String>) {
    val keywords = NodeExclusions.normalize(input)
    val total: Int
    val hidden: Int
    val restored: Int
    val hiddenExamples: List<String>
    val restoredExamples: List<String>
    val selected: String?
    val blocked: String?

    init {
        val feed = requireNotNull(config.feeds.find { it.id == feedID }) { "订阅已移除，请重新选择" }
        val draft = feed.copy(excludeKeywords = keywords)
        val excluded = config.excludedNodeNames(draft)
        val returning = config.excludedNodeNames(feed) - excluded
        val groups = (feed.groups + feed.clashGroups.orEmpty()).mapTo(hashSetOf()) { it.name }
        total = config.profiles.asSequence().filter { it.feed == feedID }.map { it.name }.distinct()
            .count { it !in groups && it.uppercase() !in NodeExclusions.builtins }
        hidden = excluded.size
        restored = returning.size
        hiddenExamples = excluded.sorted().take(5)
        restoredExamples = returning.sorted().take(5)
        selected = if (feedID == config.activeFeedID) config.displayedNode()?.takeIf(excluded::contains) else null
        blocked = try {
            config.validateRelayFilters(draft, excluded)
            null
        } catch (error: IllegalArgumentException) {
            error.localizedMessage ?: "请检查中转节点"
        }
    }
}
