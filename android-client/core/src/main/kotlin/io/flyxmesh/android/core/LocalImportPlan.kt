package io.flyxmesh.android.core

// A reviewed document lives in memory only. It is never put into a saved
// instance bundle, serialized UI state, log or clipboard preview.
class LocalImportPlan private constructor(
    private val source: AppConfig,
    private val nodes: List<ProxyProfile>,
    val subscription: SubscriptionImport? = null,
    val format: SubscriptionFormat? = null,
    val repeated: Int = 0,
    val existing: Int = 0,
    val invalid: Int = 0,
    val subscriptionLinks: Int = 0,
    val alreadyImported: Boolean = false,
    val renamed: Boolean = false
) {
    val count = nodes.size
    val engine = source.engine
    val compatible = nodes.count { it.compatible(engine) }
    val insecure = nodes.count { it.insecure }
    val canSave = !alreadyImported && (subscription != null || count > 0)
    val canActivate = canSave && compatible > 0 && source.activeFeedID != subscription?.feed?.id
    val activateInitially = canActivate && source.activeFeedID == null && source.activeProfiles.isEmpty()
    val protocols = nodes.groupingBy {
        when (val name = it.protocolName.lowercase()) {
            "shadowsocks" -> "SS"
            in known -> name.uppercase()
            else -> "其他"
        }
    }.eachCount().entries.sortedWith(compareByDescending<Map.Entry<String, Int>> { it.value }.thenBy { it.key })
        .joinToString(" · ") { "${it.key} ${it.value}" }

    fun isCurrent(config: AppConfig) = config === source || config == source

    fun applying(config: AppConfig, activate: Boolean): AppConfig {
        require(isCurrent(config)) { "配置已变化，请重新预览" }
        require(canSave) { "没有可新增的内容" }
        val next = if (subscription == null) config.copy(profiles = config.profiles + nodes) else {
            require(config.feeds.none { it.id == subscription.feed.id }) { "订阅已变化，请重新预览" }
            subscription.apply(config, activateOnFirstImport = false)
        }
        return when {
            canActivate && activate -> next.activateFeed(subscription?.feed?.id)
            subscription == null && next.activeFeedID == null && next.active.isEmpty() -> next.activateFeed(null)
            else -> next
        }
    }

    companion object {
        private val known = setOf("http", "https", "socks", "socks5", "vless", "vmess", "ss", "trojan", "tuic",
            "shadowtls", "anytls", "snell", "hysteria", "hysteria2", "wireguard", "ssh")
        private val sensitiveLabel = Regex("""(?i)[?@/\\\p{Cc}\p{Cf}]|(?:token|password|secret|passwd|sig(?:nature)?|api[-_]?key|access[-_]?key)\s*[:=]|[a-z0-9_-]{32,}""")

        fun shares(text: String, source: AppConfig): LocalImportPlan {
            require(text.toByteArray().size <= 8 shl 20) { "分享内容不能超过 8 MiB" }
            val saved = source.profiles.mapTo(hashSetOf()) { it.id }
            val seen = hashSetOf<String>()
            val nodes = mutableListOf<ProxyProfile>()
            var repeated = 0
            var existing = 0
            var invalid = 0
            var subscriptions = 0
            for (line in ShareURIParser.lines(text)) {
                if (line.length > 16_384) { invalid++; continue }
                if (ShareURIParser.isSubscription(line)) { subscriptions++; continue }
                val node = runCatching { ShareURIParser.parse(line) }.getOrNull()
                when {
                    node == null -> invalid++
                    !seen.add(node.id) -> repeated++
                    node.id in saved -> existing++
                    else -> nodes += node
                }
            }
            require(seen.isNotEmpty() || subscriptions > 0) { "未识别到节点。请粘贴分享链接或 Base64，每条链接单独一行。" }
            return LocalImportPlan(source, nodes, repeated = repeated, existing = existing, invalid = invalid,
                subscriptionLinks = subscriptions)
        }

        fun offline(text: String, source: AppConfig, format: SubscriptionFormat? = null, name: String = "",
                    cached: (String, SubscriptionFormat) -> String? = { _, _ -> null }): LocalImportPlan {
            val size = text.toByteArray().size
            require(size <= 8 shl 20) { "订阅内容不能超过 8 MiB" }
            val result = try { SubscriptionService().importOffline(text, format) }
            catch (error: ShareURIParser.SubscriptionAddress) { throw error }
            catch (_: Exception) { throw IllegalArgumentException("未识别到完整配置，请核对文件内容和订阅格式。") }
            val kind = result.bodies.keys.single()
            require(size <= kind.limit) { "文件超过此格式的大小限制" }
            val trimmed = text.trim()
            val same = source.feeds.any {
                it.url.isNullOrEmpty() && it.kind == result.feed.kind && cached(it.id, kind)?.trim() == trimmed
            }
            val used = source.feeds.mapTo(hashSetOf()) { it.name.trim().lowercase() }
            val label = name.trim().ifBlank { result.feed.name.trim() }
            val base = label.takeUnless { it.length > 80 || it.isBlank() || sensitiveLabel.containsMatchIn(it) } ?: "离线订阅"
            var proposed = base
            var number = 2
            while (proposed.lowercase() in used) proposed = "$base ${number++}"
            val imported = result.copy(feed = result.feed.copy(name = proposed))
            return LocalImportPlan(source, imported.profiles, imported, kind,
                alreadyImported = same, renamed = proposed != base)
        }
    }
}
