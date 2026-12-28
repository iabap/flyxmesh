package io.flyxmesh.android.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.SerialName
import java.net.InetAddress
import java.net.URI

@Serializable
enum class RuleType(val label: String) {
    @SerialName("domain_suffix") DOMAIN_SUFFIX("DOMAIN-SUFFIX"),
    @SerialName("domain") DOMAIN("DOMAIN"),
    @SerialName("domain_keyword") DOMAIN_KEYWORD("DOMAIN-KEYWORD"),
    @SerialName("ip_cidr") IP_CIDR("IP-CIDR"),
    @SerialName("process_name") PROCESS_NAME("PROCESS-NAME");

    companion object {
        fun parse(value: String): RuleType? = when (value.trim().lowercase().replace('-', '_')) {
            "domain_suffix", "suffix" -> DOMAIN_SUFFIX
            "domain", "full" -> DOMAIN
            "domain_keyword", "keyword" -> DOMAIN_KEYWORD
            "ip_cidr", "ip_cidr6", "cidr", "ip" -> IP_CIDR
            "process_name", "process" -> PROCESS_NAME
            else -> null
        }
    }
}

@Serializable
enum class RuleAction(val title: String) {
    @SerialName("proxy") PROXY("代理"), @SerialName("direct") DIRECT("直连"), @SerialName("reject") REJECT("拒绝");

    companion object {
        fun target(value: String): RuleAction = when (value.trim().lowercase()) {
            "direct", "直连" -> DIRECT
            "reject", "reject-drop", "block", "拒绝" -> REJECT
            else -> PROXY
        }
    }
}

@Serializable
data class CustomRule(
    val id: String = "", val type: RuleType, val value: String, val action: RuleAction, val enabled: Boolean = false,
    val target: String? = null
) {
    fun normalized() = copy(value = normalizeRule(type, value),
        target = target?.trim()?.takeIf { action == RuleAction.PROXY && it.isNotEmpty() })
}

@Serializable
data class FeedRule(val type: RuleType, val value: String, val action: RuleAction, val target: String? = null) {
    fun signature(): String = ruleSignature(type, value)
}

fun ruleSignature(type: RuleType, value: String): String = "${type.label.uppercase()},${normalizeRule(type, value)}"

internal fun canonicalRuleKey(raw: String): String {
    val type = RuleType.parse(raw.substringBefore(',')) ?: return raw
    return runCatching { ruleSignature(type, raw.substringAfter(',', "")) }.getOrDefault(raw)
}

internal fun normalizeRule(type: RuleType, raw: String): String {
    val value = raw.trim()
    return when (type) {
        RuleType.DOMAIN, RuleType.DOMAIN_SUFFIX -> {
            val candidate = if ("://" in value) URI(value).host.orEmpty() else value.substringBefore('/').substringBefore(':')
            val host = canonicalHost(if (type == RuleType.DOMAIN_SUFFIX) candidate.removePrefix("*.").removePrefix(".") else candidate)
            require(validHost(host) && literalAddress(host) == null) { "无效的域名规则" }
            host
        }
        RuleType.DOMAIN_KEYWORD -> value.lowercase().also {
            require(it.length in 1..128 && it.none { c -> c.isWhitespace() || c.isISOControl() || c in ",/" }) { "无效的关键词" }
        }
        RuleType.IP_CIDR -> requireNotNull(IPPrefix.parse(value)) { "无效的 IP 网段" }.toString()
        RuleType.PROCESS_NAME -> value.also {
            require(it.length in 1..128 && it !in setOf(".", "..") && it.none { c -> c.isISOControl() || c in "/\\,:" }) { "无效的进程名称" }
        }
    }
}

class IPPrefix private constructor(private val network: ByteArray, val length: Int) {
    fun contains(address: InetAddress): Boolean {
        val bytes = address.address
        return bytes.size == network.size && masked(bytes, length).contentEquals(network)
    }

    override fun toString() = "${InetAddress.getByAddress(network).hostAddress}/$length"

    companion object {
        fun parse(value: String): IPPrefix? {
            val parts = value.split('/')
            if (parts.size > 2) return null
            val bytes = literalAddress(parts[0].removeSurrounding("[", "]"))?.address ?: return null
            val bits = if (parts.size == 1) bytes.size * 8 else parts[1].toIntOrNull() ?: return null
            if (bits !in 0..bytes.size * 8) return null
            return IPPrefix(masked(bytes, bits), bits)
        }

        private fun masked(bytes: ByteArray, bits: Int) = ByteArray(bytes.size) { index ->
            val significant = (bits - index * 8).coerceIn(0, 8)
            (bytes[index].toInt() and (255 shl (8 - significant))).toByte()
        }
    }
}

@Serializable
data class ConnectionRule(
    val type: String,
    val value: String = "",
    val customID: String? = null,
    val source: String? = null,
    val feedID: String? = null,
    val target: String? = null
) {
    fun matches(ruleType: RuleType, ruleValue: String): Boolean =
        (type.filter(Char::isLetter).equals(ruleType.label.filter(Char::isLetter), ignoreCase = true) ||
            RuleType.parse(type) == ruleType) &&
            value.equals(ruleValue, ignoreCase = true)
}

class RuleEngine(private val config: AppConfig) {
    private data class Match(val type: RuleType, val value: String, val action: RuleAction, val target: String?,
                             val customID: String? = null, val prefix: IPPrefix? = IPPrefix.parse(value))
    private val profiles = config.activeProfiles
    private val groups = supportedGroups(config.activeGroups, profiles)
    private val activeProfile = config.activeProfile
    private val preferred = primaryGroupIn(groups, config.activeFeed)?.name ?: activeProfile?.name
        ?: "DIRECT".takeUnless { config.engine == ProxyEngine.HTTPS }
    private val namedTargets = (profiles.map { it.name } + groups.map { it.name }).toSet()
    private val feedTargets = if (config.engine == ProxyEngine.HTTPS) namedTargets else namedTargets + NodeExclusions.builtins

    private val rules = config.customRules.filter { it.enabled }.mapNotNull { rule ->
        runCatching { rule.normalized() }.getOrNull()?.let {
            Match(it.type, it.value, it.action, it.target?.takeIf(namedTargets::contains), it.id)
        }
    } + config.enabledFeedRules().map { Match(it.type, normalizeRule(it.type, it.value), it.action, it.target) }
    private val bypass = bypassEntries(config.settings.proxyBypass).map(::Bypass)

    private class Bypass(val entry: String) {
        private val prefix = IPPrefix.parse(entry)
        private val host = canonicalHost(entry)
        private val pattern = if ('*' in host || '?' in host) {
            Regex(Regex.escape(host).replace("*", "\\E.*\\Q").replace("?", "\\E.\\Q"))
        } else null

        fun matches(name: String, literal: InetAddress?, resolved: List<InetAddress>): Boolean = when {
            entry == "<local>" -> literal == null && '.' !in name
            prefix != null -> (literal != null && prefix.contains(literal)) || resolved.any(prefix::contains)
            pattern != null -> pattern.matches(name)
            host.startsWith('.') -> name == host.drop(1) || name.endsWith(host)
            else -> name == host
        }
    }

    fun evaluate(host: String, resolvedAddresses: List<InetAddress> = emptyList()): RuleAction =
        decision(host, resolvedAddresses).first

    fun decision(host: String, resolvedAddresses: List<InetAddress> = emptyList()): Pair<RuleAction, ConnectionRule> {
        val name = canonicalHost(host)
        if (config.mode == RoutingMode.DIRECT) return RuleAction.DIRECT to ConnectionRule("全局直连", source = "mode", target = "DIRECT")
        if (isLocal(name) || resolvedAddresses.any(::isPrivate)) {
            return RuleAction.DIRECT to ConnectionRule("局域网保护", source = "bypass", target = "DIRECT")
        }
        val address = literalAddress(name)
        val exception = bypass.firstOrNull { it.matches(name, address, resolvedAddresses) }
        if (exception != null) return RuleAction.DIRECT to ConnectionRule("代理绕过", exception.entry, source = "bypass", target = "DIRECT")
        if (config.mode == RoutingMode.GLOBAL) {
            return RuleAction.PROXY to ConnectionRule("全局代理", source = "mode",
                target = activeProfile?.name ?: "DIRECT".takeUnless { config.engine == ProxyEngine.HTTPS })
        }
        val addresses = listOfNotNull(address) + resolvedAddresses
        val matched = rules.firstOrNull { matches(it.type, it.value, it.prefix, name, address, addresses) }
        if (matched != null) return matched.action to ConnectionRule(matched.type.label, matched.value, matched.customID,
            if (matched.customID != null) "custom" else "feed", config.activeFeedID.takeIf { matched.customID == null },
            target(matched.action, matched.target))
        val fallback = when (config.ruleFallback) {
            RuleFallback.PROXY -> RuleAction.PROXY
            RuleFallback.DIRECT -> RuleAction.DIRECT
            RuleFallback.FEED -> config.activeFeed?.defaultAction ?: RuleAction.DIRECT
        }
        return fallback to ConnectionRule("未命中规则", fallback.title, source = "fallback",
            target = target(fallback, config.activeFeed?.defaultTarget.takeIf { config.ruleFallback == RuleFallback.FEED }))
    }

    private fun target(action: RuleAction, requested: String?): String? = when (action) {
        RuleAction.DIRECT -> "DIRECT"
        RuleAction.REJECT -> "REJECT"
        RuleAction.PROXY -> requested?.takeIf(feedTargets::contains) ?: preferred
    }

    companion object {
        internal fun matches(type: RuleType, value: String, prefix: IPPrefix?, host: String,
                             literal: InetAddress?, addresses: List<InetAddress>) = when (type) {
            RuleType.DOMAIN -> host == value
            RuleType.DOMAIN_SUFFIX -> literal == null && (host == value || host.endsWith(".$value"))
            RuleType.DOMAIN_KEYWORD -> literal == null && host.contains(value)
            RuleType.IP_CIDR -> addresses.any { prefix?.contains(it) == true }
            RuleType.PROCESS_NAME -> false
        }

        val lanRanges = listOf("0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
            "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/4", "::/128", "::1/128", "fc00::/7", "fe80::/10", "ff00::/8")
        private val lanPrefixes = lanRanges.mapNotNull(IPPrefix::parse)
        fun isPrivate(address: InetAddress) = lanPrefixes.any { it.contains(address) }

        fun isLocal(host: String): Boolean {
            val name = canonicalHost(host)
            literalAddress(name)?.let { address -> return isPrivate(address) }
            return '.' !in name || name.endsWith(".local") || name.endsWith(".lan") || name.endsWith(".localhost") ||
                name.endsWith(".home.arpa")
        }
        fun bypassEntries(value: String) = value.split(',', ';', '\n').map { it.trim().lowercase() }.filter { it.isNotEmpty() }.distinct()
    }
}
