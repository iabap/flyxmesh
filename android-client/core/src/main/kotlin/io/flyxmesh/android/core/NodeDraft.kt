package io.flyxmesh.android.core

import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** In-memory only. A draft may contain proxy credentials or a signed share URI. */
data class NodeDraft(
    val original: ProxyProfile? = null,
    val node: ProxyProfile = original ?: ProxyProfile(host = "", port = 443),
    val port: String = node.port.toString(),
    val saveCopy: Boolean = false
) {
    enum class Field { HOST, PORT, USER, PASSWORD, SNI, IP }

    val basic get() = node.protocolName in ProxyProfile.simpleProtocols
    // A standalone copy cannot resolve another subscription's relay or group.
    val canCopy: Boolean get() = original?.compatible(ProxyEngine.HTTPS) == true
    val dirty get() = saveCopy || node != (original ?: ProxyProfile(host = "", port = 443)) || port != node.port.toString()

    fun current(config: AppConfig): Boolean = original == null || original in config.profiles

    fun issues(): Map<Field, String> = buildMap {
        if (node.host.isBlank()) put(Field.HOST, "请填写主机名或 IP 地址")
        else if (!editorHost(node.host)) put(Field.HOST, "无需协议、端口或路径")
        val value = port.trim()
        if (value.any { it !in '0'..'9' } || value.toIntOrNull() !in 1..65535) put(Field.PORT, "整数 1–65535")
        if (basic) {
            if (':' in node.username) put(Field.USER, "用户名不能含冒号")
            if (node.username.isNotEmpty() && node.password.isEmpty()) put(Field.PASSWORD, "请同时填写密码")
            if (node.password.isNotEmpty() && node.username.isEmpty()) put(Field.USER, "请同时填写用户名")
            if (node.username.any { it.isISOControl() }) put(Field.USER, "请移除制表符等控制字符")
            if (node.password.any { it.isISOControl() }) put(Field.PASSWORD, "请移除制表符等控制字符")
        }
        if (node.sni.isNotBlank() && !editorHost(node.sni)) put(Field.SNI, "请填写有效的主机名或 IP")
        if (node.upstreamIP.isNotBlank() && literalAddress(node.upstreamIP.trim()) == null) {
            put(Field.IP, "请填写 IPv4 或 IPv6 地址")
        }
    }

    fun applyTo(config: AppConfig): AppConfig {
        require(current(config)) { "节点已变化，请重新打开" }
        require(!saveCopy || canCopy) { "仅可复制无需中转的 HTTPS 节点" }
        val issue = issues().values.firstOrNull()
        require(issue == null) { issue.orEmpty() }
        val base = original ?: ProxyProfile(host = "", port = 443)
        val edited = base.copy(
            name = node.name, host = node.host, port = port.trim().toInt(), username = node.username,
            password = node.password, upstreamIP = node.upstreamIP, sni = node.sni, insecure = node.insecure
        ).normalized()
        val replacement = if (original == null) edited else edited.updateStoredOptions(original)
        if (original == null || saveCopy) {
            val name = if (saveCopy && edited.name == original?.name) "${edited.name} · 副本" else edited.name
            // Keep pins and transport settings. The parser format is still
            // needed for Clash outbounds even after leaving the subscription.
            val added = replacement.copy(id = ProxyProfile.newID(), name = name,
                source = if (replacement.source == "clash") "clash" else "manual", feed = "", lineType = "")
            val next = config.copy(profiles = config.profiles + added)
            return if (saveCopy) next.migrated() else next.activateFeed(null)
        }
        val next = config.copy(profiles = config.profiles.map { if (it.id == original.id) replacement else it }).migrated()
        if (edited.name != original.name) config.feeds.firstOrNull { it.id == original.feed }?.let(next::validateRelayFilters)
        return next
    }

    override fun toString() = "NodeDraft"

    private fun editorHost(text: String): Boolean {
        val raw = text.trim()
        val host = canonicalHost(raw)
        if (raw.startsWith('[') || raw.endsWith(']')) return raw.startsWith('[') && raw.endsWith(']') && literalAddress(host) != null
        if (host.count { it == '.' } == 3 && host.all { it in '0'..'9' || it == '.' }) return literalAddress(host) != null
        return validHost(host)
    }
}

// Keep protocol-specific options, relay references and certificate pins. An edited
// username, password or SNI must not reappear from the original outbound on reload.
private fun ProxyProfile.updateStoredOptions(original: ProxyProfile): ProxyProfile {
    val credentials = protocolName in ProxyProfile.simpleProtocols &&
        (username != original.username || password != original.password)
    val tlsChanged = sni != original.sni || host != original.host || insecure != original.insecure
    if (!credentials && !tlsChanged && port == original.port) return this
    val raw = profileData(original)?.toMutableMap() ?: return this
    if ("server" in raw) raw["server"] = JsonPrimitive(host)
    if ("server_port" in raw) raw["server_port"] = JsonPrimitive(port)
    else if ("port" in raw) raw["port"] = JsonPrimitive(port)
    if (credentials) {
        raw.remove("username")
        raw.remove("password")
        if (username.isNotEmpty()) {
            raw["username"] = JsonPrimitive(username)
            raw["password"] = JsonPrimitive(password)
        }
    }
    if (tlsChanged) {
        if (source == "clash" && "server_port" !in raw) {
            raw.remove("servername")
            raw.remove("sni")
            if (sni.isNotBlank()) raw[if (protocolName == "vmess" || protocolName == "vless") "servername" else "sni"] = JsonPrimitive(sni)
            if (insecure) raw["skip-cert-verify"] = JsonPrimitive(true) else raw.remove("skip-cert-verify")
        } else (raw["tls"] as? JsonObject)?.let { tls ->
            val updated = tls.toMutableMap()
            updated["server_name"] = JsonPrimitive(sni.ifBlank { host })
            if (insecure) updated["insecure"] = JsonPrimitive(true) else updated.remove("insecure")
            raw["tls"] = JsonObject(updated)
        }
    }
    // Simple-protocol share links can embed the old password in their authority.
    // Xray still needs the original query for transport options and certificate pins.
    val link = if (protocolName in ProxyProfile.simpleProtocols) rawURI?.let { value ->
        val superseded = setOf("sni", "peer", "servername", "allowinsecure", "insecure", "skip-cert-verify")
        val suffix = value.substringBefore('#').substringAfter('?', "").split('&')
            .filterNot { it.isBlank() || decode(it.substringBefore('=')).lowercase() in superseded }
            .joinToString("&")
        val address = if (':' in host) "[$host]" else host
        "$protocolName://$address:$port" + if (suffix.isBlank()) "" else "?$suffix"
    } else rawURI
    return copy(outboundJSON = base64(JsonObject(raw).toString()), rawURI = link)
}
