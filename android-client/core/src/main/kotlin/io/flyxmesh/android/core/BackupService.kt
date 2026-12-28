package io.flyxmesh.android.core

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*
import java.net.URI
import java.time.OffsetDateTime
import java.time.Instant

object BackupService {
    private const val FORMAT = "flyxmesh-backup"
    const val LIMIT = 8 shl 20

    @Serializable
    private data class Feed(
        val name: String = "", val url: String? = null, val kind: String = "",
        @SerialName("auto_sync") val autoSync: Boolean = true,
        @SerialName("exclude_keywords") val excludeKeywords: List<String> = emptyList(),
        @SerialName("disabled_feed_rules") val disabledFeedRules: List<String> = emptyList(),
        val id: String? = null,
        @SerialName("use_subscription_dns") val useSubscriptionDNS: Boolean = false
    )

    @Serializable
    private data class Data(
        val engine: String,
        val mode: RoutingMode,
        val theme: String = "",
        @SerialName("delay_test_url") val delayTestURL: String? = null,
        @SerialName("auto_failover") val autoFailover: Boolean? = null,
        @SerialName("http_port") val httpPort: Int,
        @SerialName("socks_port") val socksPort: Int,
        @SerialName("allow_lan") val allowLAN: Boolean = false,
        @SerialName("custom_rules") val customRules: List<CustomRule> = emptyList(),
        @SerialName("rule_fallback") val ruleFallback: String = "",
        @SerialName("proxy_bypass") val proxyBypass: String = "",
        val hotkeys: Map<String, String>? = null,
        @SerialName("xray_groups") val xrayGroups: Map<String, String>? = null,
        val profiles: List<ProxyProfile>? = null,
        @SerialName("ios_profiles") val iosProfiles: List<ProxyProfile>? = null,
        val feeds: List<Feed>? = null,
        val perAppMode: PerAppMode = PerAppMode.OFF,
        val perAppPackages: List<String> = emptyList(),
        @SerialName("android_config") val androidConfig: AppConfig? = null,
        @SerialName("interrupt_on_switch") val interruptOnSwitch: Boolean = false,
        @SerialName("disabled_feed_rules") val disabledFeedRules: List<String> = emptyList()
    )

    @Serializable
    private data class Envelope(
        val format: String, val version: Int,
        @SerialName("exported_at") val exportedAt: String? = null,
        @SerialName("includes_secrets") val includesSecrets: Boolean = false,
        val data: Data
    )

    private val compactID = Regex("[0-9a-f]{32}")
    private val mobileID = Regex("(?i)[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")

    private fun offlineID(value: String) = when {
        value.matches(compactID) -> value
        value.matches(mobileID) -> value.lowercase().replace("-", "")
        else -> null
    }

    fun export(config: AppConfig, includeSecrets: Boolean = false): String =
        exportBytes(config, includeSecrets).decodeToString()

    fun exportBytes(config: AppConfig, includeSecrets: Boolean = false): ByteArray {
        val manual = config.profiles.filter { it.feed.isEmpty() }
        val data = Data(config.engine.name.lowercase(), config.mode, config.theme.name.lowercase().takeUnless { it == "system" }.orEmpty(),
            config.delayTestURL.takeIf { it.isNotBlank() && (includeSecrets || config.delayTarget?.hasQuery == false && '#' !in it) }, config.autoFailover.takeIf { it },
            config.settings.httpPort, config.settings.socksPort, config.settings.allowLAN, config.customRules,
            if (config.ruleFallback == RuleFallback.FEED) "" else config.ruleFallback.name.lowercase(),
            config.settings.proxyBypass, config.settings.hotkeys, config.xrayGroups.ifEmpty { null },
            manual.filter { it.protocolName in setOf("", "https") }.takeIf { includeSecrets && it.isNotEmpty() },
            manual.filterNot { it.protocolName in setOf("", "https") }.takeIf { includeSecrets && it.isNotEmpty() },
            if (includeSecrets) config.feeds.mapNotNull { feed ->
                if (!feed.url.isNullOrBlank()) Feed(feed.name, feed.url, if (feed.kind == "flyx") "flyx" else "mihomo",
                    feed.autoSync, feed.excludeKeywords, feed.disabledFeedRules)
                else if (feed.excludeKeywords.isNotEmpty() || feed.disabledFeedRules.isNotEmpty()) {
                    offlineID(feed.id)?.let { id ->
                        Feed(name = feed.name, id = id, kind = feed.kind, autoSync = false,
                            excludeKeywords = feed.excludeKeywords, disabledFeedRules = feed.disabledFeedRules)
                    }
                } else null
            }.ifEmpty { null } else null,
            config.perAppMode, config.perAppPackages.takeIf { includeSecrets }.orEmpty(),
            config.takeIf { includeSecrets }, config.interruptOnSwitch, config.disabledFeedRules)
        val safeData = if (includeSecrets) data else data.copy(perAppMode = PerAppMode.OFF)
        val bytes = flyxJson.encodeToString(Envelope(FORMAT, 1, Instant.now().toString(), includeSecrets, safeData)).encodeToByteArray()
        require(bytes.size <= LIMIT) { "备份超过 8 MiB" }
        return bytes
    }

    fun import(document: String, current: AppConfig = AppConfig(), onSkippedOffline: (Int) -> Unit = {}): AppConfig {
        val plan = preview(document, current)
        onSkippedOffline(plan.skippedOffline)
        return plan.applyTo(current)
    }

    fun preview(document: String, current: AppConfig, adjust: (AppConfig) -> AppConfig = { it }): BackupPlan {
        require(document.toByteArray().size <= LIMIT) { "备份超过 8 MiB" }
        val root = objectJson(document)
        if ("format" !in root) {
            require(root.keys.any { it in setOf("settings", "active", "feeds", "profiles", "groupSelections") }) { "无法识别备份" }
            val restored = validate(flyxJson.decodeFromJsonElement<AppConfig>(normalizeRawConfig(root)))
            return BackupPlan(current, restored, adjust, includesSecrets = true, replacesAll = true, legacy = true)
        }
        val body = root.obj("data") ?: error("备份缺少配置")
        val mapped = normalizedRulesField(body, "custom_rules")
        val envelope = flyxJson.decodeFromJsonElement<Envelope>(JsonObject(root + ("data" to mapped)))
        require(envelope.format == FORMAT && envelope.version == 1) { "不支持的备份版本" }
        val exportedAt = envelope.exportedAt?.let { OffsetDateTime.parse(it).toInstant() }
        val data = envelope.data
        require(envelope.includesSecrets || (data.profiles.isNullOrEmpty() && data.iosProfiles.isNullOrEmpty() &&
            data.feeds.isNullOrEmpty() && data.androidConfig == null)) { "脱敏备份包含节点或订阅" }
        validateProxyPorts(data.httpPort, data.socksPort)
        val importedRules = data.customRules
        val manual = data.profiles.orEmpty() + data.iosProfiles.orEmpty()
        require(manual.all { it.id.isNotEmpty() && it.feed.isEmpty() } && manual.map { it.id }.distinct().size == manual.size &&
            data.profiles.orEmpty().all { it.protocolName in setOf("", "https") }) { "备份包含无效或重复的手动节点" }
        val oldProfiles = current.profiles.associateBy { it.id }
        val incoming = manual.associate { node ->
            require(oldProfiles[node.id]?.feed.isNullOrEmpty() || data.androidConfig != null) { "手动节点 ID 与订阅节点冲突" }
            node.id to node.copy(source = "manual")
        }
        // A full Android snapshot replaces local feeds. A retired/invalid local URL must not block recovery.
        val feeds = if (data.androidConfig != null) mutableListOf() else current.feeds.toMutableList()
        val existing = mutableMapOf<URI, Int>()
        val offline = mutableMapOf<String, Int>()
        feeds.forEachIndexed { index, entry ->
            if (entry.url.isNullOrBlank()) offlineID(entry.id)?.let { offline[it] = index }
            else {
                val uri = subscriptionURI(entry.url)
                val link = if (entry.kind == "flyx") flyxURI(uri, "pxlocal") else uri
                existing.putIfAbsent(URI(link.toASCIIString()), index)
            }
        }
        val updated = mutableSetOf<Int>()
        val skipped = mutableSetOf<String>()
        for (feed in data.feeds.orEmpty()) {
            if (feed.url.isNullOrEmpty()) {
                val key = feed.id?.let(::offlineID)
                require(key != null && (feed.excludeKeywords.isNotEmpty() || feed.disabledFeedRules.isNotEmpty() ||
                    feed.useSubscriptionDNS)) { "无效的离线订阅设置" }
                val index = offline[key]
                if (index == null) skipped += key
                else if (feed.excludeKeywords.isNotEmpty() || feed.disabledFeedRules.isNotEmpty()) {
                    updated += index
                    feeds[index] = feeds[index].copy(excludeKeywords = feed.excludeKeywords, disabledFeedRules = feed.disabledFeedRules)
                }
                continue
            }
            var url = subscriptionURI(feed.url)
            val kind = when (feed.kind.lowercase()) {
                "", "auto" -> if (isFlyx(url)) "flyx" else "mihomo"
                "flyx" -> "flyx"
                "mihomo", "clash", "singbox", "xray", "base64" -> "mihomo"
                else -> error("不支持的订阅类型")
            }
            if (kind == "flyx") url = flyxURI(url, "pxlocal")
            val link = url.toASCIIString()
            val index = existing.putIfAbsent(URI(link), feeds.size)
            if (index == null) {
                feeds += SubscriptionFeed(stableID("subscription\u0000$link"), feed.name.ifBlank { url.host }, link, kind,
                    autoSync = feed.autoSync, excludeKeywords = feed.excludeKeywords, disabledFeedRules = feed.disabledFeedRules)
            } else {
                if (index < current.feeds.size) updated += index
                feeds[index] = feeds[index].copy(name = feed.name.ifBlank { feeds[index].name }, autoSync = feed.autoSync,
                    excludeKeywords = feed.excludeKeywords, disabledFeedRules = feed.disabledFeedRules)
            }
        }
        val base = data.androidConfig ?: current.copy(profiles = (oldProfiles + incoming).values.toList(), feeds = feeds,
            perAppMode = data.perAppMode, perAppPackages = data.perAppPackages)
        val restored = validate(base.copy(engine = ProxyEngine.entries.find { it.name.equals(data.engine, true) } ?: ProxyEngine.HTTPS,
            mode = data.mode, theme = ThemePreference.entries.find { it.name.equals(data.theme, true) } ?: ThemePreference.SYSTEM,
            delayTestURL = data.delayTestURL.orEmpty(), autoFailover = data.autoFailover ?: false, customRules = importedRules,
            interruptOnSwitch = data.interruptOnSwitch, disabledFeedRules = data.disabledFeedRules,
            settings = ProxySettings(data.httpPort, data.socksPort, data.allowLAN, data.proxyBypass, data.hotkeys.orEmpty()),
            ruleFallback = when (data.ruleFallback) { "direct" -> RuleFallback.DIRECT; "proxy" -> RuleFallback.PROXY; "", "auto" -> RuleFallback.FEED
                else -> error("无效的默认路由动作") }, xrayGroups = data.xrayGroups.orEmpty()))
        val replace = data.androidConfig != null
        return BackupPlan(current, restored, adjust, envelope.includesSecrets, exportedAt, replacesAll = replace,
            skippedOffline = if (replace) 0 else skipped.size, feedsUpdated = if (replace) 0 else updated.size,
            manualUpdated = if (replace) 0 else incoming.keys.count { it in oldProfiles },
            hasDesktopDNS = data.feeds.orEmpty().any { it.useSubscriptionDNS })
    }

    private fun normalizedRulesField(root: JsonObject, key: String): JsonObject {
        val raw = root[key] as? JsonArray ?: return root
        val rules = raw.map { value ->
            val entry = value.jsonObject
            val type = RuleType.parse(entry.string("type").orEmpty()) ?: error("无效的规则类型")
            val action = entry.string("action").orEmpty().lowercase()
            require(action in setOf("proxy", "direct", "reject", "block", "代理", "直连", "拒绝")) { "无效的规则动作" }
            flyxJson.encodeToJsonElement(CustomRule(entry.string("id").orEmpty(), type, entry.string("value").orEmpty(),
                RuleAction.target(action), entry.bool("enabled"), entry.string("target")))
        }
        return JsonObject(root + (key to JsonArray(rules)))
    }

    private fun normalizeRawConfig(input: JsonObject): JsonObject {
        if ("http_port" !in input && "socks_port" !in input && "custom_rules" !in input) {
            return normalizedRulesField(normalizedRulesField(input, "rules"), "customRules")
        }
        val settings = input.obj("settings").orEmpty()
        val renames = mapOf("delay_test_url" to "delayTestURL", "auto_failover" to "autoFailover",
            "custom_rules" to "customRules", "rule_fallback" to "ruleFallback", "xray_groups" to "xrayGroups")
        val values = input.toMutableMap()
        for ((desktop, shared) in renames) input[desktop]?.let { values[shared] = it }
        values["settings"] = JsonObject(settings + input.filterKeys { it in setOf("http_port", "socks_port", "allow_lan") })
        values.remove("rules")
        if (input.string("rule_fallback") == "auto") values["ruleFallback"] = JsonPrimitive("")
        val feed = when (input.string("engine")) {
            "mihomo" -> input.string("mihomo_feed")
            "singbox" -> input.string("singbox_feed")
            else -> null
        }
        feed?.takeIf(String::isNotBlank)?.let { values["activeFeedID"] = JsonPrimitive(it) }
        if (input.string("engine") == "xray") input["xray_active"]?.let { values["active"] = it }
        values["feeds"] = JsonArray(input.array("feeds").map { item ->
            val original = item.jsonObject
            val fields = original.toMutableMap()
            for (key in listOf("synced_at", "attempted_at")) {
                val timestamp = original.string(key) ?: continue
                val parsed = runCatching { OffsetDateTime.parse(timestamp).toInstant() }.getOrNull()
                if (parsed == null || parsed.epochSecond < -978307200) fields.remove(key)
                else fields[key] = JsonPrimitive(parsed.epochSecond - 978307200 + parsed.nano / 1_000_000_000.0)
            }
            JsonObject(fields)
        })
        return normalizedRulesField(JsonObject(values), "customRules")
    }

    fun validate(config: AppConfig): AppConfig {
        require(config.version in 1..2) { "不支持的配置版本" }
        validateProxyPorts(config.settings.httpPort, config.settings.socksPort)
        val feeds = config.feeds.map { feed ->
            require(feed.id.isNotBlank() && feed.name.isNotBlank()) { "无效的订阅" }
            val link = feed.url?.takeIf { it.isNotBlank() }
            link?.let(::subscriptionURI)
            validateGroupGraph(feed.groups)
            feed.clashGroups?.let(::validateGroupGraph)
            feed.clashRouting?.sanitizedProviders()
            feed.copy(url = link, rules = feed.rules.map { it.copy(value = normalizeRule(it.type, it.value)) },
                excludeKeywords = NodeExclusions.normalize(feed.excludeKeywords))
        }
        require(feeds.distinctBy { it.id }.size == feeds.size) { "订阅 ID 重复" }
        val feedIDs = feeds.map { it.id }.toSet()
        val nodes = config.profiles.map { input ->
            require(input.feed.isEmpty() || input.feed in feedIDs) { "节点所属订阅不存在" }
            input.outboundJSON?.let { validateOutboundReferences(objectJson(unbase64(it))) }
            input.normalized().let { if (it.id.isBlank()) it.copy(id = ProxyProfile.newID()) else it }
        }
        require(nodes.distinctBy { it.id }.size == nodes.size) { "节点 ID 重复" }
        val bypass = normalizeProxyBypass(config.settings.proxyBypass)
        val rules = config.customRules.map(CustomRule::normalized)
        val ruleIDs = mutableSetOf<String>()
        val normalizedRules = rules.map { rule ->
            if (rule.id.isNotBlank() && ruleIDs.add(rule.id)) rule else rule.copy(id = ProxyProfile.newID())
        }
        val packages = config.perAppPackages.distinct()
        require(packages.size <= 10000 && packages.all { it.matches(Regex("[A-Za-z0-9_]+(?:\\.[A-Za-z0-9_]+)*")) }) { "无效的应用包名" }
        return config.copy(feeds = feeds, profiles = nodes, customRules = normalizedRules, perAppPackages = packages,
            delayTestURL = normalizeDelayURL(config.delayTestURL),
            settings = config.settings.copy(proxyBypass = bypass)).migrated().also { validated ->
                validated.feeds.forEach(validated::validateRelayFilters)
            }
    }

    fun normalizeDelayURL(value: String): String = DelayTarget.parse(value).value
}
