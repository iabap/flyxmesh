package io.flyxmesh.android.core

import java.net.URI
import java.text.Collator
import java.util.Locale

// Keep path, credentials and query parameters out of preview text and accessibility labels.
data class SubscriptionPreview(val host: String, val secure: Boolean, val existingID: String?) {
    companion object {
        fun from(input: String, format: SubscriptionFormat?, feeds: List<SubscriptionFeed>): SubscriptionPreview? {
            val source = runCatching { subscriptionURI(input) }.getOrNull() ?: return null
            val host = source.host.let { if (':' in it && !it.startsWith('[')) "[$it]" else it }
            val port = if (source.port == -1) "" else ":${source.port}"
            val canonical = if (format == SubscriptionFormat.PXLOCAL || isFlyx(source)) flyxURI(source, "pxlocal") else source
            val link = canonical.toASCIIString()
            return SubscriptionPreview(host + port, source.scheme == "https", feeds.firstOrNull { it.url == link }?.id)
        }
    }
}

/** A display order independent of sync order and of the selected source. */
class SubscriptionDirectory(
    feeds: List<SubscriptionFeed>,
    activeID: String?,
    query: String = "",
    filter: Filter = Filter.ALL,
    order: Order = Order.STANDARD,
    now: Long = System.currentTimeMillis()
) {
    enum class Filter(val label: String) {
        ALL("全部"), ATTENTION("需关注"), FAILED("同步异常"), EXPIRING("到期提醒"), LOW("余量不足"), OFFLINE("离线")
    }

    enum class Order(val label: String) {
        STANDARD("默认排序"), EXPIRY("到期优先"), REMAINING("余量最少"), RECENT("最近更新"), NAME("名称排序")
    }

    val sources: List<SubscriptionFeed>
    val showsManual: Boolean
    val counts: Map<Filter, Int>

    init {
        val words = query.lowercase().split(Regex("[\\s\\p{Z}]+")).filter(String::isNotEmpty)
        showsManual = filter == Filter.ALL && words.all { it in "手动节点" }
        val deadline = now + 7 * 86_400_000L
        val matches = mutableMapOf<Filter, Int>()
        val rows = feeds.filter { feed ->
            if (words.isNotEmpty()) {
                val host = feed.url?.let { runCatching { URI(it).host }.getOrNull() }.orEmpty()
                val kind = when (feed.kind) {
                    "flyx", "pxlocal" -> "flyx pxlocal"
                    "clash", "mihomo" -> "clash mihomo yaml"
                    "singbox" -> "sing-box singbox json"
                    "base64" -> "分享链接 base64"
                    else -> feed.kind
                }
                val searchable = listOf(feed.name, host, kind, if (feed.url == null) "离线" else "在线").joinToString(" ").lowercase()
                if (!words.all { it in searchable }) return@filter false
            }
            val groups = mutableSetOf(Filter.ALL)
            if (!feed.syncError.isNullOrBlank()) groups.add(Filter.FAILED)
            if (feed.meta?.expiryMillis?.let { it <= deadline } == true) groups.add(Filter.EXPIRING)
            val meta = feed.meta
            if (meta?.remainingBytes?.let { it <= (meta.totalBytes ?: 0) / 10 } == true) groups.add(Filter.LOW)
            if (groups.size > 1) groups.add(Filter.ATTENTION)
            if (feed.url == null) groups.add(Filter.OFFLINE)
            groups.forEach { matches[it] = (matches[it] ?: 0) + 1 }
            filter in groups
        }
        counts = matches
        sources = when (order) {
            Order.STANDARD -> rows.sortedBy { it.id != activeID }
            Order.EXPIRY -> rows.sortedBy { it.meta?.expiryMillis ?: Long.MAX_VALUE }
            Order.REMAINING -> rows.sortedBy { it.meta?.remainingBytes ?: Long.MAX_VALUE }
            Order.RECENT -> rows.sortedByDescending { it.syncedAt }
            Order.NAME -> {
                val collator = Collator.getInstance(Locale.SIMPLIFIED_CHINESE)
                rows.sortedWith { a, b -> collator.compare(a.name, b.name) }
            }
        }
    }
}
