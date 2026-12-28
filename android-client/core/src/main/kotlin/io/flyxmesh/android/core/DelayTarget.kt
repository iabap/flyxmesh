package io.flyxmesh.android.core

import java.net.InetAddress

enum class DelayPreset(val title: String, val address: String?) {
    GSTATIC("Google gstatic", AppConfig.DEFAULT_DELAY_URL),
    CLOUDFLARE("Cloudflare", "https://cp.cloudflare.com/generate_204"),
    CUSTOM("自定义", null)
}

/** Parse locally. No DNS lookup or HTTP request is needed to preview an edit. */
class DelayTarget private constructor(
    val value: String, val server: String, val insecure: Boolean, val hasQuery: Boolean
) {
    val url get() = value.ifEmpty { AppConfig.DEFAULT_DELAY_URL }
    val preset get() = DelayPreset.entries.firstOrNull { it.address == url } ?: DelayPreset.CUSTOM
    val label get() = if (preset == DelayPreset.CUSTOM) server else preset.title + " · 204"

    companion object {
        private val reserved = listOf("192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24",
            "203.0.113.0/24", "240.0.0.0/4", "::/96", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64",
            "2001::/32", "2001:db8::/32", "2002::/16").mapNotNull(IPPrefix::parse)
        internal fun publicAddress(ip: InetAddress) = !RuleEngine.isPrivate(ip) && reserved.none { it.contains(ip) }

        fun parse(raw: String): DelayTarget {
            val text = raw.trim()
            if (text.isEmpty()) return DelayTarget("", "https://www.gstatic.com", false, false)
            require(text.length <= 2048 && text.toByteArray().size <= 2048) { "测速地址过长" }
            val uri = runCatching { subscriptionURI(text) }.getOrNull()
            require(uri != null) { "请填写不含账号和密码的 HTTP 或 HTTPS 地址" }
            val host = canonicalHost(uri.host)
            val ip = literalAddress(host)
            require(validHost(host) && '_' !in host &&
                if (ip != null) publicAddress(ip)
                else !RuleEngine.isLocal(host) && host.substringAfterLast('.').firstOrNull() in 'a'..'z') {
                "请填写公网测速地址"
            }
            val server = buildString {
                append(uri.scheme).append("://")
                append(if (':' in host) "[$host]" else host)
                if (uri.port > 0) append(':').append(uri.port)
            }
            val value = server + uri.toASCIIString().substringAfter("://").removePrefix(uri.rawAuthority)
            require(value.length <= 2048) { "测速地址过长" }
            return DelayTarget(value, server, uri.scheme == "http", uri.rawQuery != null)
        }
    }
}
