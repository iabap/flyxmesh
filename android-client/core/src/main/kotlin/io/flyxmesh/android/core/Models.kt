package io.flyxmesh.android.core

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonNames
import kotlinx.serialization.ExperimentalSerializationApi
import java.net.InetAddress
import java.security.MessageDigest
import java.util.Base64
import java.util.UUID

@OptIn(ExperimentalSerializationApi::class)
val flyxJson = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false; coerceInputValues = true }

@Serializable
enum class ProxyEngine(val title: String, val sources: List<String>) {
    @SerialName("https") HTTPS("HTTPS", listOf("flyx", "clash", "singbox", "xray", "share")),
    @SerialName("mihomo") MIHOMO("Mihomo", listOf("clash", "flyx", "xray", "share", "singbox")),
    @SerialName("singbox") SINGBOX("sing-box", listOf("singbox", "clash", "xray", "share", "flyx")),
    @SerialName("xray") XRAY("Xray", listOf("xray", "share", "singbox", "clash", "flyx"))
}

@Serializable
enum class RoutingMode(val title: String) {
    @SerialName("rule") RULE("规则"), @SerialName("global") GLOBAL("全局"), @SerialName("direct") DIRECT("直连")
}

@Serializable
enum class ThemePreference(val title: String) {
    @SerialName("system") SYSTEM("跟随系统"), @SerialName("light") LIGHT("浅色"), @SerialName("dark") DARK("深色")
}

@Serializable
enum class PerAppMode(val title: String) {
    @SerialName("off") OFF("关闭"), @SerialName("exclude") EXCLUDE("绕过所选应用"), @SerialName("include") INCLUDE("仅代理所选应用")
}

@Serializable
enum class RuleFallback {
    @SerialName("") FEED, @SerialName("proxy") PROXY, @SerialName("direct") DIRECT
}

@Serializable
data class ProxyProfile(
    val id: String = "",
    val name: String = "",
    val host: String,
    val port: Int,
    val sni: String = "",
    val username: String = "",
    val password: String = "",
    @SerialName("upstream_ip") val upstreamIP: String = "",
    val insecure: Boolean = false,
    val source: String = "manual",
    val feed: String = "",
    @SerialName("protocol") val protocolName: String = "https",
    @SerialName("line_type") val lineType: String = "",
    @SerialName("raw_uri") val rawURI: String? = null,
    @SerialName("outbound_json") val outboundJSON: String? = null
) {
    fun normalized(): ProxyProfile {
        val host = canonicalHost(host)
        val sni = canonicalHost(sni)
        val pin = upstreamIP.trim()
        val type = protocolName.lowercase().ifBlank { "https" }
        require(validHost(host) && port in 1..65535 && (sni.isEmpty() || validHost(sni)) &&
            (pin.isEmpty() || literalAddress(pin) != null)) { "无效的主机、端口、SNI 或上游 IP" }
        if (type in simpleProtocols) {
            require(':' !in username && username.isEmpty() == password.isEmpty() &&
                (username + password).none { it.isISOControl() }) { "无效的代理凭据" }
        }
        return copy(host = host, sni = sni, upstreamIP = pin, name = name.trim().ifBlank { host }, protocolName = type)
    }

    fun compatible(engine: ProxyEngine): Boolean {
        val type = protocolName.lowercase().ifBlank { "https" }
        return when (engine) {
            ProxyEngine.HTTPS -> type == "https"
            ProxyEngine.MIHOMO -> source == "clash" || type in simpleProtocols ||
                (type in setOf("vless", "vmess", "trojan", "ss", "shadowsocks", "hysteria2", "anytls", "snell", "tuic") &&
                    (outboundJSON != null || rawURI != null))
            ProxyEngine.SINGBOX -> type in simpleProtocols ||
                (type in setOf("vless", "vmess", "trojan", "ss", "shadowsocks", "shadowtls", "hysteria", "hysteria2",
                    "anytls", "tuic", "ssh", "naive") && (outboundJSON != null || rawURI != null))
            ProxyEngine.XRAY -> (type in simpleProtocols || type in setOf("vless", "vmess", "trojan", "ss", "shadowsocks")) &&
                runCatching { XrayConfigCompiler.outboundJSON(this) }.isSuccess
        }
    }

    companion object {
        val simpleProtocols = setOf("http", "https", "socks", "socks5")
        fun newID(): String = UUID.randomUUID().toString()
    }
}

@Serializable
data class SubscriptionMeta(
    @SerialName("upload_bytes") val uploadBytes: Long? = null,
    @SerialName("download_bytes") val downloadBytes: Long? = null,
    @SerialName("total_bytes") val totalBytes: Long? = null,
    @SerialName("expire_time") val expireTime: Long? = null,
    @SerialName("update_interval_hours") val updateIntervalHours: Double? = null,
    val notices: List<String>? = null
) {
    val used: Long get() {
        val up = (uploadBytes ?: 0).coerceAtLeast(0)
        return up + (downloadBytes ?: 0).coerceIn(0, Long.MAX_VALUE - up)
    }
}

@Serializable
enum class GroupKind(val title: String) {
    @SerialName("selector") SELECTOR("手动"),
    @SerialName("urltest") URLTEST("自动测速"),
    @SerialName("fallback") FALLBACK("故障转移"),
    @SerialName("direct") DIRECT("直连")
}

@Serializable
data class PolicyGroup(
    val name: String,
    val type: GroupKind,
    val current: String? = null,
    val members: List<String> = emptyList(),
    val testURL: String? = null,
    val interval: Int? = null,
    val tolerance: Int? = null
)

@Serializable
data class SubscriptionNodeChanges(val added: List<String>, val removed: List<String>)

@Serializable
data class SubscriptionFeed(
    val id: String = "",
    val name: String,
    val url: String? = null,
    val kind: String = "",
    @SerialName("subscription") val meta: SubscriptionMeta? = null,
    @SerialName("auto_sync") val autoSync: Boolean = false,
    @SerialName("synced_at") val syncedAt: Double? = null,
    @SerialName("attempted_at") val attemptedAt: Double? = null,
    @SerialName("sync_error") val syncError: String? = null,
    val groups: List<PolicyGroup> = emptyList(),
    @SerialName("clash_groups") val clashGroups: List<PolicyGroup>? = null,
    val rules: List<FeedRule> = emptyList(),
    @SerialName("default_action") val defaultAction: RuleAction? = null,
    @SerialName("default_target") val defaultTarget: String? = null,
    @SerialName("sync_summary") val syncSummary: String? = null,
    @SerialName("sync_node_changes") val syncNodeChanges: SubscriptionNodeChanges? = null,
    @SerialName("clash_routing") val clashRouting: ClashRouting? = null,
    @SerialName("exclude_keywords") val excludeKeywords: List<String> = emptyList(),
    @SerialName("disabled_feed_rules") val disabledFeedRules: List<String> = emptyList()
)

object NodeExclusions {
    internal val builtins = setOf("DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS")

    fun normalize(keywords: List<String>): List<String> =
        keywords.map(String::trim).filter(String::isNotEmpty).distinct().onEach(::matcher)

    internal fun matcher(keyword: String): (String) -> Boolean {
        if (keyword.length > 2 && keyword.startsWith('/') && keyword.endsWith('/')) {
            val regex = try {
                Regex(keyword.substring(1, keyword.lastIndex), RegexOption.IGNORE_CASE)
            } catch (error: IllegalArgumentException) {
                throw IllegalArgumentException("过滤正则表达式无效：$keyword", error)
            }
            return regex::containsMatchIn
        }
        return { it.contains(keyword, ignoreCase = true) }
    }
}

@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class ProxySettings(
    @JsonNames("http_port") val httpPort: Int = 7890,
    @JsonNames("socks_port") val socksPort: Int = 7891,
    @JsonNames("allow_lan") val allowLAN: Boolean = false,
    @JsonNames("proxy_bypass") val proxyBypass: String = "",
    val hotkeys: Map<String, String> = emptyMap()
)

@Serializable
data class SourceSelection(val nodeID: String = "", val groupMembers: Map<String, String> = emptyMap())

@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class AppConfig(
    val version: Int = 2,
    val engine: ProxyEngine = ProxyEngine.HTTPS,
    val mode: RoutingMode = RoutingMode.RULE,
    val theme: ThemePreference = ThemePreference.SYSTEM,
    val settings: ProxySettings = ProxySettings(),
    val delayTestURL: String = "",
    val autoFailover: Boolean = false,
    val active: String = "",
    val activeFeedID: String? = null,
    val selectedGroup: String? = null,
    val groupSelections: Map<String, String> = emptyMap(),
    val profiles: List<ProxyProfile> = emptyList(),
    val feeds: List<SubscriptionFeed> = emptyList(),
    @JsonNames("rules") val customRules: List<CustomRule> = emptyList(),
    val ruleFallback: RuleFallback = RuleFallback.FEED,
    val desktopEngine: String? = null,
    val xrayGroups: Map<String, String> = emptyMap(),
    @JsonNames("sourceStates") val sourceSelections: Map<String, SourceSelection> = emptyMap(),
    val perAppMode: PerAppMode = PerAppMode.OFF,
    val perAppPackages: List<String> = emptyList(),
    @SerialName("interrupt_on_switch") val interruptOnSwitch: Boolean = false,
    @SerialName("disabled_feed_rules") val disabledFeedRules: List<String> = emptyList()
) {
    val activeFeed get() = feeds.firstOrNull { it.id == activeFeedID }
    val sourceNodes get() = profiles.filter { it.feed == activeFeedID.orEmpty() }
    val activeProfiles get() = profilesFor(engine)
    val activeProfile get() = activeProfileFor(engine)
    val activeGroups get() = groupsFor(engine)
    val primaryGroup get() = primaryGroupIn(activeGroups, activeFeed)
    val testURL get() = delayTestURL.ifBlank { DEFAULT_DELAY_URL }
    private val activeExcludedNames by lazy { activeFeed?.let(::excludedNodeNames).orEmpty() }
    val disabledFeedRuleSignatures by lazy { (disabledFeedRules + activeFeed?.disabledFeedRules.orEmpty()).toSet() }
    private val activeEnabledRules by lazy {
        val rules = activeFeed?.rules.orEmpty()
        val disabled = disabledFeedRuleSignatures
        if (disabled.isEmpty()) rules else rules.filterNot { it.signature() in disabled }
    }

    fun enabledFeedRules(): List<FeedRule> = activeEnabledRules

    fun filteredNodeCount(feed: SubscriptionFeed): Int =
        if (feed == activeFeed) activeExcludedNames.size else excludedNodeNames(feed).size

    internal fun excludedNodeNames(feed: SubscriptionFeed): Set<String> {
        val matchers = feed.excludeKeywords.map(String::trim).filter(String::isNotEmpty)
            .mapNotNull { runCatching { NodeExclusions.matcher(it) }.getOrNull() }
        if (matchers.isEmpty()) return emptySet()
        val protected = (feed.groups + feed.clashGroups.orEmpty()).mapTo(mutableSetOf()) { it.name }
        return profiles.asSequence().filter { it.feed == feed.id }.map { it.name }.distinct()
            .filter { name -> name !in protected && name.uppercase() !in NodeExclusions.builtins && matchers.any { it(name) } }
            .toSet()
    }

    fun activeFeedHasEngineFormat(): Boolean {
        val feed = activeFeed ?: return true
        return when (engine) {
            ProxyEngine.HTTPS -> true
            ProxyEngine.MIHOMO -> feed.kind == "clash" || feed.clashGroups != null ||
                sourceNodes.any { it.source == "clash" }
            ProxyEngine.SINGBOX -> feed.kind == "singbox" || (feed.kind == "flyx" && feed.groups.isNotEmpty()) ||
                sourceNodes.any { it.source == "singbox" }
            ProxyEngine.XRAY -> feed.kind in setOf("base64", "xray") || sourceNodes.any { it.source == "xray" }
        }
    }

    fun profilesFor(engine: ProxyEngine): List<ProxyProfile> {
        val candidates = sourceNodes.filter { it.name !in activeExcludedNames && it.compatible(engine) }
        if (activeFeedID == null) return candidates
        fun rank(profile: ProxyProfile) = engine.sources.indexOf(profile.source).let { if (it < 0) engine.sources.size else it }
        val best = candidates.minOfOrNull(::rank)
        return candidates.filter { rank(it) == best }
    }

    fun activeProfileFor(engine: ProxyEngine): ProxyProfile? {
        val candidates = profilesFor(engine)
        val selected = sourceNodes.find { it.id == active }
        return candidates.find { it.id == active } ?: candidates.find { it.name == selected?.name } ?: candidates.firstOrNull()
    }

    fun groupsFor(engine: ProxyEngine): List<PolicyGroup> {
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

    fun activateFeed(id: String?): AppConfig {
        if (id != null && feeds.none { it.id == id }) return this
        val saved = sourceSelections + (activeFeedID.orEmpty() to SourceSelection(active, groupSelections))
        val selection = saved[id.orEmpty()] ?: SourceSelection()
        val next = copy(activeFeedID = id, active = selection.nodeID, groupSelections = selection.groupMembers,
            sourceSelections = saved, selectedGroup = null)
        return next.migrated()
    }

    fun removeFeed(id: String): AppConfig {
        val next = if (activeFeedID == id) activateFeed(null) else this
        return next.copy(feeds = feeds.filterNot { it.id == id }, profiles = profiles.filterNot { it.feed == id },
            sourceSelections = next.sourceSelections - id)
    }

    fun migrated(): AppConfig {
        val id = (activeFeedID ?: if (version < 2) profiles.find { it.id == active }?.feed else null)
            ?.takeIf { candidate -> feeds.any { it.id == candidate } }
        val next = copy(version = 2, activeFeedID = id, selectedGroup = null)
        val selected = next.activeProfile?.id ?: next.sourceNodes.find { it.id == next.active }?.id.orEmpty()
        // Desktop backups predate per-source selections. Consume their pins
        // once when the source has loaded, never on every UI or route lookup.
        if (xrayGroups.isEmpty() || id == null) return next.copy(active = selected)
        val groups = next.groupsFor(ProxyEngine.XRAY)
        if (groups.isEmpty()) return next.copy(active = selected)
        val imported = xrayGroups.filter { (name, member) -> groups.any { it.name == name && member in it.members } }
        return next.copy(active = selected, groupSelections = imported + groupSelections, xrayGroups = emptyMap())
    }

    fun selectedMember(group: PolicyGroup, live: Map<String, String> = emptyMap()): String? =
        if (group.type == GroupKind.DIRECT) "DIRECT" else groupSelections[group.name]?.takeIf { it in group.members }
            ?: live[group.name]?.takeIf { it in group.members } ?: group.current?.takeIf { it in group.members }
            ?: group.members.firstOrNull().takeIf { group.type == GroupKind.SELECTOR }

    fun resolvedMember(group: PolicyGroup, live: Map<String, String> = emptyMap()): String? {
        val groups = activeGroups.associateBy { it.name }
        val visited = mutableSetOf<String>()
        var current = group
        while (visited.add(current.name)) {
            val member = selectedMember(current, live)?.takeIf { it.isNotEmpty() } ?: return null
            current = groups[member] ?: return member
        }
        return null
    }

    fun displayedNode(live: Map<String, String> = emptyMap()): String? {
        if (mode == RoutingMode.DIRECT) return "DIRECT"
        if (mode == RoutingMode.GLOBAL) return activeProfile?.name
        val group = primaryGroup ?: return activeProfile?.name
        return resolvedMember(group, live)
    }

    companion object {
        const val DEFAULT_DELAY_URL = "https://www.gstatic.com/generate_204"
    }
}

data class DomainTraceResult(
    val domain: String,
    val url: String,
    val engine: ProxyEngine,
    val mode: RoutingMode,
    val dns: Dns,
    val rule: Rule? = null,
    val route: Route? = null,
    val handshake: Handshake? = null,
    val totalMs: Long,
    val ok: Boolean,
    val failedStage: String? = null
) {
    data class Dns(val latencyMs: Long, val ips: List<String>, val warning: String? = null, val error: String? = null)
    data class Rule(val label: String, val layer: String, val action: RuleAction, val target: String?, val estimated: Boolean = false)
    data class Route(val chain: List<String>, val warning: String? = null)
    data class Handshake(val latencyMs: Long, val status: Int? = null, val error: String? = null, val viaLocalProxy: Boolean = false)
}

fun primaryGroupIn(groups: List<PolicyGroup>, feed: SubscriptionFeed?): PolicyGroup? {
    val selectors = groups.filter { it.type == GroupKind.SELECTOR }
    for (name in listOf("代理", "节点选择", "PROXY", feed?.defaultTarget)) {
        selectors.firstOrNull { it.name.equals(name, ignoreCase = true) }?.let { return it }
    }
    return selectors.firstOrNull() ?: groups.firstOrNull { it.type != GroupKind.DIRECT }
}

internal fun canonicalHost(value: String) = value.trim().removeSurrounding("[", "]").trimEnd('.').lowercase()
internal fun validHost(host: String): Boolean = literalAddress(host) != null ||
    (host.length in 1..253 && host.split('.').all {
        it.length in 1..63 && it.first() != '-' && it.last() != '-' && it.all { c -> c in 'a'..'z' || c in '0'..'9' || c in "-_" }
    })

internal fun literalAddress(host: String): InetAddress? {
    if (host.isEmpty() || '%' in host) return null
    if (':' !in host) {
        val parts = host.split('.')
        if (parts.size != 4 || parts.any { it.isEmpty() || !it.all { c -> c in '0'..'9' } ||
                it.toIntOrNull() !in 0..255 || (it.length > 1 && it[0] == '0') }) return null
    } else if (!host.all { it in "0123456789abcdefABCDEF:." }) return null
    return runCatching { InetAddress.getByName(host) }.getOrNull()
}

internal fun stableID(value: String): String = MessageDigest.getInstance("SHA-256")
    .digest(value.toByteArray()).take(16).joinToString("") { "%02x".format(it) }

internal fun base64(text: String): String = Base64.getEncoder().encodeToString(text.toByteArray())
internal fun unbase64(value: String): String = Base64.getDecoder().decode(value.filterNot(Char::isWhitespace)
    .replace('-', '+').replace('_', '/')).decodeToString(throwOnInvalidSequence = true)

fun swiftDateNow(): Double = System.currentTimeMillis() / 1000.0 - 978307200
