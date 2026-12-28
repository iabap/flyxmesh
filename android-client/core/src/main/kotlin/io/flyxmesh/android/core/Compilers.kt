package io.flyxmesh.android.core

import kotlinx.serialization.json.*

data class CompiledConfig(
    val configuration: String,
    val proxyTags: Map<String, String>,
    val groupTargets: Map<String, GroupTarget> = emptyMap(),
    val outboundActions: Map<String, RuleAction>? = null
)

data class GroupTarget(
    val controllerTag: String,
    val members: Map<String, String>,
    val automaticMember: String? = null
)

private class Tags(reserved: Collection<String> = emptyList()) {
    private val used = reserved.toMutableSet()
    fun get(preferred: String): String {
        val base = preferred.replace(Regex("[\\p{Cntrl},]"), " ").trim().ifBlank { "FlyxMesh" }
        var tag = base
        var index = 2
        while (!used.add(tag)) tag = "$base ${index++}"
        return tag
    }
}

private val localSuffixes = listOf("local", "lan", "localhost", "home.arpa")
private val replacedClashKeys = setOf("interface-name", "routing-mark", "skip-cert-verify", "sni", "servername")
private val replacedSingboxKeys = setOf("tag", "server", "server_port", "tls", "detour", "bind_interface", "routing_mark")

internal fun profileData(profile: ProxyProfile): JsonObject? = (profile.outboundJSON
    ?: profile.rawURI?.let { ShareURIParser.parse(it).outboundJSON })?.let { objectJson(unbase64(it)).also(::validateOutboundReferences) }

private fun resolveRelay(profile: ProxyProfile, name: String, resolve: (String) -> String?): String =
    requireNotNull(resolve(name)) { "节点 ${profile.name} 需要中转 $name，请检查订阅和节点过滤设置" }

// Use the original groups. The UI substitutes DIRECT for empty groups, which
// is unsafe when another node uses the group as its required dialer.
fun AppConfig.validateRelayFilters(feed: SubscriptionFeed) = validateRelayFilters(feed, excludedNodeNames(feed))

internal fun AppConfig.validateRelayFilters(feed: SubscriptionFeed, excluded: Set<String>) {
    if (excluded.isEmpty()) return
    val retained = profiles.filter { it.feed == feed.id && it.name !in excluded }
    for ((source, nodes) in retained.groupBy { it.source }) {
        val groups = if (source == "clash") feed.clashGroups ?: feed.groups else feed.groups
        val parents = mutableMapOf<String, MutableList<String>>()
        val broken = mutableSetOf<String>()
        for (group in groups) {
            if (group.type == GroupKind.DIRECT) continue
            val members = group.members.filterNot { it in excluded }
            if (members.isEmpty() && group.members.isNotEmpty()) broken += group.name
            for (member in members) parents.getOrPut(member) { mutableListOf() } += group.name
        }
        val pending = ArrayDeque(broken)
        while (pending.isNotEmpty()) {
            for (parent in parents[pending.removeFirst()].orEmpty()) if (broken.add(parent)) pending.addLast(parent)
        }
        for (node in nodes) {
            val raw = profileData(node) ?: continue
            val relay = raw.string("dialer-proxy") ?: raw.string("detour") ?: continue
            require(relay !in excluded && relay !in broken) {
                "无法过滤节点：${node.name} 需要中转 $relay，请保留中转或同时过滤该出口"
            }
        }
    }
}

internal fun supportedGroups(original: List<PolicyGroup>, profiles: List<ProxyProfile>): List<PolicyGroup> {
    val live = profiles.map { it.name }.toSet() + NodeExclusions.builtins
    var groups = original
    while (true) {
        val known = live + groups.map { it.name }
        val next = groups.map { it.copy(members = it.members.filter { member -> member in known }.distinct()) }
            .filter { it.type == GroupKind.DIRECT || it.members.isNotEmpty() }
        if (groups == next) return next
        groups = next
    }
}

private fun activeRules(config: AppConfig) = config.customRules.filter { it.enabled && it.type != RuleType.PROCESS_NAME }
    .map { it.normalized() }

private fun finalAction(config: AppConfig) = when (config.ruleFallback) {
    RuleFallback.PROXY -> RuleAction.PROXY
    RuleFallback.DIRECT -> RuleAction.DIRECT
    RuleFallback.FEED -> config.activeFeed?.defaultAction ?: RuleAction.DIRECT
}

object MihomoConfigCompiler {
    // The isolated core accepts one proxy only. Building the whole subscription
    // per node was quadratic and still couldn't resolve a dialer in that core.
    fun diagnosticProxy(profile: ProxyProfile): String {
        require(profile.standalone) { "此节点依赖中转，请先连接对应订阅再测速" }
        val proxy = outbound(profile, "proxy") { null }
        return buildJsonObject { put("proxies", JsonArray(listOf(proxy))) }.toString()
    }

    fun compile(config: AppConfig, localPort: Int = config.settings.httpPort, controllerPort: Int,
                secret: String, tunFd: Int? = null): CompiledConfig {
        require(localPort in 1..65535 && controllerPort in 1..65535 && secret.isNotBlank())
        config.activeFeed?.let(config::validateRelayFilters)
        val nodes = config.profilesFor(ProxyEngine.MIHOMO)
        val groups = supportedGroups(config.groupsFor(ProxyEngine.MIHOMO).also(::validateGroupGraph), nodes)
        val tags = Tags(listOf("DIRECT", "REJECT", "REJECT-DROP", "GLOBAL", "COMPATIBLE", "PASS"))
        val groupTags = groups.associate { it.name to tags.get(it.name) }
        val proxyTags = nodes.associate { it.id to tags.get(it.name) }
        val alias = nodes.distinctBy { it.name }.associate { it.name to proxyTags.getValue(it.id) } + groupTags
        fun resolve(name: String) = when (name) {
            in NodeExclusions.builtins -> name
            else -> alias[name]
        }
        val controls = mutableMapOf<String, GroupTarget>()
        val compiledGroups = mutableListOf<JsonObject>()
        for (group in groups) {
            val tag = groupTags.getValue(group.name)
            if (group.type == GroupKind.DIRECT) {
                compiledGroups += clashGroup(tag, "select", listOf("DIRECT"))
                continue
            }
            val mappings = group.members.mapNotNull { name -> resolve(name)?.let { name to it } }.toMap()
            val selected = config.groupSelections[group.name]?.let(mappings::get) ?: group.current?.let(mappings::get)
            val members = mappings.values.distinct()
            val automatic = when (group.type) {
                GroupKind.URLTEST, GroupKind.FALLBACK -> tags.get("flyxmesh-auto-${stableID(group.name).take(10)}").also {
                    compiledGroups += clashGroup(it, if (group.type == GroupKind.FALLBACK) "fallback" else "url-test",
                        members, group.testURL ?: config.testURL, group.interval ?: 300, group.tolerance)
                }
                else -> null
            }
            val order = listOfNotNull(selected, automatic) + members
            compiledGroups += clashGroup(tag, "select", order.distinct())
            controls[group.name] = GroupTarget(tag, mappings, automatic)
        }
        val global = config.activeProfileFor(ProxyEngine.MIHOMO)?.id?.let(proxyTags::get) ?: "DIRECT"
        val preferred = primaryGroupIn(groups, config.activeFeed)?.name?.let(groupTags::get) ?: global
        fun target(action: RuleAction, requested: String? = null): String = when (action) {
            RuleAction.DIRECT -> "DIRECT"
            RuleAction.REJECT -> "REJECT"
            RuleAction.PROXY -> requested?.let(::resolve) ?: preferred
        }
        fun rule(type: RuleType, value: String, target: String): String {
            val label = if (type == RuleType.IP_CIDR && ':' in value) "IP-CIDR6" else type.label
            return "$label,$value,$target" + if (type == RuleType.IP_CIDR) ",no-resolve" else ""
        }
        val native = config.activeFeed?.clashRouting?.takeIf { config.mode == RoutingMode.RULE }
        var final = target(finalAction(config), config.activeFeed?.defaultTarget.takeIf { config.ruleFallback == RuleFallback.FEED })
        val subscriptionRules = if (native != null && native.rules.isNotEmpty()) buildList {
            val disabled = config.disabledFeedRuleSignatures
            for (line in native.rules) {
                val fields = clashFields(line)
                val kind = fields.first().uppercase()
                if (kind == "MATCH" || kind == "FINAL") {
                    if (config.ruleFallback == RuleFallback.FEED && fields.size == 2) {
                        final = if ("$kind," in disabled) "DIRECT" else resolve(fields[1]) ?: target(RuleAction.target(fields[1]), fields[1])
                    }
                    break
                }
                if (fields.size < 3) continue
                val type = RuleType.parse(kind)
                if ("$kind,${fields[1]}" in disabled || type != null && disabled.isNotEmpty() &&
                    runCatching { ruleSignature(type, fields[1]) in disabled }.getOrDefault(false)) continue
                val dest = fields[2]
                fields[2] = resolve(dest) ?: target(RuleAction.target(dest), dest)
                add(fields.joinToString(","))
            }
        } else config.enabledFeedRules().filter { it.type != RuleType.PROCESS_NAME }.map {
            rule(it.type, normalizeRule(it.type, it.value), target(it.action, it.target))
        }
        val rules = RuleEngine.lanRanges.map { rule(RuleType.IP_CIDR, it, "DIRECT") } +
            localSuffixes.map { "DOMAIN-SUFFIX,$it,DIRECT" } +
            bypassDomainRules(config.settings.proxyBypass).map { rule(it.first, it.second, "DIRECT") } +
            when (config.mode) {
                RoutingMode.DIRECT -> listOf("MATCH,DIRECT")
                RoutingMode.GLOBAL -> listOf("MATCH,$global")
                RoutingMode.RULE -> activeRules(config).map {
                    // A custom proxy target names a real group/node, never a built-in action.
                    rule(it.type, it.value, it.target?.let(alias::get) ?: target(it.action))
                } + subscriptionRules + "MATCH,$final"
            }
        val result = buildJsonObject {
            put("mixed-port", localPort); put("bind-address", "127.0.0.1"); put("allow-lan", false)
            put("external-controller", "127.0.0.1:$controllerPort"); put("secret", secret)
            put("mode", "rule"); put("log-level", "warning"); put("ipv6", true)
            put("unified-delay", true); put("tcp-concurrent", true)
            put("sniffer", native?.sanitizedSniffer() ?: defaultSniffer)
            putJsonObject("profile") { put("store-selected", true); put("store-fake-ip", false) }
            put("proxies", JsonArray(nodes.map { outbound(it, proxyTags.getValue(it.id), ::resolve) }))
            put("proxy-groups", JsonArray(compiledGroups)); put("rules", strings(rules))
            if (native != null && native.providers.isNotEmpty()) {
                put("rule-providers", JsonObject(native.sanitizedProviders().mapValues { (_, provider) ->
                    val name = provider.string("proxy") ?: return@mapValues provider
                    JsonObject(provider + ("proxy" to JsonPrimitive(resolve(name) ?: preferred)))
                }))
            }
            if (tunFd != null) {
                require(tunFd > 0)
                put("dns", native?.sanitizedDns()?.let { tunDns(it, ::resolve) } ?: defaultDns(preferred))
                putJsonObject("tun") {
                    put("enable", true); put("stack", "gvisor"); put("auto-route", false)
                    put("auto-detect-interface", false); put("file-descriptor", tunFd)
                    put("dns-hijack", strings(listOf("any:53"))); put("mtu", 1500)
                    put("inet4-address", strings(listOf("172.19.0.1/30")))
                    put("inet6-address", strings(listOf("fdfe:dcba:9876::1/126")))
                }
            }
        }
        return CompiledConfig(result.toString(), proxyTags, controls)
    }

    private val defaultSniffer = buildJsonObject {
        put("enable", true); put("parse-pure-ip", true)
        putJsonObject("sniff") {
            putJsonObject("HTTP") {
                putJsonArray("ports") { add(80); add("8080-8880") }
                put("override-destination", true)
            }
            for (protocol in listOf("TLS", "QUIC")) {
                putJsonObject(protocol) { putJsonArray("ports") { add(443); add(8443) } }
            }
        }
    }

    private val bootstrapDns = strings(listOf("223.5.5.5", "119.29.29.29"))
    private fun defaultDns(preferred: String) = buildJsonObject {
        put("enable", true); put("ipv6", true); put("enhanced-mode", "fake-ip")
        put("fake-ip-range", "198.18.0.1/16")
        put("fake-ip-filter", strings(listOf(
            "+.lan", "+.local", "+.msftconnecttest.com", "+.msftncsi.com", "captive.apple.com",
            "localhost.ptlogin2.qq.com", "+.stun.*.*", "+.stun.*.*.*", "ntp.*.com", "+.pool.ntp.org"
        )))
        put("respect-rules", true)
        put("default-nameserver", bootstrapDns)
        val local = strings(listOf("https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"))
        put("proxy-server-nameserver", local)
        put("direct-nameserver", local); put("direct-nameserver-follow-policy", true)
        put("nameserver", local)
        val detour = if (preferred == "DIRECT") "" else "#$preferred"
        put("fallback", strings(listOf("https://1.1.1.1/dns-query$detour", "https://8.8.8.8/dns-query$detour")))
        putJsonObject("fallback-filter") {
            put("geoip", true); put("geoip-code", "CN")
            put("ipcidr", strings(listOf("240.0.0.0/4", "0.0.0.0/32", "127.0.0.1/8")))
        }
    }

    private fun tunDns(dns: JsonObject, resolve: (String) -> String?): JsonObject {
        // Policy values may be one resolver or a list. Keep fragment options such as &disable-ipv6=true.
        fun remap(value: JsonElement): JsonElement = when (value) {
            is JsonArray -> JsonArray(value.map(::remap))
            is JsonObject -> JsonObject(value.mapValues { remap(it.value) })
            is JsonPrimitive -> {
                val server = value.content
                if ('#' !in server) value else {
                    val fragment = server.substringAfter('#').split('&').joinToString("&") { part ->
                        if ('=' in part) part else resolve(part) ?: part
                    }
                    JsonPrimitive(server.substringBefore('#') + "#" + fragment)
                }
            }
        }
        val fields = dns.toMutableMap()
        for (key in listOf("nameserver", "fallback", "nameserver-policy", "direct-nameserver",
            "proxy-server-nameserver", "proxy-server-nameserver-policy", "default-nameserver")) {
            dns[key]?.let { fields[key] = remap(it) }
        }
        if (dns.array("default-nameserver").isEmpty()) fields["default-nameserver"] = bootstrapDns
        if ((dns.bool("respect-rules") || "proxy-server-nameserver-policy" in dns) &&
            dns.array("proxy-server-nameserver").isEmpty()) fields["proxy-server-nameserver"] = bootstrapDns
        return JsonObject(fields)
    }

    private fun clashGroup(name: String, type: String, members: List<String>, url: String? = null,
                           interval: Int? = null, tolerance: Int? = null) = buildJsonObject {
        put("name", name); put("type", type); put("proxies", strings(members))
        url?.let { put("url", it) }; interval?.let { put("interval", it) }; tolerance?.let { put("tolerance", it) }
    }

    // Logical conditions contain commas of their own. Only split top-level
    // fields, keeping rule modifiers (e.g. no-resolve) intact.
    private fun clashFields(line: String): MutableList<String> {
        val fields = mutableListOf<String>()
        var start = 0
        var depth = 0
        line.forEachIndexed { index, c ->
            when (c) {
                '(' -> depth++
                ')' -> depth--
                ',' -> if (depth == 0) {
                    fields += line.substring(start, index).trim()
                    start = index + 1
                }
            }
        }
        fields += line.substring(start).trim()
        return fields
    }

    private fun outbound(input: ProxyProfile, tag: String, resolve: (String) -> String?): JsonObject {
        val profile = input.normalized()
        val raw = profileData(profile)
        val relay = (raw?.string("dialer-proxy") ?: raw?.string("detour"))?.takeIf(String::isNotBlank)
            ?.let { resolveRelay(profile, it, resolve) }
        if (profile.source == "clash" && raw?.string("server") != null && "server_port" !in raw) {
            return buildJsonObject {
                val basic = profile.protocolName in ProxyProfile.simpleProtocols
                raw.forEach { (key, value) ->
                    if (key in replacedClashKeys) return@forEach
                    if (basic && (key == "username" || key == "password")) return@forEach
                    put(key, value)
                }
                relay?.let { put("dialer-proxy", it) }
                put("name", tag)
                put("server", profile.upstreamIP.ifBlank { profile.host })
                put("port", profile.port)
                if (basic && profile.username.isNotEmpty()) {
                    put("username", profile.username)
                    put("password", profile.password)
                }
                if (profile.insecure) put("skip-cert-verify", true)
                if (profile.sni.isNotBlank() || profile.upstreamIP.isNotBlank() && profile.protocolName == "https") {
                    val key = if (profile.protocolName in setOf("vless", "vmess")) "servername" else "sni"
                    put(key, profile.sni.ifBlank { profile.host })
                }
            }
        }
        val data = raw ?: JsonObject(emptyMap())
        val tls = data.obj("tls")
        val transport = data.obj("transport")
        val kind = when (profile.protocolName) { "https" -> "http"; "socks" -> "socks5"; "shadowsocks" -> "ss"; else -> profile.protocolName }
        return buildJsonObject {
            put("name", tag); put("type", kind); put("server", profile.upstreamIP.ifBlank { profile.host }); put("port", profile.port)
            relay?.let { put("dialer-proxy", it) }
            put("udp", kind != "http")
            if (kind == "http" || kind == "socks5") {
                if (profile.username.isNotEmpty()) { put("username", profile.username); put("password", profile.password) }
            } else {
                for (key in listOf("uuid", "password", "flow", "plugin")) data[key]?.let { put(key, it) }
                data["alter_id"]?.let { put("alterId", it) }
                val cipher = if (kind == "ss") data["method"] else data["security"]
                cipher?.let { put("cipher", it) }
                data.string("plugin_opts")?.let { options ->
                    put("plugin-opts", buildJsonObject {
                        options.split(';').filter(String::isNotBlank).forEach {
                            if ('=' in it) put(it.substringBefore('='), it.substringAfter('=')) else put(it, true)
                        }
                    })
                }
                data["congestion_control"]?.let { put("congestion-controller", it) }
                data["udp_relay_mode"]?.let { put("udp-relay-mode", it) }
                data.obj("obfs")?.let { obfs ->
                    obfs["type"]?.let { put("obfs", it) }
                    obfs["password"]?.let { put("obfs-password", it) }
                }
            }
            if (profile.protocolName == "https" || tls?.bool("enabled") == true) {
                if (kind in setOf("http", "socks5", "vmess", "vless")) put("tls", true)
                put(if (kind in setOf("vmess", "vless")) "servername" else "sni",
                    profile.sni.ifBlank { tls?.string("server_name").orEmpty().ifBlank { profile.host } })
                put("skip-cert-verify", profile.insecure)
                tls?.get("alpn")?.let { put("alpn", it) }
                tls?.obj("utls")?.get("fingerprint")?.let { put("client-fingerprint", it) }
                tls?.obj("reality")?.takeIf { it.bool("enabled") }?.let { reality ->
                    putJsonObject("reality-opts") {
                        reality["public_key"]?.let { put("public-key", it) }
                        reality["short_id"]?.let { put("short-id", it) }
                    }
                }
            }
            transport?.string("type")?.let { network ->
                val type = if (network == "http") "h2" else network
                put("network", type)
                putJsonObject("$type-opts") {
                    transport["path"]?.let { put("path", it) }
                    transport["host"]?.let { put("host", it) }
                    transport["headers"]?.let { put("headers", it) }
                    transport["service_name"]?.let { put("grpc-service-name", it) }
                    transport["max_early_data"]?.let { put("max-early-data", it) }
                    transport["early_data_header_name"]?.let { put("early-data-header-name", it) }
                }
            }
        }
    }
}

object SingboxConfigCompiler {
    fun compile(config: AppConfig, controllerPort: Int, secret: String, localPort: Int = config.settings.httpPort,
                subscriptionJson: String? = null): CompiledConfig {
        require(controllerPort in 1..65535 && localPort in 1..65535 && secret.isNotBlank())
        val original = subscriptionJson?.let { objectJson(it).also { root ->
            root.obj("route")?.let(::validateOutboundReferences)
            root.obj("dns")?.let(::validateOutboundReferences)
        } }
        config.activeFeed?.let(config::validateRelayFilters)
        val nodes = config.profilesFor(ProxyEngine.SINGBOX)
        val groups = supportedGroups(config.groupsFor(ProxyEngine.SINGBOX).also(::validateGroupGraph), nodes)
        val tags = Tags()
        val groupTags = groups.associate { it.name to tags.get(it.name) }
        val proxyTags = nodes.associate { it.id to tags.get(it.name) }
        val direct = tags.get("flyxmesh-direct")
        val reject = tags.get("flyxmesh-reject")
        val alias = nodes.distinctBy { it.name }.associate { it.name to proxyTags.getValue(it.id) } + groupTags
        val originalBlocks = original?.array("outbounds").orEmpty().filterIsInstance<JsonObject>()
            .filter { it.string("type") == "block" }.mapNotNull { it.string("tag") }.toSet()
        fun resolve(name: String) = alias[name] ?: when (name) {
            "DIRECT", "COMPATIBLE", "PASS" -> direct
            "REJECT", "REJECT-DROP", in originalBlocks -> reject
            else -> null
        }
        val outbounds = mutableListOf(named("direct", direct), named("block", reject))
        outbounds += nodes.map { outbound(it, proxyTags.getValue(it.id), resolve = ::resolve) }
        val controls = mutableMapOf<String, GroupTarget>()
        for (group in groups) {
            val tag = groupTags.getValue(group.name)
            if (group.type == GroupKind.DIRECT) {
                outbounds += named("direct", tag)
                continue
            }
            val mappings = group.members.mapNotNull { name -> resolve(name)?.let { name to it } }.toMap()
            val members = mappings.values.distinct()
            val automatic = if (group.type in setOf(GroupKind.URLTEST, GroupKind.FALLBACK)) {
                tags.get("flyxmesh-auto-${stableID(group.name).take(10)}").also { automatic ->
                    outbounds += buildJsonObject {
                        put("type", "urltest"); put("tag", automatic); put("outbounds", strings(members))
                        put("url", group.testURL ?: config.testURL); put("interval", "${group.interval ?: 300}s")
                        group.tolerance?.let { put("tolerance", it) }
                    }
                }
            } else null
            val selected = config.groupSelections[group.name]?.let(mappings::get) ?: automatic ?: group.current?.let(mappings::get)
                ?: members.first()
            outbounds += buildJsonObject {
                put("type", "selector"); put("tag", tag)
                put("outbounds", strings((listOfNotNull(automatic) + members).distinct()))
                put("default", selected)
            }
            controls[group.name] = GroupTarget(tag, mappings, automatic)
        }
        val global = config.activeProfileFor(ProxyEngine.SINGBOX)?.id?.let(proxyTags::get) ?: direct
        val preferred = primaryGroupIn(groups, config.activeFeed)?.name?.let(groupTags::get) ?: global
        fun routeRule(type: RuleType, value: String, action: RuleAction, target: String? = null) = buildJsonObject {
            val key = when (type) {
                RuleType.DOMAIN -> "domain"; RuleType.DOMAIN_SUFFIX -> "domain_suffix"; RuleType.DOMAIN_KEYWORD -> "domain_keyword"
                RuleType.IP_CIDR -> "ip_cidr"; RuleType.PROCESS_NAME -> error("无法匹配进程名称")
            }
            put(key, if (type == RuleType.DOMAIN_SUFFIX) strings(listOf(value, ".$value")) else strings(listOf(value)))
            if (action == RuleAction.REJECT) put("action", "reject") else {
                put("action", "route"); put("outbound", if (action == RuleAction.DIRECT) direct else target?.let(::resolve) ?: preferred)
            }
        }
        val rules = mutableListOf(
            buildJsonObject { put("action", "sniff") },
            buildJsonObject { put("protocol", "dns"); put("action", "hijack-dns") },
            buildJsonObject { put("ip_cidr", strings(RuleEngine.lanRanges)); put("outbound", direct) },
            buildJsonObject { put("domain_suffix", strings(localSuffixes.map { ".$it" })); put("outbound", direct) }
        )
        rules += bypassDomainRules(config.settings.proxyBypass).map { routeRule(it.first, it.second, RuleAction.DIRECT) }
        rules += buildJsonObject { put("clash_mode", "direct"); put("outbound", direct) }
        rules += buildJsonObject { put("clash_mode", "global"); put("outbound", global) }
        rules += activeRules(config).map { routeRule(it.type, it.value, it.action, it.target?.takeIf(alias::containsKey)) }
        val originalRoute = original?.obj("route")
        val originalRules = originalRoute?.array("rules").orEmpty().filterIsInstance<JsonObject>()
        if (originalRules.isEmpty()) {
            rules += config.enabledFeedRules().filter { it.type != RuleType.PROCESS_NAME }.map {
                routeRule(it.type, normalizeRule(it.type, it.value), it.action, it.target)
            }
        } else {
            val disabled = config.disabledFeedRuleSignatures
            for (originalRule in originalRules) {
                val raw = withoutDisabledRuleValues(originalRule, disabled) ?: continue
                val outbound = raw.string("outbound")?.let { resolve(it) ?: preferred.takeIf { _ -> singboxRuleField(raw) != null } }
                if (raw.containsKey("outbound") && outbound == null) continue
                if ((raw.keys - setOf("action", "outbound")).isEmpty() && config.ruleFallback != RuleFallback.FEED) break
                rules += if (outbound != null) JsonObject(raw + ("outbound" to JsonPrimitive(outbound))) else raw
            }
        }
        val final = when (finalAction(config)) {
            RuleAction.DIRECT -> direct
            RuleAction.REJECT -> reject
            RuleAction.PROXY -> config.activeFeed?.defaultTarget?.takeIf { config.ruleFallback == RuleFallback.FEED }?.let(::resolve) ?: preferred
        }
        fun remapDetour(entry: JsonElement, key: String): JsonElement {
            if (entry !is JsonObject) return entry
            val tag = entry.string(key)?.let(::resolve) ?: return entry
            return JsonObject(entry + (key to JsonPrimitive(tag)))
        }
        val ruleSets = originalRoute?.array("rule_set").orEmpty()
        val dns = original?.obj("dns")?.takeIf { it.array("servers").isNotEmpty() }?.let { policy ->
            val servers = policy.array("servers").map { remapDetour(it, "detour") }
            JsonObject(policy + ("servers" to JsonArray(servers)))
        }
        val localDns = "flyxmesh-dns"
        val result = buildJsonObject {
            putJsonObject("log") { put("level", "warn") }
            put("inbounds", JsonArray(listOf(
                buildJsonObject {
                    put("type", "tun"); put("tag", "tun-in")
                    put("address", strings(listOf("172.19.0.1/30", "fdfe:dcba:9876::1/126")))
                    put("auto_route", true); put("strict_route", false); put("stack", "mixed"); put("mtu", 1500)
                },
                buildJsonObject { put("type", "mixed"); put("tag", "mixed-in"); put("listen", "127.0.0.1"); put("listen_port", localPort) }
            )))
            put("outbounds", JsonArray(outbounds))
            put("dns", dns ?: buildJsonObject {
                putJsonArray("servers") { add(named("local", localDns)) }
                put("final", localDns)
            })
            putJsonObject("route") {
                put("rules", JsonArray(rules)); put("final", final)
                if (ruleSets.isNotEmpty()) put("rule_set", JsonArray(ruleSets.map {
                    if (it is JsonObject && it.string("type") == "remote") remapDetour(it, "download_detour") else it
                }))
                put("default_domain_resolver", originalRoute?.get("default_domain_resolver") ?: JsonPrimitive(
                    dns?.string("final") ?: dns?.array("servers")?.firstOrNull()?.let { (it as? JsonObject)?.string("tag") } ?: localDns))
            }
            putJsonObject("experimental") {
                // libbox resolves its default cache.db under the app-private workingPath.
                if (ruleSets.isNotEmpty()) putJsonObject("cache_file") { put("enabled", true) }
                putJsonObject("clash_api") {
                    put("external_controller", "127.0.0.1:$controllerPort"); put("secret", secret)
                    put("default_mode", config.mode.name.lowercase())
                }
            }
        }
        val actions = outbounds.mapNotNull { entry ->
            val tag = entry.string("tag") ?: return@mapNotNull null
            tag to when (entry.string("type")) {
                "direct" -> RuleAction.DIRECT
                "block" -> RuleAction.REJECT
                "selector", "urltest", "dns" -> return@mapNotNull null
                else -> RuleAction.PROXY
            }
        }.toMap()
        return CompiledConfig(result.toString(), proxyTags, controls, actions)
    }

    fun outboundJSON(profile: ProxyProfile): String = outbound(profile, "proxy").toString()

    // A single outbound cannot be probed in isolation if it requires a
    // relay. Resolve only its selected chain for the temporary probe.
    fun diagnosticOutbounds(config: AppConfig, profile: ProxyProfile, liveMembers: Map<String, String> = emptyMap()): String {
        require(config.engine == ProxyEngine.SINGBOX && config.nodesByID[profile.id] == profile) { "节点已变化，请重新检测" }
        if (!profile.standalone) config.activeFeed?.let(config::validateRelayFilters)
        fun resolveMember(name: String): String {
            val seen = mutableSetOf<String>()
            var member = name
            while (true) {
                val group = config.groupsByName[member] ?: return member
                if (group.type == GroupKind.DIRECT) return "DIRECT"
                require(seen.add(member)) { "中转策略组存在循环" }
                member = config.selectedMember(group, liveMembers) ?: error("请先为中转策略组选择可用节点")
            }
        }
        val entries = mutableListOf<JsonObject>()
        val visited = mutableSetOf<String>()
        fun add(node: ProxyProfile, tag: String) {
            require(visited.add(node.id) && visited.size <= 32) { "中转链路循环或过长" }
            entries += outbound(node, tag) { relay ->
                val member = resolveMember(relay)
                val nextTag = "hop-${visited.size}"
                when {
                    member in config.nodesByName -> add(config.nodesByName.getValue(member), nextTag)
                    member in listOf("DIRECT", "COMPATIBLE", "PASS") && visited.size < 32 -> entries += named("direct", nextTag)
                    else -> return@outbound null
                }
                nextTag
            }
        }
        add(profile, "proxy")
        return JsonArray(entries).toString()
    }

    internal fun outbound(input: ProxyProfile, tag: String, resolve: (String) -> String? = { null }): JsonObject {
        val profile = input.normalized()
        val original = profileData(profile)
        val raw = if (profile.source == "clash" && original?.string("server") != null && "server_port" !in original) {
            clashToSingbox(profile, original)
        } else original
        return buildJsonObject {
            val basic = profile.protocolName in ProxyProfile.simpleProtocols
            raw?.forEach { (key, value) ->
                if (key in replacedSingboxKeys) return@forEach
                if (basic && (key == "username" || key == "password")) return@forEach
                put(key, value)
            }
            raw?.string("detour")?.takeIf(String::isNotBlank)?.let { put("detour", resolveRelay(profile, it, resolve)) }
            put("tag", tag)
            put("type", raw?.string("type") ?: when (profile.protocolName) {
                "https" -> "http"; "socks5" -> "socks"; "ss" -> "shadowsocks"; else -> profile.protocolName
            })
            if (profile.source != "singbox" || raw?.string("detour") == null || "server" in raw || "server_port" in raw) {
                put("server", profile.upstreamIP.ifBlank { profile.host }); put("server_port", profile.port)
            }
            if (basic) {
                if (profile.username.isNotEmpty()) { put("username", profile.username); put("password", profile.password) }
                if (profile.protocolName.startsWith("socks")) put("version", "5")
            }
            val tls = raw?.obj("tls")
            if (profile.protocolName == "https" || tls?.bool("enabled") == true) {
                putJsonObject("tls") {
                    tls?.forEach { (key, value) -> if (key != "insecure") put(key, value) }
                    put("enabled", true)
                    put("server_name", profile.sni.ifBlank { tls?.string("server_name").orEmpty().ifBlank { profile.host } })
                    if (profile.insecure) put("insecure", true)
                }
            }
        }
    }

    private fun clashToSingbox(profile: ProxyProfile, raw: JsonObject) = buildJsonObject {
        val kind = when (profile.protocolName) { "https" -> "http"; "socks5" -> "socks"; "ss" -> "shadowsocks"; else -> profile.protocolName }
        put("type", kind)
        raw["dialer-proxy"]?.let { put("detour", it) }
        for (key in listOf("uuid", "password", "flow", "plugin")) raw[key]?.let { put(key, it) }
        if (kind in setOf("vmess", "shadowsocks")) raw["cipher"]?.let { put(if (kind == "vmess") "security" else "method", it) }
        raw["alterId"]?.let { put("alter_id", it) }
        raw["congestion-controller"]?.let { put("congestion_control", it) }
        raw["udp-relay-mode"]?.let { put("udp_relay_mode", it) }
        val transport = raw.string("network")
        if (transport in setOf("ws", "grpc", "h2", "http", "httpupgrade")) {
            val opts = raw.obj("$transport-opts")
            putJsonObject("transport") {
                put("type", if (transport == "h2") "http" else transport.orEmpty())
                opts?.get("path")?.let { put("path", if (it is JsonArray) it.firstOrNull() ?: JsonPrimitive("/") else it) }
                opts?.get("headers")?.let { put("headers", it) }
                opts?.get("host")?.let { put("host", it) }
                opts?.get("grpc-service-name")?.let { put("service_name", it) }
                opts?.get("max-early-data")?.let { put("max_early_data", it) }
                opts?.get("early-data-header-name")?.let { put("early_data_header_name", it) }
            }
        }
        if (raw.bool("tls") || profile.protocolName in setOf("https", "trojan", "hysteria2", "anytls", "tuic")) {
            putJsonObject("tls") {
                put("enabled", true); put("insecure", raw.bool("skip-cert-verify"))
                put("server_name", profile.sni.ifBlank { profile.host })
                raw["alpn"]?.let { put("alpn", it) }
                raw["client-fingerprint"]?.let { putJsonObject("utls") { put("enabled", true); put("fingerprint", it) } }
                raw.obj("reality-opts")?.let { reality -> putJsonObject("reality") {
                    put("enabled", true); reality["public-key"]?.let { put("public_key", it) }
                    reality["short-id"]?.let { put("short_id", it) }
                } }
            }
        }
    }
}

object XrayConfigCompiler {
    fun compile(config: AppConfig, localPort: Int = config.settings.httpPort,
                socksPort: Int = config.settings.socksPort): CompiledConfig {
        require(localPort in 1..65535 && socksPort in 1..65535 && socksPort != localPort)
        val profiles = config.profilesFor(ProxyEngine.XRAY).mapNotNull { profile ->
            runCatching { profile to outbound(profile) }.getOrNull()
        }
        val tags = Tags(listOf("direct", "reject"))
        val proxyTags = profiles.associate { (profile, _) -> profile.id to tags.get(profile.name) }
        val byName = profiles.distinctBy { it.first.name }.associate { (profile, _) -> profile.name to proxyTags.getValue(profile.id) }
        val selected = config.activeProfileFor(ProxyEngine.XRAY)?.id?.let(proxyTags::get) ?: proxyTags.values.firstOrNull() ?: "direct"
        val groups = supportedGroups(config.groupsFor(ProxyEngine.XRAY).also(::validateGroupGraph), profiles.map { it.first })
            .associateBy { it.name }
        fun selection(name: String?, path: Set<String> = emptySet()): String? {
            if (name == null || name in path) return null
            if (name in setOf("DIRECT", "COMPATIBLE", "PASS")) return "direct"
            if (name in setOf("REJECT", "REJECT-DROP")) return "reject"
            val group = groups[name] ?: return byName[name]
            if (group.type == GroupKind.DIRECT) return "direct"
            val pinned = listOfNotNull(config.groupSelections[name], group.current)
                .firstOrNull { it in group.members }
            return (listOfNotNull(pinned) + group.members).firstNotNullOfOrNull { selection(it, path + name) }
        }
        val preferred = selection(primaryGroupIn(groups.values.toList(), config.activeFeed)?.name) ?: selected
        fun route(action: RuleAction, target: String? = null) = when (action) {
            RuleAction.DIRECT -> "direct"
            RuleAction.REJECT -> "reject"
            RuleAction.PROXY -> selection(target) ?: preferred
        }
        fun rule(type: RuleType, value: String, outbound: String) = buildJsonObject {
            put("type", "field"); put("outboundTag", outbound)
            when (type) {
                RuleType.DOMAIN -> put("domain", strings(listOf("full:$value")))
                RuleType.DOMAIN_SUFFIX -> put("domain", strings(listOf("domain:$value")))
                RuleType.DOMAIN_KEYWORD -> put("domain", strings(listOf(value)))
                RuleType.IP_CIDR -> put("ip", strings(listOf(value)))
                RuleType.PROCESS_NAME -> error("无法匹配进程名称")
            }
        }
        val rules = mutableListOf(
            buildJsonObject { put("type", "field"); put("ip", strings(RuleEngine.lanRanges)); put("outboundTag", "direct") },
            buildJsonObject { put("type", "field"); put("domain", strings(localSuffixes.map { "domain:$it" })); put("outboundTag", "direct") }
        )
        rules += bypassDomainRules(config.settings.proxyBypass).map { rule(it.first, it.second, "direct") }
        if (config.mode == RoutingMode.RULE) {
            rules += activeRules(config).map {
                val exit = it.target?.let { name -> if (name in groups) selection(name) else byName[name] }
                rule(it.type, it.value, exit ?: route(it.action))
            }
            rules += config.enabledFeedRules().filter { it.type != RuleType.PROCESS_NAME }.map {
                rule(it.type, normalizeRule(it.type, it.value), route(it.action, it.target))
            }
        }
        val final = when (config.mode) {
            RoutingMode.RULE -> route(finalAction(config), config.activeFeed?.defaultTarget.takeIf { config.ruleFallback == RuleFallback.FEED })
            RoutingMode.GLOBAL -> selected
            RoutingMode.DIRECT -> "direct"
        }
        rules += buildJsonObject { put("type", "field"); put("network", "tcp,udp"); put("outboundTag", final) }
        val result = buildJsonObject {
            putJsonObject("log") { put("loglevel", "warning"); put("access", "none") }
            put("inbounds", JsonArray(listOf(inbound("http", localPort), inbound("socks", socksPort))))
            put("outbounds", JsonArray(listOf(
                buildJsonObject { put("protocol", "freedom"); put("tag", "direct") },
                buildJsonObject { put("protocol", "blackhole"); put("tag", "reject") }
            ) + profiles.map { (profile, out) -> JsonObject(out + ("tag" to JsonPrimitive(proxyTags.getValue(profile.id)))) }))
            putJsonObject("routing") { put("domainStrategy", "AsIs"); put("rules", JsonArray(rules)) }
            putJsonObject("stats") {}
            putJsonObject("policy") { putJsonObject("system") { put("statsInboundUplink", true); put("statsInboundDownlink", true) } }
        }
        return CompiledConfig(result.toString(), proxyTags)
    }

    fun outboundJSON(profile: ProxyProfile): String = outbound(profile).toString()

    private fun inbound(kind: String, port: Int) = buildJsonObject {
        put("listen", "127.0.0.1"); put("port", port); put("protocol", kind); put("tag", kind)
        putJsonObject("settings") { if (kind == "socks") { put("auth", "noauth"); put("udp", true) } }
        putJsonObject("sniffing") { put("enabled", true); put("destOverride", strings(listOf("http", "tls"))); put("routeOnly", true) }
    }

    private fun outbound(input: ProxyProfile): JsonObject {
        val profile = input.normalized()
        val raw = SingboxConfigCompiler.outbound(profile, "proxy")
        val proto = raw.string("type")
        require(proto in setOf("http", "socks", "vless", "vmess", "trojan", "shadowsocks")) { "Xray 不支持此节点" }
        require(proto != "shadowsocks" || raw.string("plugin").isNullOrBlank()) { "Xray 不支持此 Shadowsocks 插件" }
        val options = query(profile.rawURI?.substringBefore('#')?.substringAfter('?', "").orEmpty())
        val tls = raw.obj("tls")
        val reality = tls?.obj("reality")
        val transport = raw.obj("transport")
        val security = if (reality?.bool("enabled") == true) "reality" else if (tls?.bool("enabled") == true) "tls" else ""
        val vlessEncryption = options["encryption"].orEmpty().ifBlank { "none" }
        require(security.isNotEmpty() || RuleEngine.isLocal(profile.host) ||
            !(proto == "trojan" || proto == "vless" && vlessEncryption == "none")) { "公网 VLESS 或 Trojan 需要加密" }
        return buildJsonObject {
            put("tag", "proxy"); put("protocol", proto.orEmpty())
            putJsonObject("settings") {
                // Xray accepts flattened outbound settings through the embedded config loader.
                put("address", profile.upstreamIP.ifBlank { profile.host }); put("port", profile.port)
                when (proto) {
                    "vless", "vmess" -> {
                        put("id", requireNotNull(raw.string("uuid")) { "缺少 UUID" })
                        if (proto == "vless") { put("encryption", vlessEncryption); put("flow", raw.string("flow").orEmpty()) }
                        else { put("alterId", raw.int("alter_id") ?: 0); put("security", raw.string("security") ?: "auto") }
                    }
                    "trojan", "shadowsocks" -> {
                        put("password", requireNotNull(raw.string("password")) { "缺少代理密码" })
                        if (proto == "shadowsocks") put("method", requireNotNull(raw.string("method")))
                    }
                    else -> if (profile.username.isNotEmpty()) { put("user", profile.username); put("pass", profile.password) }
                }
            }
            putJsonObject("streamSettings") {
                val network = transport?.string("type") ?: "tcp"
                require(network in setOf("tcp", "raw", "ws", "httpupgrade", "grpc", "xhttp", "splithttp")) { "Xray 不支持此传输方式" }
                put("network", network)
                put("security", security)
                if (network in setOf("ws", "httpupgrade", "xhttp", "splithttp")) {
                    val host = options["host"] ?: transport?.string("host") ?: transport?.obj("headers")?.string("Host")
                    val settings = if (network == "splithttp") "xhttpSettings" else "${network}Settings"
                    putJsonObject(settings) {
                        put("path", options["path"] ?: transport?.string("path") ?: "/")
                        host?.let { put("host", it) }
                        if (network in setOf("xhttp", "splithttp")) put("mode", options["mode"] ?: "auto")
                    }
                }
                if (network == "grpc") putJsonObject("grpcSettings") {
                    put("serviceName", transport?.string("service_name").orEmpty()); put("authority", options["authority"].orEmpty())
                    put("multiMode", options["mode"] == "multi")
                }
                val serverName = profile.sni.ifBlank { tls?.string("server_name").orEmpty().ifBlank { profile.host } }
                if (security == "tls") putJsonObject("tlsSettings") {
                    put("serverName", serverName)
                    tls?.get("alpn")?.let { put("alpn", it) }
                    tls?.obj("utls")?.get("fingerprint")?.let { put("fingerprint", it) }
                    options["pcs"]?.let { put("pinnedPeerCertSha256", it) }
                    options["vcn"]?.let { put("verifyPeerCertByName", it) }
                }
                if (security == "reality") putJsonObject("realitySettings") {
                    put("serverName", serverName); put("fingerprint", tls?.obj("utls")?.string("fingerprint") ?: "chrome")
                    put("publicKey", reality?.string("public_key").orEmpty()); put("shortId", reality?.string("short_id").orEmpty())
                    put("spiderX", options["spx"].orEmpty()); put("mldsa65Verify", options["pqv"].orEmpty())
                }
            }
        }
    }
}

private fun withoutDisabledRuleValues(rule: JsonObject, disabled: Set<String>): JsonObject? {
    if (disabled.isEmpty()) return rule
    if (rule.string("type") == "logical") {
        val children = rule.array("rules").filterIsInstance<JsonObject>()
        if (children.isEmpty()) return rule
        val remaining = children.mapNotNull { withoutDisabledRuleValues(it, disabled) }
        if (remaining == children) return rule
        if (remaining.isEmpty() || rule.bool("invert") || remaining.size != children.size && rule.string("mode") != "or") return null
        return JsonObject(rule + ("rules" to JsonArray(remaining)))
    }
    val (key, type) = singboxRuleField(rule) ?: return rule
    if (rule.string("action") !in setOf(null, "route", "reject")) return rule
    val values = rule.words(key).ifEmpty { listOfNotNull(rule.string(key)) }
    val remaining = values.filterNot { value -> runCatching { ruleSignature(type, value) }.getOrNull() in disabled }
    if (remaining.size == values.size) return rule
    if (remaining.isEmpty() || rule.bool("invert")) return null
    return JsonObject(rule + (key to strings(remaining)))
}

private fun named(type: String, tag: String) = buildJsonObject { put("type", type); put("tag", tag) }

private fun bypassDomainRules(value: String): List<Pair<RuleType, String>> = RuleEngine.bypassEntries(value).mapNotNull {
    val type = when {
        it.startsWith("*.") || it.startsWith('.') -> RuleType.DOMAIN_SUFFIX
        '/' in it || IPPrefix.parse(it) != null -> RuleType.IP_CIDR
        else -> RuleType.DOMAIN
    }
    runCatching { type to normalizeRule(type, it) }.getOrNull()
}
