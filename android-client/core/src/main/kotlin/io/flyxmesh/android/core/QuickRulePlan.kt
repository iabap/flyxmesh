package io.flyxmesh.android.core

/** A preview and its write share one rule snapshot. A new connection never widens an IP into a network. */
class QuickRulePlan(host: String, includeSubdomains: Boolean, private val rules: List<CustomRule>) {
    val type: RuleType
    val value: String
    private val index: Int
    val existing: CustomRule?
    val overriddenCount: Int

    init {
        val canonical = canonicalHost(host)
        require(validHost(canonical)) { "无法为此地址创建规则" }
        type = when {
            literalAddress(canonical) != null -> RuleType.IP_CIDR
            includeSubdomains -> RuleType.DOMAIN_SUFFIX
            else -> RuleType.DOMAIN
        }
        value = normalizeRule(type, canonical)
        val matches = rules.indices.filter { i ->
            val rule = rules[i]
            rule.type == type && (rule.value == value || runCatching { rule.normalized().value }.getOrNull() == value)
        }
        // Prefer the effective entry; preserve other entries, including disabled alternatives.
        index = matches.firstOrNull { rules[it].enabled } ?: matches.firstOrNull() ?: -1
        existing = rules.getOrNull(index)
        overriddenCount = if (type == RuleType.DOMAIN_SUFFIX) rules.count {
            it.enabled && it.type in listOf(RuleType.DOMAIN, RuleType.DOMAIN_SUFFIX) &&
                ((it.type == RuleType.DOMAIN && it.value == value) || it.value.endsWith("." + value))
        } else 0
    }

    fun unchanged(action: RuleAction): Boolean = index == 0 && existing?.enabled == true && existing.action == action

    fun applying(current: List<CustomRule>, action: RuleAction): List<CustomRule> {
        require(current == rules) { "规则列表已更新，请重新确认。" }
        if (unchanged(action)) return current
        val first = CustomRule(id = existing?.id?.takeIf(String::isNotBlank) ?: ProxyProfile.newID(),
            type = type, value = value, action = action, enabled = true,
            target = existing?.target?.takeIf { existing.action == RuleAction.PROXY && action == RuleAction.PROXY })
        return listOf(first) + current.filterIndexed { i, _ -> i != index }
    }
}
