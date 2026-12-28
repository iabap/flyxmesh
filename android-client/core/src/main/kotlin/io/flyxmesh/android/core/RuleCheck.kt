package io.flyxmesh.android.core

/** Checks the saved custom rule order with one hostname or literal IP. Never resolves a hostname. */
class RuleCheck(input: String, rules: List<CustomRule>) {
    data class Hit(val index: Int, val rule: CustomRule)

    val host: String
    val local: Boolean
    val matches: List<Hit>
    val firstEnabled get() = matches.firstOrNull { it.rule.enabled }

    init {
        val invalid = "请输入单个域名、IP 或不含账号密码的 HTTP(S) 网址。"
        val raw = input.trim()
        val value = if ("://" in raw) {
            runCatching { subscriptionURI(raw).host }.getOrNull() ?: throw IllegalArgumentException(invalid)
        } else raw
        host = canonicalHost(value)
        val literal = literalAddress(host)
        if ('[' in value || ']' in value) require(value.lowercase() == "[$host]" && ':' in host && literal != null) { invalid }
        require(!value.endsWith("..") && validHost(host) && (literal != null || !host.all { it.isDigit() || it == '.' })) { invalid }
        local = RuleEngine.isLocal(host)
        val addresses = listOfNotNull(literal)
        matches = rules.mapIndexedNotNull { index, entry ->
            val rule = runCatching { entry.normalized() }.getOrNull() ?: return@mapIndexedNotNull null
            val prefix = if (rule.type == RuleType.IP_CIDR) IPPrefix.parse(rule.value) else null
            if (RuleEngine.matches(rule.type, rule.value, prefix, host, literal, addresses)) Hit(index, rule) else null
        }
    }
}
