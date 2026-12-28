package io.flyxmesh.android.core

/** An index over one rule list. Search never changes the underlying priority. */
class RuleDirectory(custom: List<CustomRule>, subscription: List<FeedRule>? = null, disabled: Set<String> = emptySet()) {
    enum class Filter(val title: String) {
        ALL("全部"), PROXY("代理"), DIRECT("直连"), REJECT("拒绝"), DISABLED("已停用"), OVERRIDDEN("已覆写")
    }

    class Row(
        val id: String, val index: Int, val rule: FeedRule, val enabled: Boolean, val overriddenBy: Int?,
        val editableOverride: CustomRule? = null
    ) {
        internal val action = when (rule.action) {
            RuleAction.PROXY -> Filter.PROXY
            RuleAction.DIRECT -> Filter.DIRECT
            RuleAction.REJECT -> Filter.REJECT
        }
        internal val searchText = listOfNotNull(rule.type.label, rule.type.displayName, rule.value, rule.action.name,
            action.title, rule.target).joinToString(" ").lowercase()
    }

    class Selection(val rows: List<Row>, val counts: Map<Filter, Int>)

    val rows: List<Row> = buildList {
        val firstEnabled = mutableMapOf<String, Int>()
        val firstCustom = mutableMapOf<String, Int>()
        custom.forEachIndexed { index, rule ->
            val key = matchKey(rule.type, rule.value)
            if (subscription == null) {
                val entry = FeedRule(rule.type, rule.value, rule.action, rule.target)
                add(Row(rule.id, index, entry, rule.enabled, if (rule.enabled) firstEnabled[key] else null))
            }
            if (key != null) {
                firstCustom.putIfAbsent(key, index)
                if (rule.enabled) firstEnabled.putIfAbsent(key, index)
            }
        }
        subscription?.forEachIndexed { index, rule ->
            val key = matchKey(rule.type, rule.value)
            val match = firstEnabled[key] ?: firstCustom[key]
            add(Row("feed.$index", index, rule, key !in disabled, firstEnabled[key], match?.let(custom::get)))
        }
    }

    fun select(query: String = "", filter: Filter = Filter.ALL, exact: ConnectionRule? = null): Selection {
        val words = query.lowercase().split(Regex("[\\s\\p{Z}]+")).filter(String::isNotEmpty)
        val counts = mutableMapOf<Filter, Int>()
        fun count(key: Filter) { counts[key] = (counts[key] ?: 0) + 1 }
        val result = rows.filter { row ->
            if (exact != null) {
                if (!exact.matches(row.rule.type, row.rule.value)) return@filter false
            } else if (!words.all { it in row.searchText }) return@filter false
            count(Filter.ALL)
            count(row.action)
            if (!row.enabled) count(Filter.DISABLED)
            if (row.overriddenBy != null) count(Filter.OVERRIDDEN)
            filter == Filter.ALL || filter == row.action || (filter == Filter.DISABLED && !row.enabled) ||
                (filter == Filter.OVERRIDDEN && row.overriddenBy != null)
        }
        return Selection(result, counts)
    }
}

// Keep a malformed legacy entry editable, without treating it as an active match.
private fun matchKey(type: RuleType, value: String) = runCatching { ruleSignature(type, value) }.getOrNull()

/** Index the other enabled rules once per edit, not on every keystroke. */
class RulePlacement(rules: List<CustomRule>, editingID: String) {
    val index = if (editingID.isBlank()) rules.size else rules.indexOfFirst { it.id == editingID }
    private val first = mutableMapOf<String, Int>()

    init {
        rules.forEachIndexed { i, rule ->
            if (rule.enabled && i != index) matchKey(rule.type, rule.value)?.let { first.putIfAbsent(it, i) }
        }
    }

    fun equivalent(type: RuleType, value: String): Int? = matchKey(type, value)?.let(first::get)

    companion object {
        fun apply(rules: List<CustomRule>, draft: CustomRule, pin: Boolean): List<CustomRule> {
            val saved = draft.normalized()
            val index = if (saved.id.isBlank()) rules.size else rules.indexOfFirst { it.id == saved.id }
            require(index >= 0) { "原规则已删除，请重新选择" }
            return rules.toMutableList().apply {
                if (index < size) removeAt(index)
                add(if (pin) 0 else index, if (saved.id.isBlank()) saved.copy(id = ProxyProfile.newID()) else saved)
            }
        }
    }
}

val RuleType.displayName: String get() = when (this) {
    RuleType.DOMAIN_SUFFIX -> "域名后缀"
    RuleType.DOMAIN -> "完整域名"
    RuleType.DOMAIN_KEYWORD -> "域名关键词"
    RuleType.IP_CIDR -> "IP 网段"
    RuleType.PROCESS_NAME -> "进程名"
}
