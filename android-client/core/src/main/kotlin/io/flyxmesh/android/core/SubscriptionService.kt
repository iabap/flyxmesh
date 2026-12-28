package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.ConnectException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException
import java.net.Proxy
import java.net.URI
import java.net.URLEncoder
import java.util.concurrent.Callable
import java.util.concurrent.Executors

enum class SubscriptionFormat(val key: String, val label: String, val agent: String, val limit: Int = 8 shl 20) {
    PXLOCAL("pxlocal", "FLYX", "PxLocal/1", 2 shl 20),
    CLASH("clash", "Clash YAML", "FlyxMesh/1 Mihomo"),
    SINGBOX("singbox", "sing-box JSON", "FlyxMesh/1 sing-box/1.14.7"),
    BASE64("base64", "分享链接 / Base64", "FlyxMesh/1 Mihomo")
}

data class SubscriptionImport(
    val feed: SubscriptionFeed,
    val profiles: List<ProxyProfile>,
    val bodies: Map<SubscriptionFormat, String> = emptyMap(),
    val formatErrors: Map<SubscriptionFormat, String> = emptyMap()
) {
    private val warning get() = formatErrors.values.joinToString("；").ifEmpty { null }

    // A failed variant is not evidence that its nodes were withdrawn. Keep
    // the previous snapshot (including pins and group metadata) as a unit.
    fun refreshFailure(config: AppConfig, cached: (SubscriptionFormat) -> Boolean = { false }): String? {
        if (formatErrors.isEmpty()) return null
        val existing = config.feeds.find { it.id == feed.id } ?: return null
        val sources = config.profiles.filter { it.feed == feed.id }.map { it.source }.toSet()
        val missing = formatErrors.keys.any {
            cached(it) || when (it) {
                SubscriptionFormat.BASE64 -> "xray" in sources || "share" in sources
                SubscriptionFormat.CLASH -> "clash" in sources || existing.clashGroups != null || existing.clashRouting != null
                SubscriptionFormat.SINGBOX -> "singbox" in sources || existing.groups.isNotEmpty()
                SubscriptionFormat.PXLOCAL -> true
            }
        }
        return if (missing || profiles.isEmpty() && sources.isNotEmpty()) "$warning，已保留上次成功的订阅" else null
    }

    fun apply(config: AppConfig, activateOnFirstImport: Boolean = true,
              onReplacement: ((Map<String, String>) -> Unit)? = null): AppConfig {
        val existing = config.feeds.find { it.id == feed.id }
        val now = swiftDateNow()
        refreshFailure(config)?.let { message ->
            return config.copy(feeds = config.feeds.map {
                if (it.id == feed.id) it.copy(attemptedAt = now, syncError = message) else it
            })
        }
        val updatedFeed = feed.copy(autoSync = existing?.autoSync ?: feed.autoSync, syncedAt = now,
            attemptedAt = now, syncError = warning, excludeKeywords = existing?.excludeKeywords ?: feed.excludeKeywords,
            disabledFeedRules = existing?.disabledFeedRules ?: feed.disabledFeedRules)
        val previous = config.profiles.filter { it.feed == feed.id }
        val origins = previousIndices(previous)
        val replacements = mutableMapOf<String, String>()
        val updatedProfiles = profiles.mapIndexed { i, node ->
            val old = previous.getOrNull(origins[i]) ?: return@mapIndexed node
            if (old.id != node.id) replacements[old.id] = node.id
            if (old.upstreamIP.isEmpty() || old.upstreamIP == node.upstreamIP) node else node.copy(upstreamIP = old.upstreamIP)
        }
        val stored = config.sourceSelections.mapValues { (id, selection) ->
            if (id == feed.id) selection.copy(nodeID = replacements[selection.nodeID] ?: selection.nodeID) else selection
        }
        val next = config.copy(feeds = if (existing == null) config.feeds + updatedFeed
            else config.feeds.map { if (it.id == feed.id) updatedFeed else it },
            profiles = config.profiles.filterNot { it.feed == feed.id } + updatedProfiles,
            active = if (config.activeFeedID == feed.id) replacements[config.active] ?: config.active else config.active,
            sourceSelections = stored)
        next.validateRelayFilters(updatedFeed)
        val activated = when {
            config.hasNoSources && activateOnFirstImport -> next.activateFeed(feed.id)
            next.activeFeedID == feed.id -> next.activateFeed(feed.id)
            else -> next
        }
        if (replacements.isNotEmpty()) onReplacement?.invoke(replacements)
        if (existing == null || feed.url == null) return activated
        val oldNames = previous.mapTo(mutableSetOf()) { it.name }
        val newNames = updatedProfiles.mapTo(mutableSetOf()) { it.name }
        val added = (newNames - oldNames).sorted()
        val removed = (oldNames - newNames).sorted()
        val changes = SubscriptionNodeChanges(added, removed).takeIf { added.isNotEmpty() || removed.isNotEmpty() }
        val summary = buildString {
            append(if (changes == null) "节点名单无变化" else "新增 ${added.size} · 移除 ${removed.size}")
            if (config.activeFeedID == feed.id && config.mode != RoutingMode.DIRECT) {
                val before = config.displayedNode()
                val after = activated.displayedNode()
                if (after != before) append(" · 保存的节点选择：${before ?: "未选定"} → ${after ?: "未选定"}")
            }
        }
        return activated.copy(feeds = activated.feeds.map {
            if (it.id == feed.id) it.copy(syncSummary = summary, syncNodeChanges = changes) else it
        })
    }

    private data class Endpoint(val name: String, val host: String, val port: Int, val sni: String,
                                val protocol: String, val source: String?) {
        constructor(node: ProxyProfile, legacy: Boolean) : this(
            node.name, node.host, node.port, node.sni, node.protocolName, if (legacy) null else node.source
        )
    }

    // IDs win. After a credential rotation, only a one-to-one match in both
    // snapshots may inherit a pin, a saved selection or a favorite.
    private fun previousIndices(previous: List<ProxyProfile>): IntArray {
        val missing = -1
        val matches = IntArray(profiles.size) { missing }
        if (previous.isEmpty()) return matches
        val byID = previous.indices.associateBy { previous[it].id }
        val claimed = BooleanArray(previous.size)
        profiles.forEachIndexed { i, node ->
            val old = byID[node.id] ?: return@forEachIndexed
            claimed[old] = true
            matches[i] = old
        }
        if (missing !in matches || claimed.all { it }) return matches

        fun match(legacy: Boolean) {
            val origins = HashMap<Endpoint, Int>(previous.size)
            previous.forEachIndexed { i, node ->
                val key = Endpoint(node, legacy)
                if (origins.put(key, i) != null) origins[key] = missing
            }
            val destinations = IntArray(previous.size) { missing }
            profiles.forEachIndexed { i, node ->
                val old = origins[Endpoint(node, legacy)] ?: return@forEachIndexed
                if (old == missing || claimed[old] || legacy && previous[old].source != "share") return@forEachIndexed
                destinations[old] = if (destinations[old] == missing) i else -2
            }
            destinations.forEachIndexed { old, i ->
                if (i >= 0 && matches[i] == missing) {
                    matches[i] = old
                    claimed[old] = true
                }
            }
        }
        match(legacy = false)
        if (missing in matches && previous.any { it.source == "share" }) match(legacy = true)
        return matches
    }
}

class SubscriptionService(private val transfer: HttpCancellation? = null) {
    private class AccessDenied(status: Int) : IllegalStateException(statusMessage(status))
    private data class Download(val body: String, val headers: Map<String, String>)
    private data class Variant(val download: Download, val parsed: ParsedSubscription)

    fun pull(link: String, format: SubscriptionFormat? = null, existing: SubscriptionFeed? = null): SubscriptionImport {
        transfer?.ensureActive()
        try {
            return pullOnce(link, format, existing).also { transfer?.ensureActive() }
        } catch (error: Exception) {
            transfer?.ensureActive()
            throw error
        }
    }

    private fun pullOnce(link: String, format: SubscriptionFormat?, existing: SubscriptionFeed?): SubscriptionImport {
        val source = subscriptionURI(link)
        if (format == SubscriptionFormat.PXLOCAL || existing?.kind == "flyx" || isFlyx(source)) {
            val pool = Executors.newFixedThreadPool(SubscriptionFormat.entries.size)
            try {
                val requests = SubscriptionFormat.entries.associateWith { variant ->
                    pool.submit(Callable {
                        val response = download(flyxURI(source, variant.key), variant, true)
                        transfer?.ensureActive()
                        val parsed = parse(response.body, variant, response.headers, flyx = true)
                        Variant(response, parsed)
                    })
                }
                val primary = try {
                    requests.getValue(SubscriptionFormat.PXLOCAL).get()
                } catch (error: java.util.concurrent.ExecutionException) {
                    throw (error.cause ?: error)
                }
                val variants = mutableMapOf(SubscriptionFormat.PXLOCAL to primary)
                val errors = mutableMapOf<SubscriptionFormat, String>()
                requests.filterKeys { it != SubscriptionFormat.PXLOCAL }.forEach { (variant, task) ->
                    try {
                        variants[variant] = task.get()
                    } catch (error: java.util.concurrent.ExecutionException) {
                        val cause = error.cause
                        if (cause is AccessDenied) throw cause
                        errors[variant] = "无法加载 ${variant.label} 格式"
                    }
                }
                val clash = variants[SubscriptionFormat.CLASH]?.parsed
                val singbox = variants[SubscriptionFormat.SINGBOX]?.parsed
                val share = variants[SubscriptionFormat.BASE64]?.parsed
                val original = primary.parsed
                val routing = listOfNotNull(singbox, clash).firstOrNull { it.defaultAction != null }
                val merged = original.copy(profiles = original.profiles + clash?.profiles.orEmpty() + singbox?.profiles.orEmpty() +
                    share?.profiles.orEmpty(), groups = singbox?.groups.orEmpty(), clashRouting = clash?.clashRouting,
                    rules = original.rules.ifEmpty { listOfNotNull(singbox, clash).firstOrNull { it.rules.isNotEmpty() }?.rules.orEmpty() },
                    defaultAction = original.defaultAction ?: routing?.defaultAction,
                    defaultTarget = original.defaultTarget ?: routing?.defaultTarget,
                    meta = original.meta ?: singbox?.meta ?: clash?.meta ?: share?.meta)
                return assemble(merged, variants.mapValues { it.value.download.body }, "flyx",
                    flyxURI(source, "pxlocal").toASCIIString(), source.host, existing, errors, clash?.groups)
            } finally {
                pool.shutdownNow()
            }
        }
        val response = download(source, format ?: SubscriptionFormat.CLASH, false)
        val identifiedFlyx = response.headers["x-flyxmesh-subscription"] == "1"
        val detected = format ?: if (identifiedFlyx) SubscriptionFormat.PXLOCAL else detect(response.body)
        if (detected == SubscriptionFormat.PXLOCAL) {
            try {
                return pull(source.toASCIIString(), SubscriptionFormat.PXLOCAL, existing)
            } catch (error: Exception) {
                transfer?.ensureActive()
                if (existing != null || error is AccessDenied) throw error
                val parsed = parse(response.body, detected, response.headers)
                val errors = SubscriptionFormat.entries.filterNot { it == detected }.associateWith { "无法加载 ${it.label} 格式" }
                return assemble(parsed, mapOf(detected to response.body), "flyx", source.toASCIIString(), source.host, null, errors)
            }
        }
        val parsed = parse(response.body, detected, response.headers)
        return assemble(parsed, mapOf(detected to response.body), detected.key, source.toASCIIString(), source.host, existing)
    }

    fun importOffline(document: String, format: SubscriptionFormat? = null, name: String = "离线订阅"): SubscriptionImport {
        require(document.toByteArray().size <= 8 shl 20) { "订阅超过 8 MiB" }
        val detected = format ?: detect(document)
        if (detected == SubscriptionFormat.BASE64 && ShareURIParser.lines(document).any(ShareURIParser::isSubscription)) {
            throw ShareURIParser.SubscriptionAddress()
        }
        return assemble(parse(document, detected, emptyMap()), mapOf(detected to document),
            if (detected == SubscriptionFormat.PXLOCAL) "flyx" else detected.key, null, name, null)
    }

    fun detect(document: String): SubscriptionFormat {
        val text = document.trim().trimStart('\uFEFF')
        return when {
            text.startsWith('{') -> {
                val root = objectJson(text)
                when {
                    "outbounds" in root -> SubscriptionFormat.SINGBOX
                    "nodes" in root || "profiles" in root -> SubscriptionFormat.PXLOCAL
                    else -> error("无法识别 JSON 订阅")
                }
            }
            Regex("(?m)^\\s*(?:proxies|proxy-groups|proxy-providers|rule-providers|rules)\\s*:").containsMatchIn(text) ->
                SubscriptionFormat.CLASH
            else -> SubscriptionFormat.BASE64
        }
    }

    private fun parse(body: String, format: SubscriptionFormat, headers: Map<String, String>, flyx: Boolean = false): ParsedSubscription {
        require(body.toByteArray().size <= format.limit) { "订阅超过大小限制" }
        val parsed = when (format) {
            SubscriptionFormat.PXLOCAL -> parseFlyx(body)
            SubscriptionFormat.CLASH -> ClashYAMLParser.parse(body)
            SubscriptionFormat.SINGBOX -> SingboxJSONParser.parse(body)
            SubscriptionFormat.BASE64 -> ParsedSubscription(profiles = ShareURIParser.parseList(body, flyx).map { it.copy(source = "xray") })
        }
        return parsed.copy(name = parsed.name.ifBlank { contentDispositionName(headers["content-disposition"]).orEmpty() },
            meta = withQuota(parsed.meta, headers))
    }

    private fun parseFlyx(body: String): ParsedSubscription {
        val root = objectJson(body)
        require(!root.containsKey("version") || root.int("version") == 1) { "不支持的 FLYX 订阅版本" }
        val entries = (root["nodes"] ?: root["profiles"]) as? JsonArray ?: error("FLYX 订阅缺少节点")
        val nodes = entries.map { entry ->
            val fields = entry.jsonObject
            val data = if ("host" in fields) fields else JsonObject(fields + ("host" to (fields["server"] ?: JsonNull)))
            val profile = flyxJson.decodeFromJsonElement<ProxyProfile>(data).normalized()
            profile.copy(source = "flyx", id = profile.id.ifBlank {
                stableID(listOf(profile.host, profile.port, profile.sni, profile.username).joinToString("\u0000"))
            })
        }
        val meta = root.obj("subscription")?.let { flyxJson.decodeFromJsonElement<SubscriptionMeta>(it) }
        val notices = root.words("notices")
        val rawRules = root.array("rules").ifEmpty { root.string("rules")?.lines()?.map(::JsonPrimitive).orEmpty() }
        val (rules, final) = parseFeedRules(rawRules)
        val target = final ?: root.string("rule_fallback") ?: root.string("default_action")
        return ParsedSubscription(root.string("name").orEmpty(), nodes,
            if (notices.isEmpty()) meta else (meta ?: SubscriptionMeta()).copy(notices = meta?.notices.orEmpty() + notices),
            rules = rules, defaultAction = target?.takeIf(String::isNotBlank)?.let(RuleAction::target), defaultTarget = target)
    }

    private fun assemble(parsed: ParsedSubscription, bodies: Map<SubscriptionFormat, String>, kind: String,
                         url: String?, name: String, existing: SubscriptionFeed?,
                         errors: Map<SubscriptionFormat, String> = emptyMap(), clashGroups: List<PolicyGroup>? = null): SubscriptionImport {
        val id = existing?.id ?: url?.let { stableID("subscription\u0000$it") } ?: ProxyProfile.newID()
        val groups = parsed.groups
        val feed = SubscriptionFeed(id, parsed.name.ifBlank { name }, url, kind, parsed.meta, existing?.autoSync ?: (url != null),
            groups = groups, clashGroups = clashGroups ?: groups.takeIf { kind == "clash" }, rules = parsed.rules,
            defaultAction = parsed.defaultAction, defaultTarget = parsed.defaultTarget, clashRouting = parsed.clashRouting)
        return SubscriptionImport(feed, parsed.profiles.map { node ->
            node.copy(feed = id, id = stableID(listOf(id, node.source, node.id).joinToString("\u0000")))
        }.distinctBy { it.id }, bodies, errors)
    }

    private fun download(initial: URI, format: SubscriptionFormat, flyx: Boolean): Download {
        var url = initial
        repeat(6) { attempt ->
            transfer?.ensureActive()
            val connection = url.toURL().openConnection(Proxy.NO_PROXY) as HttpURLConnection
            try {
                transfer?.register(connection)
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 15000
                connection.readTimeout = 15000
                connection.useCaches = false
                connection.setRequestProperty("User-Agent", format.agent)
                if (flyx) connection.setRequestProperty("X-Flyxmesh-Subscription", "1")
                transfer?.ensureActive()
                val status = connection.responseCode
                if (status in listOf(301, 302, 303, 307, 308)) {
                    val next = subscriptionURI(url.resolve(connection.getHeaderField("Location") ?: error("重定向缺少地址")).toString())
                    val sameAuthority = url.host.equals(next.host, true) && url.port == next.port
                    require(attempt < 5 && (next.scheme == url.scheme || next.scheme == "https") &&
                        (sameAuthority || (!flyx && next.scheme == "https"))) { "订阅重定向不受支持" }
                    url = next
                } else {
                    if (status == 401 || status == 403) throw AccessDenied(status)
                    check(status == 200) { statusMessage(status) }
                    require(connection.contentLengthLong <= format.limit) { "订阅超过大小限制" }
                    val headers = connection.headerFields.entries.mapNotNull { (key, values) ->
                        key?.lowercase()?.let { it to values.joinToString(",") }
                    }.toMap()
                    val bytes = connection.inputStream.use { it.readLimited(format.limit, transfer) }
                    return Download(bytes.decodeToString(throwOnInvalidSequence = true), headers)
                }
            } finally {
                transfer?.release(connection)
                connection.disconnect()
            }
        }
        error("订阅重定向次数过多")
    }

    companion object {
        internal fun statusMessage(status: Int): String {
            val reason = when (status) {
                401, 403 -> "订阅访问被拒绝，请确认链接和订阅状态"
                404, 410 -> "找不到订阅，请核对地址或重新获取链接"
                408, 504 -> "订阅服务响应超时，请稍后重试"
                429 -> "同步过于频繁，请稍后重试"
                in 500..599 -> "订阅服务暂不可用，请稍后重试"
                else -> "订阅拉取失败"
            }
            return "$reason（HTTP $status）"
        }

        fun failureMessage(error: Throwable): String = when (error) {
            is SocketTimeoutException -> "订阅下载超时，请检查网络后重试"
            is UnknownHostException -> "无法解析订阅域名，请检查地址和 DNS 设置"
            is SSLHandshakeException, is SSLPeerUnverifiedException -> "订阅安全连接失败，请核对地址、证书和设备时间"
            is ConnectException -> "无法连接订阅服务，请检查网络和订阅地址"
            is java.net.SocketException, is java.io.EOFException -> "订阅下载中断，请重新同步"
            else -> LogPrivacy.redact(error.localizedMessage.orEmpty()).take(240).ifBlank { "同步失败" }
        }

        fun withQuota(meta: SubscriptionMeta?, headers: Map<String, String>): SubscriptionMeta? {
            val result = meta ?: SubscriptionMeta()
            val quota = headers.entries.firstOrNull { it.key.equals("Subscription-Userinfo", true) }?.value.orEmpty()
                .split(';', ',').mapNotNull { item ->
                    item.substringAfter('=', "").trim().toLongOrNull()?.takeIf { it >= 0 }?.let {
                        item.substringBefore('=').trim().lowercase() to it
                    }
                }.toMap()
            val hours = headers.entries.firstOrNull { it.key.equals("Profile-Update-Interval", true) }?.value?.trim()?.toDoubleOrNull()
                ?.takeIf { it.isFinite() && it > 0 }
            val combined = result.copy(uploadBytes = result.uploadBytes ?: quota["upload"], downloadBytes = result.downloadBytes ?: quota["download"],
                totalBytes = result.totalBytes ?: quota["total"], expireTime = result.expireTime ?: quota["expire"],
                updateIntervalHours = result.updateIntervalHours?.takeIf { it > 0 } ?: hours)
            return combined.takeUnless { it == SubscriptionMeta() }
        }

        fun contentDispositionName(header: String?): String? {
            if (header == null) return null
            val utf8 = Regex("(?i)(?:^|;)\\s*filename\\*\\s*=\\s*\"?UTF-8'[^']*'([^;\"]+)").find(header)?.groupValues?.get(1)
            val filename = Regex("(?i)(?:^|;)\\s*filename\\s*=\\s*(?:\"([^\"]*)\"|([^;]+))").find(header)
            val value = utf8?.let { runCatching { decode(it.trim()) }.getOrNull() }
                ?: filename?.groupValues?.drop(1)?.firstOrNull(String::isNotBlank)
            return value?.substringAfterLast('/')?.substringAfterLast('\\')?.trim()
                ?.takeIf { it.isNotEmpty() && it.none(Char::isISOControl) }
        }
    }
}

fun InputStream.readLimited(maxBytes: Int, transfer: HttpCancellation? = null): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(8192)
    while (true) {
        transfer?.ensureActive()
        val read = read(buffer)
        if (read < 0) return output.toByteArray()
        require(output.size() + read <= maxBytes) { "文件超过大小限制" }
        output.write(buffer, 0, read)
    }
}

fun subscriptionURI(input: String): URI {
    val value = input.trim()
    require(value.none { it.isWhitespace() || it.isISOControl() || it == '\\' }) { "无效的 HTTP(S) 链接" }
    val uri = URI(value.substringBefore('#'))
    val scheme = uri.scheme?.lowercase()
    require(scheme in setOf("http", "https") && uri.host?.isNotBlank() == true && uri.userInfo == null &&
        (uri.port == -1 || uri.port in 1..65535) && !uri.rawAuthority.endsWith(':')) { "请输入不含用户凭据的 HTTP(S) 链接" }
    return URI(scheme + value.substringBefore('#').substringAfter(':').let { ":$it" })
}

internal fun isFlyx(uri: URI): Boolean {
    if (uri.path.contains("/open_api/sub/") || uri.path.contains("/open_api/static-proxy-sub/")) return true
    // Match Go's url.Values.Get, including the first value when a key occurs more than once.
    val format = uri.rawQuery.orEmpty().splitToSequence('&').firstOrNull {
        decode(it.substringBefore('='), form = true) == "format"
    } ?: return false
    return decode(format.substringAfter('=', ""), form = true).equals("pxlocal", true)
}

internal fun flyxURI(uri: URI, format: String): URI {
    val pairs = uri.rawQuery.orEmpty().split('&').filter(String::isNotEmpty).map {
        decode(it.substringBefore('='), form = true) to decode(it.substringAfter('=', ""), form = true)
    }.filterNot { it.first == "format" } + ("format" to format)
    fun encode(value: String) = URLEncoder.encode(value, "UTF-8").replace("%7E", "~").replace("*", "%2A")
    val text = pairs.sortedBy { it.first }.joinToString("&") { (key, value) -> "${encode(key)}=${encode(value)}" }
    return URI(uri.toASCIIString().substringBefore('?') + "?" + text)
}
