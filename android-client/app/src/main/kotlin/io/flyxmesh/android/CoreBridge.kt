package io.flyxmesh.android

import io.flyxmesh.android.core.*
import kotlinx.serialization.json.*
import java.io.Closeable
import java.net.BindException
import java.net.DatagramSocket
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.URL
import java.net.URLEncoder

interface EngineSession : Closeable {
    val port: Int
    val localSocksPort: Int? get() = null
    val transport: String
    fun telemetry(): EngineTelemetry = EngineTelemetry()
    fun switch(group: String, member: String?): Boolean = false
    fun closeConnections() {}
    fun reloadRouting(config: AppConfig, interrupt: Boolean): Boolean = false
    fun delay(profile: ProxyProfile, url: String): Int? = null
}

data class EngineTelemetry(
    val totals: TrafficTotals = TrafficTotals(),
    val connections: List<ConnectionRecord> = emptyList(),
    val members: Map<String, String> = emptyMap()
)

interface CoreBridge {
    fun versions(): Map<ProxyEngine, String>
    fun start(service: FlyxVpnService, config: AppConfig): EngineSession
    fun delay(config: AppConfig, profile: ProxyProfile, url: String): Int
    fun <T> diagnostic(config: AppConfig, profile: ProxyProfile, block: (Int) -> T): T
}

object NativeHttpsCore {
    fun start(config: AppConfig, port: Int = config.settings.httpPort) =
        LocalHttpsProxyServer(config, port) { FlyxState.log("warn", it) }.start()

    fun <T> diagnostic(config: AppConfig, profile: ProxyProfile, block: (Int) -> T): T {
        require(profile.compatible(ProxyEngine.HTTPS)) { "此节点需要通过对应的代理内核检测" }
        return start(config.httpsDiagnostic(profile), 0).use { block(it.port) }
    }

    fun startTunnel(service: FlyxVpnService, config: AppConfig): EngineSession {
        val port = resolveAvailablePort(config.settings.httpPort)
        if (port != config.settings.httpPort) {
            FlyxState.log("warn", "端口 ${config.settings.httpPort} 已被占用，HTTPS 已自动切换至端口 $port")
        }
        val proxy = start(config, port)
        val tun = try {
            service.openHttpProxy(config, proxy.port)
        } catch (error: Exception) {
            proxy.close()
            throw error
        }
        return object : EngineSession {
            override val port = proxy.port
            override val transport = "HTTP 代理"
            override fun telemetry() = EngineTelemetry(proxy.trafficMeter.totals(), proxy.recentConnections())
            override fun closeConnections() = proxy.closeConnections()
            override fun reloadRouting(config: AppConfig, interrupt: Boolean): Boolean {
                proxy.reload(config, interrupt)
                return true
            }
            override fun close() { try { proxy.close() } finally { tun.close() } }
        }
    }
}

internal fun freePort(): Int = ServerSocket().use {
    it.bind(InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0))
    it.localPort
}

internal fun isPortAvailable(port: Int): Boolean {
    if (port !in 1..65535) return false
    val ipv4 = InetAddress.getByName("127.0.0.1")
    val tcpFree = runCatching {
        ServerSocket().use { socket ->
            socket.reuseAddress = false
            socket.bind(InetSocketAddress(port))
        }
        ServerSocket().use { socket ->
            socket.reuseAddress = false
            socket.bind(InetSocketAddress(ipv4, port))
        }
        true
    }.getOrDefault(false)
    if (!tcpFree) return false
    val udpFree = runCatching {
        DatagramSocket(null).use { socket ->
            socket.reuseAddress = false
            socket.bind(InetSocketAddress(port))
        }
        DatagramSocket(null).use { socket ->
            socket.reuseAddress = false
            socket.bind(InetSocketAddress(ipv4, port))
        }
        true
    }.getOrDefault(false)
    if (!udpFree) return false
    val ipv6Free = runCatching {
        val ipv6 = InetAddress.getByName("::1")
        ServerSocket().use { socket ->
            socket.reuseAddress = false
            socket.bind(InetSocketAddress(ipv6, port))
        }
        true
    }.getOrDefault(true) // Allow IPv4-only environments where ::1 is unavailable.
    return ipv6Free
}

internal fun resolveAvailablePort(preferred: Int, excluding: Set<Int> = emptySet()): Int {
    if (preferred in 1..65535 && preferred !in excluding && isPortAvailable(preferred)) {
        return preferred
    }
    repeat(32) {
        val candidate = freePort()
        if (candidate !in excluding && isPortAvailable(candidate)) return candidate
    }
    while (true) {
        val candidate = freePort()
        if (candidate !in excluding) return candidate
    }
}

internal fun isAddressInUse(error: Throwable): Boolean {
    var current: Throwable? = error
    while (current != null) {
        if (current is BindException) return true
        val msg = current.message.orEmpty().lowercase()
        if ("eaddrinuse" in msg || "address already in use" in msg || "bind failed" in msg || "未能绑定本地代理端口" in msg) {
            return true
        }
        current = current.cause
    }
    return false
}

internal class ClashClient(
    private val controllerPort: Int,
    private val secret: String,
    private val compiled: CompiledConfig
) {
    private var latestMembers = emptyMap<String, String>()
    private var pollCount = 0
    private val history = ConnectionHistory()
    private val owners = mutableMapOf<String, String?>()

    fun verifyMihomo(port: Int, requiresTun: Boolean) {
        val config = request("GET", "/configs")
        check(config.int("mixed-port") == port) { "Mihomo 未能绑定本地代理端口" }
        check(!requiresTun || config.obj("tun")?.bool("enable") == true) { "Mihomo 未启用 TUN" }
    }

    fun switch(group: String, member: String?): Boolean {
        val control = compiled.groupTargets[group] ?: return false
        val target = if (member == null) control.automaticMember else control.members[member]
        target ?: return false
        request("PUT", "/proxies/${encode(control.controllerTag)}", buildJsonObject { put("name", target) }.toString())
        pollCount = 0
        return true
    }

    fun delay(profile: ProxyProfile, url: String): Int? {
        val tag = compiled.proxyTags[profile.id] ?: return null
        val path = "/proxies/${encode(tag)}"
        val value = request("GET", "$path/delay?url=${encode(url)}&timeout=4500&expected=204", readTimeout = 6000)
            .int("delay") ?: return null
        // Mihomo reports elapsed time on a status mismatch, with the verdict
        // stored separately per URL. Never forward the URL map to the UI.
        val state = request("GET", path).obj("extra")?.obj(url) ?: return null
        check(value > 0 && state.bool("alive")) { "测速地址未返回 HTTP 204" }
        return value
    }

    fun closeConnections() { request("DELETE", "/connections") }

    fun telemetry(owner: ((String, Int, String, Int, String) -> String?)? = null): EngineTelemetry {
        val value = request("GET", "/connections")
        if (pollCount++ % 2 == 0 && compiled.groupTargets.isNotEmpty()) {
            val proxies = runCatching { request("GET", "/proxies").obj("proxies") }.getOrNull()
            if (proxies != null) latestMembers = compiled.groupTargets.mapNotNull { (name, control) ->
                val selected = proxies.obj(control.controllerTag)?.text("now") ?: return@mapNotNull null
                val tag = if (selected == control.automaticMember) proxies.obj(selected)?.text("now") else selected
                control.members.entries.firstOrNull { it.value == tag }?.let { name to it.key }
            }.toMap()
        }
        val totals = TrafficTotals(value.long("uploadTotal"), value.long("downloadTotal"))
        val connections = value.array("connections").filterIsInstance<JsonObject>().take(150).mapNotNull { entry ->
            val metadata = entry.obj("metadata")
            val host = metadata?.text("host").orEmpty().ifBlank { metadata?.text("destinationIP").orEmpty() }
            val chain = entry.array("chains").filterIsInstance<JsonPrimitive>().mapNotNull { it.contentOrNull }
            val started = runCatching { java.time.Instant.parse(entry.text("start")).toEpochMilli() }
                .getOrDefault(System.currentTimeMillis())
            val rule = entry.text("rule")?.takeIf { it.isNotBlank() }?.let { type ->
                val privatePath = type.lowercase().filter(Char::isLetter).startsWith("processpath")
                ConnectionRule(type, if (privatePath) "" else entry.text("rulePayload").orEmpty())
            }
            val id = entry.text("id")?.takeIf(String::isNotBlank) ?: return@mapNotNull null
            val network = metadata?.text("network") ?: "tcp"
            val port = metadata?.int("destinationPort") ?: 0
            val ip = metadata?.text("destinationIP")?.takeIf(String::isNotBlank)
            if (id !in owners && owner != null && ip != null) {
                owners[id] = owner(metadata.text("sourceIP").orEmpty(), metadata.int("sourcePort") ?: 0, ip, port, network)
            }
            val tag = chain.firstOrNull()?.takeIf(String::isNotBlank)
            val actions = compiled.outboundActions
            val action = if (actions != null) tag?.let(actions::get) else when (tag) {
                null, "PASS", "PASS-RULE" -> null
                "DIRECT", "COMPATIBLE" -> RuleAction.DIRECT
                "REJECT", "REJECT-DROP" -> RuleAction.REJECT
                else -> RuleAction.PROXY
            }
            ConnectionRecord(id, host, network, chain.asReversed().joinToString(" → "), entry.long("upload"),
                entry.long("download"), started, rule = rule, chain = chain.asReversed(), port = port,
                destinationIP = ip, owner = owners[id], action = action)
        }
        owners.keys.retainAll(connections.mapTo(mutableSetOf()) { it.id })
        return EngineTelemetry(totals, history.update(connections, System.currentTimeMillis()), latestMembers)
    }

    private fun request(method: String, path: String, body: String? = null, readTimeout: Int = 750): JsonObject {
        val connection = URL("http://127.0.0.1:$controllerPort$path").openConnection(Proxy.NO_PROXY) as HttpURLConnection
        try {
            connection.connectTimeout = 500
            connection.readTimeout = readTimeout
            connection.requestMethod = method
            connection.instanceFollowRedirects = false
            connection.setRequestProperty("Authorization", "Bearer $secret")
            if (body != null) {
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/json")
                connection.outputStream.use { it.write(body.toByteArray()) }
            }
            val status = connection.responseCode
            check(status in 200..299) { "控制接口返回 HTTP $status" }
            if (status == 204 || method in setOf("PUT", "DELETE")) return JsonObject(emptyMap())
            return connection.inputStream.use { flyxJson.parseToJsonElement(it.readLimited(2 shl 20).decodeToString()).jsonObject }
        } finally {
            connection.disconnect()
        }
    }

    private fun encode(value: String) = URLEncoder.encode(value, "UTF-8").replace("+", "%20")
    private fun JsonObject.array(key: String) = (get(key) as? JsonArray).orEmpty()
    private fun JsonObject.obj(key: String) = get(key) as? JsonObject
    private fun JsonObject.text(key: String) = (get(key) as? JsonPrimitive)?.contentOrNull
    private fun JsonObject.int(key: String) = (get(key) as? JsonPrimitive)?.intOrNull
    private fun JsonObject.long(key: String) = (get(key) as? JsonPrimitive)?.longOrNull ?: 0
    private fun JsonObject.bool(key: String) = (get(key) as? JsonPrimitive)?.booleanOrNull == true
}
