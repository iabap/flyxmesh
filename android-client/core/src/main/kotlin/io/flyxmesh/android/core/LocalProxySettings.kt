package io.flyxmesh.android.core

private val bypassPattern = Regex("[A-Za-z0-9.*?_:/\\[\\]-]+")

fun normalizeProxyBypass(text: String): String {
    require(text.toByteArray().size <= 4096) { "绕过列表不能超过 4096 字节" }
    val entries = RuleEngine.bypassEntries(text)
    require(entries.all { it == "<local>" || bypassPattern.matches(it) }) {
        "请填写域名、IP 或网段，无需协议和网址路径"
    }
    return entries.joinToString(";")
}

fun validateProxyPorts(http: Int, socks: Int) {
    require(http in 1..65535 && socks in 1..65535) { "端口必须在 1–65535 之间" }
    require(http != socks) { "HTTP 和 SOCKS5 端口不能相同" }
}

class LocalProxyDraft(val http: String, val socks: String, val bypass: String) {
    private fun port(value: String) = value.trim().takeIf { it.all { c -> c in '0'..'9' } }?.toIntOrNull() ?: 0

    private val httpPort = port(http)
    private val socksPort = port(socks)
    private val normalized = runCatching {
        require("://" !in bypass) { "请填写域名或地址，无需协议和网址路径" }
        normalizeProxyBypass(bypass)
    }
    val portError = runCatching { validateProxyPorts(httpPort, socksPort) }.exceptionOrNull()?.message
    val bypassError = normalized.exceptionOrNull()?.message
    val entryCount = normalized.getOrNull()?.takeIf { it.isNotEmpty() }?.let { it.count { c -> c == ';' } + 1 } ?: 0

    fun applyTo(original: ProxySettings): ProxySettings {
        validateProxyPorts(httpPort, socksPort)
        return original.copy(httpPort = httpPort, socksPort = socksPort, proxyBypass = normalized.getOrThrow())
    }
}
