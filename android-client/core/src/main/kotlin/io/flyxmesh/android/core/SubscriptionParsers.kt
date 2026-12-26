package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import kotlinx.serialization.Serializable
import org.yaml.snakeyaml.LoaderOptions
import org.yaml.snakeyaml.Yaml
import org.yaml.snakeyaml.constructor.SafeConstructor

data class ParsedSubscription(
    val name: String = "",
    val profiles: List<ProxyProfile> = emptyList(),
    val meta: SubscriptionMeta? = null,
    val groups: List<PolicyGroup> = emptyList(),
    val rules: List<FeedRule> = emptyList(),
    val defaultAction: RuleAction? = null,
    val defaultTarget: String? = null,
    val clashRouting: ClashRouting? = null
)

// Keep the ordered native rules separately from the portable subset used by
// the local rule engine. Provider paths always belong to this installation.
@Serializable
data class ClashRouting(
    val rules: List<String>,
    val providers: Map<String, JsonObject> = emptyMap(),
    val dns: JsonObject? = null,
    val sniffer: JsonObject? = null
) {
    // Apply the same allowlists to imported YAML and configurations restored from JSON.
    internal fun sanitizedDns(): JsonObject? = dns?.takeIf {
        it["nameserver"] != null && it["nameserver"] != JsonNull
    }?.enabledPolicy(dnsKeys)

    internal fun sanitizedSniffer(): JsonObject? = sniffer?.enabledPolicy(snifferKeys)

    fun sanitizedProviders(): Map<String, JsonObject> = providers.mapValues { (name, provider) ->
        val fields = provider.toMutableMap()
        when (provider.string("type")) {
            "http" -> {
                val url = subscriptionURI(provider.string("url").orEmpty())
                fields["path"] = JsonPrimitive("rule-providers/" + stableID("$name\u0000$url"))
            }
            "inline" -> fields.remove("path")
            else -> error("Mihomo 订阅不支持本地文件规则集")
        }
        JsonObject(fields)
    }
}

private val dnsKeys = setOf(
    "ipv6", "enhanced-mode", "fake-ip-range", "fake-ip-filter", "fake-ip-filter-mode",
    "default-nameserver", "proxy-server-nameserver", "proxy-server-nameserver-policy",
    "direct-nameserver", "direct-nameserver-follow-policy", "nameserver", "nameserver-policy",
    "fallback", "fallback-filter", "respect-rules", "prefer-h3"
)
private val snifferKeys = setOf(
    "parse-pure-ip", "force-dns-mapping", "override-destination", "sniff", "force-domain", "skip-domain"
)

private fun JsonObject.enabledPolicy(keys: Set<String>): JsonObject? {
    if (this["enable"] == JsonPrimitive(false)) return null
    val policy = JsonObject(filterKeys { it in keys } + ("enable" to JsonPrimitive(true)))
    validateOutboundReferences(policy, mihomoPolicy = true)
    return policy
}

object ClashYAMLParser {
    fun parse(document: String): ParsedSubscription {
        require(document.toByteArray().size <= 8 shl 20) { "订阅超过 8 MiB" }
        val yaml = Yaml(SafeConstructor(LoaderOptions().apply {
            isAllowDuplicateKeys = false
            maxAliasesForCollections = 40
            nestingDepthLimit = 40
            codePointLimit = 8 shl 20
        }))
        val root = yaml.load<Any?>(document)?.let { projectYaml(it) } as? JsonObject ?: error("无效的 Clash 配置")
        val proxies = root.array("proxies").filterIsInstance<JsonObject>()
        val nodes = proxies.mapNotNull { proxy ->
            val name = proxy.string("name")?.trim()?.takeIf(String::isNotEmpty) ?: return@mapNotNull null
            val sourceType = proxy.string("type")?.lowercase() ?: return@mapNotNull null
            val kind = if (sourceType == "http" && proxy.bool("tls")) "https" else sourceType
            val host = proxy.string("server") ?: return@mapNotNull null
            val port = proxy.int("port") ?: return@mapNotNull null
            validateOutboundReferences(proxy)
            runCatching {
                ProxyProfile(stableID("clash\u0000$name"), name, host, port,
                    proxy.string("sni") ?: proxy.string("servername") ?: "",
                    proxy.string("username").orEmpty(),
                    proxy.string("password").orEmpty().takeIf { kind in ProxyProfile.simpleProtocols }.orEmpty(),
                    insecure = proxy.bool("skip-cert-verify"), source = "clash", protocolName = kind,
                    outboundJSON = base64(proxy.toString())).normalized()
            }.getOrNull()
        }
        val groupEntries = root.array("proxy-groups").filterIsInstance<JsonObject>()
        val groupNames = groupEntries.mapNotNull { it.string("name") }.toSet()
        val supported = nodes.map { it.name }.toSet() + groupNames + setOf("DIRECT", "REJECT", "REJECT-DROP")
        val groups = groupEntries.mapNotNull { group ->
            val name = group.string("name")?.trim()?.takeIf(String::isNotEmpty) ?: return@mapNotNull null
            val kind = when (group.string("type")) {
                "select", "relay", "load-balance" -> GroupKind.SELECTOR
                "url-test", "urltest" -> GroupKind.URLTEST
                "fallback" -> GroupKind.FALLBACK
                "direct" -> GroupKind.DIRECT
                else -> return@mapNotNull null
            }
            val include = group.string("filter").filterPatterns()
            val exclude = group.string("exclude-filter").filterPatterns()
            val excludeTypes = group.string("exclude-type").orEmpty().lowercase().split(Regex("[|,]+")).map(String::trim)
            val dynamic = if (group.bool("include-all") || group.bool("include-all-proxies")) {
                nodes.filter { node ->
                    (include.isEmpty() || include.any { it.containsMatchIn(node.name) }) && exclude.none { it.containsMatchIn(node.name) } &&
                        node.protocolName !in excludeTypes && !(node.protocolName == "https" && "http" in excludeTypes)
                }.map { it.name }
            } else emptyList()
            val members = (group.words("proxies") + dynamic).filter { it in supported && it != name }.distinct()
            PolicyGroup(name, kind, group.string("current"), members, group.string("url"), group.int("interval"), group.int("tolerance"))
        }
        val names = nodes.map { it.name } + groups.map { it.name }
        require(names.distinct().size == names.size) { "Clash 节点或策略组名称重复" }
        validateGroupGraph(groups)
        val (rules, target) = parseFeedRules(root.array("rules"))
        val native = ClashRouting(root.words("rules"), root.obj("rule-providers").orEmpty().mapValues { (_, value) ->
            value as? JsonObject ?: error("无效的 Mihomo 规则集")
        }, dns = root.obj("dns"), sniffer = root.obj("sniffer"))
        require(nodes.isNotEmpty() || groups.isNotEmpty()) { "Clash 配置没有支持的节点或策略组" }
        return ParsedSubscription(root.string("name").orEmpty(), nodes, groups = groups, rules = rules,
            defaultAction = target?.let(RuleAction::target), defaultTarget = target,
            clashRouting = native.copy(providers = native.sanitizedProviders(),
                dns = native.sanitizedDns(), sniffer = native.sanitizedSniffer()))
    }

    private fun String?.filterPatterns(): List<Regex> = orEmpty().split('`').mapNotNull { value ->
        value.trim().takeIf { it.length in 1..512 }?.let { runCatching { Regex(it) }.getOrNull() }
    }

    private fun projectYaml(document: Any): JsonElement {
        var remaining = 250_000
        fun project(value: Any?, depth: Int): JsonElement {
            require(depth <= 48 && --remaining >= 0) { "Clash 配置嵌套过深或过于复杂" }
            return when (value) {
                null -> JsonNull
                is Map<*, *> -> JsonObject(value.entries.associate { (key, child) ->
                    require(key is String || key is Number || key is Boolean) { "无效的 Clash 字段名" }
                    key.toString() to project(child, depth + 1)
                })
                is List<*> -> JsonArray(value.map { project(it, depth + 1) })
                is Boolean -> JsonPrimitive(value)
                is Number -> JsonPrimitive(value)
                else -> JsonPrimitive(value.toString())
            }
        }
        return project(document, 0)
    }

}

object SingboxJSONParser {
    private val protocols = setOf("http", "socks", "shadowsocks", "shadowtls", "vmess", "vless", "trojan", "hysteria", "hysteria2", "anytls", "tuic", "ssh", "naive")

    fun parse(document: String): ParsedSubscription {
        require(document.toByteArray().size <= 8 shl 20) { "订阅超过 8 MiB" }
        val root = objectJson(document)
        val outbounds = root.array("outbounds").map { it as? JsonObject ?: error("无效的 sing-box 出站配置") }
        require(outbounds.isNotEmpty()) { "sing-box 配置缺少出站" }
        val endpoints = root.array("endpoints").map { it as? JsonObject ?: error("无效的 sing-box 端点") }
        val tags = (outbounds + endpoints).map {
            require(!it.string("type").isNullOrBlank()) { "出站缺少类型" }
            require(!it.containsKey("server_port") || it.int("server_port") in 1..65535) { "无效的出站端口" }
            requireNotNull(it.string("tag")) { "出站缺少标签" }
        }
        require(tags.all(String::isNotBlank) && tags.distinct().size == tags.size) { "重复或空的出站标签" }
        root.obj("dns")?.let(::validateOutboundReferences)
        root.obj("route")?.let(::validateOutboundReferences)
        (outbounds + endpoints).forEach(::validateOutboundReferences)
        val byTag = outbounds.associateBy { it.string("tag") }
        val profiles = mutableListOf<ProxyProfile>()
        val groups = mutableListOf<PolicyGroup>()
        for (node in outbounds) {
            val name = node.string("tag").orEmpty()
            val type = node.string("type")
            val kind = when (type) {
                "selector" -> GroupKind.SELECTOR
                "urltest" -> GroupKind.URLTEST
                "fallback" -> GroupKind.FALLBACK
                "direct" -> GroupKind.DIRECT
                else -> null
            }
            if (kind != null) {
                val members = node.words("outbounds")
                require(kind == GroupKind.DIRECT || (members.isNotEmpty() && members.all { it in tags && it != name })) {
                    "策略组包含无效成员"
                }
                groups += PolicyGroup(name, kind, node.string("default"), members.distinct(), node.string("url"),
                    durationSeconds(node.string("interval")), node.int("tolerance"))
            } else if (type in protocols) {
                // A Shadowsocks outbound over ShadowTLS has no socket of its
                // own. Borrow the address for display only, keeping raw JSON.
                val endpoint = if (type == "shadowsocks" && "server" !in node && "server_port" !in node) {
                    val helper = byTag[node.string("detour")]
                    require(helper?.string("type") == "shadowtls") { "Shadowsocks 出站缺少 ShadowTLS 中转" }
                    requireNotNull(helper)
                } else node
                val host = endpoint.string("server") ?: continue
                val port = endpoint.int("server_port") ?: continue
                val tls = node.obj("tls")
                val protocol = when {
                    type == "http" && tls?.bool("enabled") == true -> "https"
                    type == "socks" -> "socks5"
                    else -> type.orEmpty()
                }
                profiles += ProxyProfile(stableID("singbox\u0000$name"), name, host, port,
                    tls?.string("server_name").orEmpty(), node.string("username").orEmpty(),
                    node.string("password").orEmpty().takeIf { protocol in ProxyProfile.simpleProtocols }.orEmpty(),
                    insecure = tls?.bool("insecure") == true, source = "singbox", protocolName = protocol,
                    outboundJSON = base64(node.toString())).normalized()
            }
        }
        validateGroupGraph(groups)
        outbounds.filter { it.string("type") == "block" }.forEach { block ->
            val tag = block.string("tag").orEmpty()
            for (index in groups.indices) {
                val group = groups[index]
                groups[index] = group.copy(members = group.members.map { if (it == tag) "REJECT" else it },
                    current = if (group.current == tag) "REJECT" else group.current)
            }
        }
        val route = root.obj("route")
        val direct = outbounds.filter { it.string("type") == "direct" }.mapNotNull { it.string("tag") }.toSet()
        val reject = outbounds.filter { it.string("type") == "block" }.mapNotNull { it.string("tag") }.toSet()
        fun action(target: String) = when (target) {
            in direct -> RuleAction.DIRECT
            in reject -> RuleAction.REJECT
            else -> RuleAction.target(target)
        }
        val rules = mutableListOf<FeedRule>()
        var final = route?.string("final")?.takeIf(String::isNotBlank) ?: outbounds.firstOrNull()?.string("tag")
        for (rule in route?.array("rules").orEmpty().filterIsInstance<JsonObject>()) {
            val target = when (rule.string("action")) {
                "reject" -> "REJECT"
                null, "route" -> rule.string("outbound") ?: continue
                else -> continue
            }
            val matchKeys = rule.keys - setOf("action", "outbound")
            if (matchKeys.isEmpty()) { final = target; break }
            val (key, kind) = singboxRuleField(rule) ?: continue
            val values = rule.words(key).ifEmpty { listOfNotNull(rule.string(key)) }
            rules += values.mapNotNull { value ->
                runCatching { FeedRule(kind, normalizeRule(kind, value), action(target), target) }.getOrNull()
            }
        }
        require(profiles.isNotEmpty() || groups.isNotEmpty()) { "sing-box 配置没有支持的出站" }
        return ParsedSubscription(root.string("name").orEmpty(), profiles, groups = groups, rules = rules,
            defaultAction = final?.let(::action), defaultTarget = final)
    }

    private fun durationSeconds(value: String?): Int? {
        val raw = value ?: return null
        val match = Regex("^(\\d+)(ms|s|m|h)?$").matchEntire(raw) ?: return null
        val number = match.groupValues[1].toLongOrNull() ?: return null
        return when (match.groupValues[2]) { "h" -> number * 3600; "m" -> number * 60; "ms" -> number / 1000; else -> number }
            .takeIf { it in 1..Int.MAX_VALUE.toLong() }?.toInt()
    }
}

internal fun singboxRuleField(rule: JsonObject): Pair<String, RuleType>? {
    val key = (rule.keys - setOf("action", "outbound")).singleOrNull() ?: return null
    val type = when (key) {
        "domain" -> RuleType.DOMAIN
        "domain_suffix" -> RuleType.DOMAIN_SUFFIX
        "domain_keyword" -> RuleType.DOMAIN_KEYWORD
        "ip_cidr" -> RuleType.IP_CIDR
        "process_name" -> RuleType.PROCESS_NAME
        else -> return null
    }
    return key to type
}

internal fun validateOutboundReferences(element: JsonElement, depth: Int = 0, mihomoPolicy: Boolean = false) {
    require(depth <= 48) { "代理配置嵌套过深" }
    when (element) {
        is JsonObject -> for ((key, value) in element) {
            val normalized = key.lowercase().replace('-', '_')
            require(normalized !in forbiddenFileKeys && !normalized.endsWith("_path") &&
                !(normalized == "path" && (mihomoPolicy || element.string("type") in setOf("hosts", "local")))) { "代理配置包含本地文件引用" }
            if (key == "rule_set" && value is JsonArray && value.any { it is JsonObject }) {
                for (set in value) {
                    require(set is JsonObject) { "无效的规则集" }
                    when (set.string("type")) {
                        "inline" -> Unit
                        "remote" -> subscriptionURI(set.string("url").orEmpty())
                        else -> error("代理配置包含本地规则集")
                    }
                }
            }
            // Mihomo's fallback-filter.geoip is a switch, never a database reference.
            if (mihomoPolicy && depth == 0 && key == "fallback-filter" && value is JsonObject &&
                value["geoip"] in listOf(JsonPrimitive(true), JsonPrimitive(false))) {
                validateOutboundReferences(JsonObject(value - "geoip"), depth + 1, mihomoPolicy)
            } else validateOutboundReferences(value, depth + 1, mihomoPolicy)
        }
        is JsonArray -> element.forEach { validateOutboundReferences(it, depth + 1, mihomoPolicy) }
        else -> Unit
    }
}

private val forbiddenFileKeys = setOf("certificate_path", "key_path", "private_key_path", "client_certificate_path",
    "client_key_path", "ech_config_path", "ech_key_path", "pre_shared_key_path", "cache_file", "external_ui", "external_ui_download_url",
    "certificate_provider", "geosite", "geoip", "ssh_key_path", "output", "hosts_file", "ca_file", "certificate_file", "private_key_file", "tls_cert_file")

internal fun validateGroupGraph(groups: List<PolicyGroup>) {
    val byName = groups.associateBy { it.name }
    val complete = mutableSetOf<String>()
    fun visit(name: String, visiting: MutableSet<String>) {
        if (name in complete || name !in byName) return
        require(visiting.size < 64 && visiting.add(name)) { "策略组存在循环依赖" }
        byName.getValue(name).members.forEach { visit(it, visiting) }
        visiting.remove(name)
        complete.add(name)
    }
    byName.keys.forEach { visit(it, mutableSetOf()) }
}

internal fun parseFeedRules(items: List<JsonElement>): Pair<List<FeedRule>, String?> {
    val rules = mutableListOf<FeedRule>()
    for (item in items) {
        val parts = when (item) {
            is JsonPrimitive -> item.content.split(',').map(String::trim)
            is JsonObject -> {
                if (item["enabled"] == JsonPrimitive(false)) continue
                val type = item.string("type").orEmpty()
                val target = item.string("target") ?: item.string("action") ?: continue
                if (type.uppercase() in setOf("MATCH", "FINAL")) listOf(type, target)
                else listOf(type, item.string("value").orEmpty(), target)
            }
            else -> continue
        }
        if (parts.size < 2) continue
        if (parts[0].uppercase() in setOf("MATCH", "FINAL")) return rules to parts[1]
        val type = RuleType.parse(parts[0]) ?: continue
        val target = parts.getOrNull(2)?.takeIf(String::isNotBlank) ?: continue
        val rule = runCatching { FeedRule(type, normalizeRule(type, parts[1]), RuleAction.target(target), target) }.getOrNull()
        if (rule != null) rules += rule
    }
    return rules to null
}
