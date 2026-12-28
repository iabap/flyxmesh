package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import java.net.URI
import java.net.URLDecoder

object ShareURIParser {
    internal class SubscriptionAddress : IllegalArgumentException("内容中含有订阅地址，请到「订阅」页添加，或移除地址后重新预览。")
    private val signedFields = setOf("token", "access_token", "access-token", "signature", "sig", "key",
        "api_key", "api-key", "apikey", "x-amz-signature")

    internal fun isSubscription(line: String): Boolean {
        if (!line.startsWith("https://", true) && !line.startsWith("http://", true)) return false
        val url = line.substringBefore('#')
        val path = url.substringBefore('?').substringAfter("://").substringAfter('/', "")
        return path.isNotEmpty() || url.substringAfter('?', "").splitToSequence('&').any {
            runCatching { decode(it.substringBefore('=')).lowercase() }.getOrNull() in signedFields
        }
    }

    private val schemes = setOf("vless", "vmess", "trojan", "ss", "hysteria2", "hy2", "anytls", "tuic", "http", "https", "socks", "socks5")

    private fun decoded(document: String): String {
        val text = document.trim().trimStart('\uFEFF')
        return if ("://" in text) text else runCatching { unbase64(text) }.getOrDefault(text)
    }

    internal fun lines(document: String) = decoded(document).lineSequence().map { it.trim().trimStart('\uFEFF') }
        .filter { it.isNotEmpty() && !it.startsWith('#') }

    fun parseList(document: String, flyx: Boolean = false): List<ProxyProfile> {
        val text = document.trim().trimStart('\uFEFF')
        val decoded = decoded(text)
        val lines = decoded.lineSequence().map(String::trim).filter(String::isNotEmpty)
        val profiles = lines.filterNot { it.startsWith('#') }.mapNotNull { runCatching { parse(it) }.getOrNull() }
            .distinctBy { it.id }.toList()
        // A FLYX refresh can withdraw the last supported share link while
        // still publishing NaiveProxy nodes for other clients.
        require(profiles.isNotEmpty() || flyx && (text.isBlank() || decoded.isNotBlank() && lines.all(::isNaiveLink))) {
            "未找到支持的分享链接"
        }
        return profiles
    }

    private fun isNaiveLink(line: String): Boolean {
        val uri = runCatching { URI(line) }.getOrNull() ?: return false
        val credentials = uri.rawUserInfo ?: return false
        return uri.scheme == "naive+https" && validHost(canonicalHost(uri.host.orEmpty())) && uri.port in 1..65535 &&
            credentials.substringBefore(':').isNotEmpty() && credentials.substringAfter(':', "").isNotEmpty()
    }

    fun parse(input: String): ProxyProfile {
        val link = input.trim()
        require(link.length in 5..16384 && link.none { it.isISOControl() }) { "无效的分享链接" }
        val scheme = link.substringBefore("://").lowercase()
        require(scheme in schemes) { "不支持的分享协议" }
        if (isSubscription(link)) throw SubscriptionAddress()
        val body = link.substringAfter("://")
        if (scheme == "vmess" && '@' !in body.substringBefore('?')) return vmess(body, link)
        val cleaned = if (scheme == "ss") normalizeSS(body) else body
        val address = cleaned.substringBefore('#').substringBefore('?').trimEnd('/')
        val uri = URI("$scheme://$address")
        val host = canonicalHost(uri.host.orEmpty())
        val port = uri.port.takeIf { it >= 0 } ?: when (scheme) {
            "https", "trojan", "hysteria2", "hy2", "anytls", "tuic" -> 443
            "http" -> 80
            "socks", "socks5" -> 1080
            else -> 0
        }
        val name = decode(cleaned.substringAfter('#', "")).ifBlank { host }
        val query = query(cleaned.substringBefore('#').substringAfter('?', ""))
        val userInfo = address.substringBeforeLast('@', "")
        var username = decode(userInfo.substringBefore(':'))
        var password = decode(userInfo.substringAfter(':', ""))
        if (scheme == "ss" && ':' !in userInfo) {
            val decoded = decode(userInfo)
            val credentials = if (':' in decoded) decoded else unbase64(decoded)
            username = credentials.substringBefore(':')
            password = credentials.substringAfter(':', "")
        }
        val sni = query["sni"] ?: query["peer"] ?: query["serverName"] ?: ""
        val insecure = listOf("allowInsecure", "insecure", "skip-cert-verify").any { query[it] in setOf("1", "true") }
        val kind = when (scheme) { "hy2" -> "hysteria2"; "ss" -> "shadowsocks"; "https" -> "http"; "socks5" -> "socks"; else -> scheme }
        val tls = scheme in setOf("https", "trojan", "hysteria2", "hy2", "anytls", "tuic") ||
            query["security"] in setOf("tls", "reality") || query["tls"] == "1"
        val outbound = buildJsonObject {
            put("type", kind); put("tag", name); put("server", host); put("server_port", port)
            when (kind) {
                "http", "socks" -> {
                    if (username.isNotEmpty()) { put("username", username); put("password", password) }
                    if (kind == "socks") put("version", "5")
                }
                "vless", "vmess", "tuic" -> {
                    require(username.isNotBlank()) { "缺少 UUID" }
                    put("uuid", username)
                    query["flow"]?.takeIf(String::isNotEmpty)?.let { put("flow", it) }
                    if (kind == "vmess") put("security", query["encryption"] ?: "auto")
                    if (kind == "tuic") {
                        put("password", password)
                        query["congestion_control"]?.let { put("congestion_control", it) }
                        query["udp_relay_mode"]?.let { put("udp_relay_mode", it) }
                    }
                }
                "shadowsocks" -> {
                    require(username.isNotBlank() && password.isNotBlank()) { "无效的 Shadowsocks 凭据" }
                    put("method", username); put("password", password)
                    query["plugin"]?.let {
                        put("plugin", it.substringBefore(';'))
                        if (';' in it) put("plugin_opts", it.substringAfter(';'))
                    }
                }
                else -> {
                    val secret = decode(userInfo)
                    require(secret.isNotBlank()) { "缺少代理密码" }
                    put("password", secret)
                    if (kind == "hysteria2" && query["obfs"] == "salamander") {
                        putJsonObject("obfs") { put("type", "salamander"); put("password", query["obfs-password"].orEmpty()) }
                    }
                }
            }
            if (tls) put("tls", tlsOptions(host, sni, insecure, query))
            transportOptions(query)?.let { put("transport", it) }
        }
        val simple = scheme in ProxyProfile.simpleProtocols
        return ProxyProfile(stableID(link), name, host, port, sni, if (simple) username else "",
            if (simple) password else "", insecure = insecure, source = "share",
            protocolName = if (scheme == "hy2") kind else scheme, rawURI = link, outboundJSON = base64(outbound.toString())).normalized()
    }

    private fun vmess(body: String, link: String): ProxyProfile {
        val vmess = objectJson(unbase64(body.substringBefore('#')))
        val host = vmess.string("add").orEmpty()
        val port = vmess.int("port") ?: 0
        val name = vmess.string("ps").orEmpty().ifBlank { decode(body.substringAfter('#', "")).ifBlank { host } }
        val sni = vmess.string("sni").orEmpty()
        val id = requireNotNull(vmess.string("id")) { "缺少 VMess UUID" }
        val outbound = buildJsonObject {
            put("type", "vmess"); put("tag", name); put("server", host); put("server_port", port); put("uuid", id)
            put("security", vmess.string("scy").orEmpty().ifBlank { "auto" })
            put("alter_id", vmess.int("aid") ?: 0)
            if (vmess.string("tls") == "tls") put("tls", tlsOptions(host, sni, false, vmess.mapNotNull {
                (key, value) -> (value as? JsonPrimitive)?.contentOrNull?.let { key to it }
            }.toMap()))
            transportOptions(mapOf("type" to vmess.string("net").orEmpty(), "path" to vmess.string("path").orEmpty(),
                "host" to vmess.string("host").orEmpty(), "serviceName" to vmess.string("path").orEmpty()))?.let { put("transport", it) }
        }
        return ProxyProfile(stableID(link), name, host, port, sni, source = "share", protocolName = "vmess",
            rawURI = link, outboundJSON = base64(outbound.toString())).normalized()
    }

    private fun normalizeSS(body: String): String {
        val payload = body.substringBefore('?').substringBefore('#').trimEnd('/')
        val suffix = body.drop(body.indexOfFirst { it == '?' || it == '#' }.takeIf { it >= 0 } ?: body.length)
        if ('@' in payload) return payload + suffix
        val decoded = unbase64(decode(payload))
        require('@' in decoded) { "无效的 Shadowsocks 链接" }
        return java.net.URLEncoder.encode(decoded.substringBeforeLast('@'), "UTF-8") + "@" + decoded.substringAfterLast('@') + suffix
    }

    private fun tlsOptions(host: String, sni: String, insecure: Boolean, query: Map<String, String>) = buildJsonObject {
        put("enabled", true)
        put("server_name", sni.ifBlank { host })
        if (insecure) put("insecure", true)
        query["alpn"]?.takeIf(String::isNotBlank)?.let { put("alpn", strings(it.split(','))) }
        val realityEnabled = query["security"] == "reality"
        (query["fp"]?.takeIf(String::isNotBlank) ?: "chrome".takeIf { realityEnabled })?.let {
            putJsonObject("utls") { put("enabled", true); put("fingerprint", it) }
        }
        if (realityEnabled) putJsonObject("reality") {
            put("enabled", true); put("public_key", query["pbk"].orEmpty()); put("short_id", query["sid"].orEmpty())
        }
    }

    internal fun transportOptions(query: Map<String, String>): JsonObject? {
        val type = query["type"].orEmpty().lowercase()
        if (type in setOf("", "none", "tcp", "raw")) return null
        return buildJsonObject {
            put("type", if (type in setOf("h2", "httpupgrade")) {
                if (type == "h2") "http" else "httpupgrade"
            } else type)
            when (type) {
                "ws", "httpupgrade" -> {
                    query["path"]?.takeIf(String::isNotEmpty)?.let { put("path", it.substringBefore("?ed=")) }
                    if (type == "ws") {
                        query["path"]?.substringAfter("?ed=", "")?.toIntOrNull()?.takeIf { it > 0 }?.let {
                            put("max_early_data", it); put("early_data_header_name", "Sec-WebSocket-Protocol")
                        }
                        query["host"]?.takeIf(String::isNotEmpty)?.let { putJsonObject("headers") { put("Host", it) } }
                    } else query["host"]?.takeIf(String::isNotEmpty)?.let { put("host", it) }
                }
                "grpc" -> (query["serviceName"] ?: query["service_name"])?.let { put("service_name", it.trimStart('/')) }
                "h2", "http" -> {
                    query["host"]?.takeIf(String::isNotEmpty)?.let { put("host", strings(it.split(','))) }
                    query["path"]?.takeIf(String::isNotEmpty)?.let { put("path", it) }
                }
            }
        }
    }
}

internal fun decode(value: String, form: Boolean = false): String =
    URLDecoder.decode(if (form) value else value.replace("+", "%2B"), "UTF-8")

internal fun query(value: String, form: Boolean = false): Map<String, String> = value.split('&').filter(String::isNotEmpty)
    .associate { decode(it.substringBefore('='), form) to decode(it.substringAfter('=', ""), form) }

internal fun objectJson(value: String): JsonObject {
    var depth = 0
    var quoted = false
    var escaped = false
    for (character in value) {
        if (quoted) {
            if (escaped) escaped = false
            else if (character == '\\') escaped = true
            else if (character == '"') quoted = false
        } else when (character) {
            '"' -> quoted = true
            '{', '[' -> require(++depth <= 64) { "JSON 配置嵌套过深" }
            '}', ']' -> depth--
        }
    }
    return flyxJson.parseToJsonElement(value.trimStart('\uFEFF')).jsonObject
}
internal fun JsonObject.string(key: String): String? = (get(key) as? JsonPrimitive)?.contentOrNull
internal fun JsonObject.int(key: String): Int? = (get(key) as? JsonPrimitive)?.intOrNull
internal fun JsonObject.long(key: String): Long? = (get(key) as? JsonPrimitive)?.longOrNull
internal fun JsonObject.bool(key: String): Boolean = (get(key) as? JsonPrimitive)?.booleanOrNull == true
internal fun JsonObject.obj(key: String): JsonObject? = get(key) as? JsonObject
internal fun JsonObject.array(key: String): List<JsonElement> = (get(key) as? JsonArray).orEmpty()
internal fun JsonObject.words(key: String): List<String> = array(key).mapNotNull { (it as? JsonPrimitive)?.contentOrNull }
internal fun strings(values: Iterable<String>) = JsonArray(values.map(::JsonPrimitive))
