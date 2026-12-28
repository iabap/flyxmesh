package io.flyxmesh.android.core

import java.time.Instant

data class LogEntry(val whenMillis: Long, val level: String, val message: String)

enum class LogIssue(val label: String, val advice: String, private vararg val markers: String) {
    PORT("端口占用", "检查本地监听端口，或在「更多」换一个空闲端口。", "address already in use", "eaddrinuse", "端口已被占用", "端口冲突"),
    AUTH("认证失败", "检查节点凭据及订阅有效期，再尝试同步订阅。", "http 407", "407 proxy", "认证失败", "authentication failed", "鉴权失败"),
    DNS("域名解析", "检查当前网络和 DNS 设置，可在「检测」追踪出错的域名。", "dns", "no such host", "域名解析", "unknownhost"),
    TLS("TLS 握手", "检查系统时间、证书和节点的服务器名称。", "tls", "x509", "sslhandshake", "证书"),
    TIMEOUT("请求超时", "先确认网络可用，再试其他节点或重测异常站点。", "timeout", "timed out", "deadline exceeded", "超时"),
    NETWORK("无法建立连接", "检查网络及节点地址和端口，或在「检测」对比其他节点。", "connection refused", "network is unreachable", "网络不可达", "连接被拒绝"),
    PERMISSION("VPN 授权", "在「概览」重新连接并允许系统建立 VPN。", "授权 flyxmesh", "vpn permission", "vpn 授权"),
    NODES("节点不可用", "检查当前来源是否有此内核支持的节点，或切换内核。", "此内核支持的节点", "没有可用节点", "无可用节点", "中转节点不可用"),
    SYNC("订阅同步", "在「订阅」确认来源和到期时间，再单独同步该订阅。", "同步失败", "订阅更新失败");

    companion object {
        fun from(message: String): LogIssue? {
            val text = message.lowercase()
            if ("端口" in text && "占用" in text) return PORT
            if (PERMISSION.markers.any(text::contains)) return PERMISSION
            return entries.firstOrNull { issue -> issue.markers.any(text::contains) }
        }
    }
}

/** Keep URLs, keys and addresses out of the ring buffer, not just out of copied reports. */
object LogPrivacy {
    private val url = Regex("""(?i)\b[a-z][a-z0-9+.-]*://[^\s<>"]+""")
    private val headers = Regex("""(?i)\b((?:proxy-)?authorization|(?:set-)?cookie)\s*:\s*[^\r\n]+""")
    private val secret = Regex("""(?i)(["']?(?:user[_-]?name|user|login|password|passwd|token|secret|access[_-]?token|refresh[_-]?token|api[_-]?key|access[_-]?key|private[_-]?key|uuid|cookie|authorization|用户名|账号|密码|密钥|令牌)["']?\s*[:=：]\s*)(?:"(?:\\.|[^"\\\r\n])*+"?|'(?:\\.|[^'\\\r\n])*+'?|(?:basic|bearer)\s+\S+|[^\s,;}&]+)""")
    private val auth = Regex("""(?i)\b(basic|bearer)\s+[a-z0-9._~+/=-]{6,}""")
    private val uuid = Regex("""(?i)\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b""")
    private val ipv4 = Regex("""(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9]|\.[0-9])""")
    private val ipv6 = Regex("""(?i)(?<![0-9a-z])(?:[0-9a-f]{0,4}:){2,8}[0-9a-f.:]*(?:%[0-9a-z_.-]+)?""")

    fun redact(message: String): String {
        var text = message.take(8192).replace(headers) { it.groupValues[1] + ": [已隐藏]" }
        text = text.replace(url, "[链接已隐藏]")
            .replace(secret) { it.groupValues[1] + "[已隐藏]" }
            .replace(auth) { it.groupValues[1] + " [已隐藏]" }
            .replace(uuid, "[标识已隐藏]")
        return text.replace(ipv6) { match ->
            val prefix = if (match.value.startsWith(':') && !match.value.startsWith("::")) ":" else ""
            val literal = match.value.removePrefix(prefix).substringBefore('%').trimEnd('.')
            if (literalAddress(literal) == null) match.value
            else prefix + "[IP 已隐藏]" + if (match.value.endsWith('.')) "." else ""
        }.replace(ipv4) { match ->
            if (literalAddress(match.value) != null) "[IP 已隐藏]" else match.value
        }
    }
}

fun logLevelTitle(level: String?): String = when (level?.uppercase()) {
    "ERROR" -> "错误"
    "WARN", "WARNING" -> "警告"
    "INFO" -> "信息"
    "DEBUG" -> "调试"
    else -> "全部"
}

class LogSnapshot(entries: List<LogEntry>, query: String, val level: String?, since: Long?) {
    private val terms = query.trim().lowercase().split(Regex("""[\s\p{Z}]+""")).filter(String::isNotBlank)
    private val matches = entries.asReversed().filter { entry ->
        (since == null || entry.whenMillis >= since) && (terms.isEmpty() ||
            terms.all((entry.level + " " + logLevelTitle(entry.level) + " " + entry.message).lowercase()::contains))
    }
    val counts = matches.groupingBy { it.level.uppercase() }.eachCount()
    val matched = matches.size
    val visible = if (level == null) matches else matches.filter { it.level.equals(level, true) }
    val latestIssue = visible.firstOrNull { it.level.lowercase() in setOf("warn", "error") }?.let {
        LogIssue.from(it.message)?.let { issue -> it to issue }
    }

    // The summary is built exclusively from counts and fixed text, even when a search contains secrets.
    fun summary(): String = buildString {
        appendLine("日志记录 " + visible.size)
        appendLine("错误 " + visible.count { it.level.equals("error", true) } +
            " · 警告 " + visible.count { it.level.equals("warn", true) })
        latestIssue?.let { appendLine("最近异常 · " + it.second.label) }
    }.trimEnd()

    fun redactedLines(): String = visible.joinToString("\n") { entry ->
        val level = entry.level.uppercase().takeIf { it in setOf("INFO", "WARN", "ERROR", "DEBUG") } ?: "INFO"
        Instant.ofEpochMilli(entry.whenMillis).toString() + " [" + level + "] " + LogPrivacy.redact(entry.message)
    }
}
