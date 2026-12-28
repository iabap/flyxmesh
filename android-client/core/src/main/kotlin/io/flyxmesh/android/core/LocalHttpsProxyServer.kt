package io.flyxmesh.android.core

import kotlinx.serialization.Serializable
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.Closeable
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream
import java.net.ConnectException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.net.URI
import java.net.UnknownHostException
import java.nio.charset.StandardCharsets.ISO_8859_1
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedDeque
import java.util.concurrent.Executors
import java.util.concurrent.Semaphore
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLException
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager
import java.security.cert.X509Certificate

@Serializable
data class TrafficTotals(val uploadedBytes: Long = 0, val downloadedBytes: Long = 0)

@Serializable
data class ConnectionRecord(
    val id: String,
    val host: String,
    val network: String = "tcp",
    val route: String = "",
    val upload: Long = 0,
    val download: Long = 0,
    val startedAt: Long = System.currentTimeMillis(),
    val endedAt: Long? = null,
    val error: String? = null,
    val rule: ConnectionRule? = null,
    val chain: List<String> = emptyList(),
    val port: Int = 0,
    val destinationIP: String? = null,
    val owner: String? = null,
    val action: RuleAction? = null,
    val dispatchOnly: Boolean = false
)

class TrafficMeter {
    private val uploaded = AtomicLong()
    private val downloaded = AtomicLong()
    fun totals() = TrafficTotals(uploaded.get(), downloaded.get())
    internal fun add(upload: Boolean, count: Int) {
        if (upload) uploaded.addAndGet(count.toLong()) else downloaded.addAndGet(count.toLong())
    }
}

class LocalHttpsProxyServer(
    config: AppConfig,
    private val requestedPort: Int = config.settings.httpPort,
    private val log: (String) -> Unit = {}
) : Closeable {
    private val running = AtomicBoolean()
    private val closed = AtomicBoolean()
    private val slots = Semaphore(64)
    private val executor = Executors.newCachedThreadPool { task -> Thread(task, "flyx-https").apply { isDaemon = true } }
    private val socketLock = Any()
    private val sockets = mutableSetOf<Socket>()
    private val active = ConcurrentHashMap<String, Tracking>()
    private val finished = ConcurrentLinkedDeque<ConnectionRecord>()
    private class Routing(val config: AppConfig) {
        val rules = RuleEngine(config)
        val activeProfile = config.activeProfile
        val ruleProfiles = config.activeProfiles.distinctBy { it.name }.associateBy { it.name }
    }

    @Volatile private var routing = Routing(config)
    @Volatile private var listener = ServerSocket()
    val trafficMeter = TrafficMeter()
    val port get() = listener.localPort

    fun start(): LocalHttpsProxyServer {
        check(!closed.get() && running.compareAndSet(false, true))
        try {
            val loopback = InetAddress.getByName("127.0.0.1")
            try {
                listener.reuseAddress = false
                listener.bind(InetSocketAddress(loopback, requestedPort), 64)
            } catch (error: java.io.IOException) {
                if (requestedPort == 0) throw error
                runCatching { listener.close() }
                listener = ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress(loopback, 0), 64)
                }
                log("端口 $requestedPort 已被占用，已自动切换至可用端口 ${listener.localPort}")
            }
            val server = listener
            executor.execute {
                while (running.get()) {
                    val socket = try { server.accept() } catch (_: java.net.SocketException) { break }
                    if (slots.tryAcquire()) {
                        if (!register(socket)) {
                            slots.release()
                            break
                        }
                        try {
                            executor.execute { try { handle(socket) } finally { release(socket); slots.release() } }
                        } catch (_: java.util.concurrent.RejectedExecutionException) {
                            release(socket)
                            slots.release()
                            break
                        }
                    } else socket.close()
                }
            }
            return this
        } catch (error: Exception) {
            close()
            throw error
        }
    }

    fun recentConnections(limit: Int = 100): List<ConnectionRecord> =
        (active.values.map { it.record() } + finished.toList()).sortedByDescending { it.startedAt }.take(limit.coerceIn(1, 500))

    fun closeConnections() {
        val closing = synchronized(socketLock) { sockets.toList().also { sockets.clear() } }
        closing.forEach { runCatching { it.close() } }
    }

    fun reload(config: AppConfig, closeConnections: Boolean) {
        val next = Routing(config)
        val closing = synchronized(socketLock) {
            routing = next
            if (closeConnections) sockets.toList().also { sockets.clear() } else emptyList()
        }
        closing.forEach { runCatching { it.close() } }
    }

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        running.set(false)
        runCatching { listener.close() }
        closeConnections()
        executor.shutdown()
    }

    private fun register(socket: Socket, client: Socket? = null): Boolean = synchronized(socketLock) {
        if (running.get() && (client == null || client in sockets)) sockets.add(socket)
        else {
            runCatching { socket.close() }
            false
        }
    }

    private fun release(socket: Socket) {
        synchronized(socketLock) { sockets.remove(socket) }
        runCatching { socket.close() }
    }

    private fun handle(client: Socket) {
        var tracking: Tracking? = null
        var responseStarted = false
        var failure: String? = null
        try {
            client.soTimeout = 12_000
            val incoming = BufferedInputStream(client.getInputStream())
            val outgoing = BufferedOutputStream(client.getOutputStream())
            val request = parseRequest(readHeader(incoming))
            val resolved = if (RuleEngine.isLocal(request.host) || literalAddress(request.host) != null) emptyList()
                else runCatching { InetAddress.getAllByName(request.host).toList() }.getOrDefault(emptyList())
            val current = routing
            val config = current.config
            val activeProfile = current.activeProfile
            val (action, rule) = current.rules.decision(request.host, resolved)
            val selected = if (action == RuleAction.PROXY && config.mode == RoutingMode.RULE && rule.target != activeProfile?.name) {
                current.ruleProfiles[rule.target] ?: activeProfile
            } else activeProfile
            tracking = Tracking(request.host, request.port, action, if (action == RuleAction.PROXY) selected?.name ?: action.title else action.title, rule)
            active[tracking.id] = tracking
            if (action == RuleAction.REJECT) {
                failure = "规则已拒绝连接"
                respond(outgoing, 403, "Forbidden")
                return
            }
            val usingProxy = action == RuleAction.PROXY
            if (usingProxy && selected == null) failure = "没有可用的 HTTPS 节点"
            val upstream = if (usingProxy) proxySocket(client, requireNotNull(selected) { "没有可用的 HTTPS 节点" })
                else socketFor(client, resolved.firstOrNull(RuleEngine::isPrivate)?.hostAddress ?: request.host, request.port)
            val proxyAuth = if (usingProxy && selected != null && selected.username.isNotEmpty()) {
                "Proxy-Authorization: Basic ${base64("${selected.username}:${selected.password}")}\r\n"
            } else ""
            try {
                val input = BufferedInputStream(upstream.getInputStream())
                val output = BufferedOutputStream(upstream.getOutputStream())
                if (usingProxy && request.connect) {
                    val authority = authority(request.host, request.port)
                    output.write("CONNECT $authority HTTP/1.1\r\nHost: $authority\r\n".toByteArray(ISO_8859_1))
                    output.write("$proxyAuth\r\n".toByteArray(ISO_8859_1))
                    output.flush()
                    val code = readHeader(input).first().split(' ').getOrNull(1)?.toIntOrNull()
                    if (code !in 200..299) {
                        val reason = "上游 CONNECT 返回 ${code ?: "无效响应"}"
                        failure = reason
                        error(reason)
                    }
                }
                client.soTimeout = 0
                upstream.soTimeout = 0
                if (request.connect) {
                    outgoing.write("HTTP/1.1 200 Connection Established\r\n\r\n".toByteArray(ISO_8859_1))
                    outgoing.flush()
                    responseStarted = true
                    tunnel(incoming, outgoing, input, output, client, upstream, tracking)
                } else {
                    val target = if (usingProxy) "http://${authority(request.host, request.port)}${request.path}" else request.path
                    val payload = "${request.method} $target HTTP/1.1\r\n" +
                        request.headers.joinToString("") { "$it\r\n" } + proxyAuth +
                        (if (usingProxy) "Proxy-Connection: close\r\n" else "") + "Connection: close\r\n\r\n"
                    output.write(payload.toByteArray(ISO_8859_1))
                    output.flush()
                    responseStarted = true
                    val sender = executor.submit {
                        runCatching {
                            if (request.chunked) copyChunks(incoming, output, tracking)
                            else copy(incoming, output, true, tracking, request.length)
                        }
                    }
                    try {
                        copy(input, outgoing, false, tracking)
                    } finally {
                        sender.cancel(true)
                    }
                }
            } finally {
                release(upstream)
            }
        } catch (error: Exception) {
            if (running.get() && !responseStarted) {
                if (tracking != null && failure == null) {
                    failure = when (error) {
                        is SocketTimeoutException -> "连接超时"
                        is SSLException -> "上游 TLS 握手失败"
                        is UnknownHostException -> "域名解析失败"
                        is ConnectException -> "无法连接上游或目标地址"
                        is EOFException -> "对方提前关闭连接"
                        else -> "连接失败"
                    }
                }
                log("HTTPS 代理 · ${tracking?.host ?: "请求"} · ${error.javaClass.simpleName}")
                runCatching {
                    val status = if (tracking == null) 400 else 502
                    respond(client.getOutputStream(), status, if (status == 400) "Bad Request" else "Bad Gateway")
                }
            }
        } finally {
            tracking?.let { record ->
                active.remove(record.id)
                finished.addFirst(record.record(System.currentTimeMillis(), failure))
                while (finished.size > 200) finished.pollLast()
            }
        }
    }

    private fun socketFor(client: Socket, host: String, port: Int): Socket {
        val socket = Socket()
        check(register(socket, client)) { "连接已关闭" }
        try {
            socket.tcpNoDelay = true
            socket.soTimeout = 15_000
            socket.connect(InetSocketAddress(host, port), 10_000)
            return socket
        } catch (error: Exception) {
            release(socket)
            throw error
        }
    }

    private fun proxySocket(client: Socket, profile: ProxyProfile): SSLSocket {
        val raw = socketFor(client, profile.upstreamIP.ifBlank { profile.host }, profile.port)
        var wrapped: SSLSocket? = null
        try {
            val name = profile.sni.ifBlank { profile.host }
            val factory = if (profile.insecure) insecureFactory else SSLSocketFactory.getDefault() as SSLSocketFactory
            val tls = factory.createSocket(raw, name, profile.port, true) as SSLSocket
            wrapped = tls
            check(register(tls, client)) { "连接已关闭" }
            tls.sslParameters = tls.sslParameters.apply {
                if (!profile.insecure) endpointIdentificationAlgorithm = "HTTPS"
                if (literalAddress(name) == null) serverNames = listOf(SNIHostName(name))
            }
            tls.startHandshake()
            synchronized(socketLock) { sockets.remove(raw) }
            return tls
        } catch (error: Exception) {
            wrapped?.let(::release)
            release(raw)
            throw error
        }
    }

    private fun tunnel(fromClient: InputStream, toClient: OutputStream, fromUpstream: InputStream, toUpstream: OutputStream,
                       client: Socket, upstream: Socket, tracking: Tracking) {
        val sender = executor.submit {
            try {
                copy(fromClient, toUpstream, true, tracking)
                runCatching { upstream.shutdownOutput() }
            } catch (_: Exception) {
                release(upstream)
            }
        }
        try {
            copy(fromUpstream, toClient, false, tracking)
            runCatching { client.shutdownOutput() }
        } finally {
            sender.cancel(true)
        }
    }

    private fun copy(input: InputStream, output: OutputStream, upload: Boolean, tracking: Tracking, limit: Long = Long.MAX_VALUE) {
        val buffer = ByteArray(16 * 1024)
        var remaining = limit
        while (remaining > 0) {
            val count = input.read(buffer, 0, minOf(remaining, buffer.size.toLong()).toInt())
            if (count < 0) return
            output.write(buffer, 0, count)
            output.flush()
            remaining -= count
            trafficMeter.add(upload, count)
            if (upload) tracking.up.addAndGet(count.toLong()) else tracking.down.addAndGet(count.toLong())
        }
    }

    private fun copyChunks(input: InputStream, output: OutputStream, tracking: Tracking) {
        while (true) {
            val line = readLine(input, 4096)
            val size = line.substringBefore(';').trim().toLongOrNull(16)
            require(size != null && size >= 0) { "无效的分块大小" }
            output.write("$line\r\n".toByteArray(ISO_8859_1))
            if (size == 0L) {
                readHeader(input, allowEmpty = true).forEach { output.write("$it\r\n".toByteArray(ISO_8859_1)) }
                output.write("\r\n".toByteArray(ISO_8859_1))
                output.flush()
                return
            }
            copy(input, output, true, tracking, size)
            require(readLine(input, 2).isEmpty()) { "无效的分块结束符" }
            output.write("\r\n".toByteArray(ISO_8859_1))
            output.flush()
        }
    }

    private class Tracking(val host: String, private val port: Int, private val action: RuleAction, private val route: String, private val rule: ConnectionRule) {
        val id = ProxyProfile.newID()
        val up = AtomicLong()
        val down = AtomicLong()
        private val started = System.currentTimeMillis()
        fun record(ended: Long? = null, error: String? = null) =
            ConnectionRecord(id, host, route = route, upload = up.get(), download = down.get(),
                startedAt = started, endedAt = ended, error = error, rule = rule, port = port, action = action)
    }

    private data class Request(val method: String, val host: String, val port: Int, val path: String,
                               val headers: List<String>, val length: Long, val chunked: Boolean) {
        val connect get() = method == "CONNECT"
    }

    private fun parseRequest(lines: List<String>): Request {
        val start = lines.first().split(' ')
        require(start.size == 3 && start[0].matches(Regex("[A-Z][A-Z0-9!#$%&'*+.^_\u0060|~-]*")) &&
            start[2] in setOf("HTTP/1.0", "HTTP/1.1")) { "无效 HTTP 请求" }
        val fields = lines.drop(1).map {
            val index = it.indexOf(':')
            require(index > 0 && it.substring(0, index).matches(Regex("[A-Za-z0-9!#$%&'*+.^_\u0060|~-]+")) &&
                it.substring(index + 1).none { character -> character.isISOControl() && character != '\t' })
            it.substring(0, index).lowercase() to it
        }
        val hosts = fields.filter { it.first == "host" }.map { it.second.substringAfter(':').trim() }
        require(hosts.size <= 1)
        val target = start[1]
        val connect = start[0] == "CONNECT"
        require(!connect || target.none { it in "/?#@" })
        val uri = when {
            connect -> URI("https://$target")
            target.startsWith("/") && !target.startsWith("//") -> URI("http://${hosts.singleOrNull() ?: error("缺少 Host")}$target")
            else -> URI(target)
        }
        val host = canonicalHost(uri.host.orEmpty())
        val port = uri.port.takeIf { it != -1 } ?: if (connect) 443 else 80
        require((connect || uri.scheme.equals("http", true)) && validHost(host) && port in 1..65535 &&
            uri.rawUserInfo == null && uri.rawFragment == null)
        val path = uri.rawPath.orEmpty().ifBlank { "/" } + (uri.rawQuery?.let { "?$it" } ?: "")
        val connectionTokens = fields.filter { it.first == "connection" }.flatMap {
            it.second.substringAfter(':').split(',').map { tag -> tag.trim().lowercase() }
        }.toSet()
        val content = fields.filter { it.first == "content-length" }.map { it.second.substringAfter(':').trim() }
        val transfer = fields.filter { it.first == "transfer-encoding" }.map { it.second.substringAfter(':').trim().lowercase() }
        require(content.size <= 1 && transfer.size <= 1 && (content.isEmpty() || transfer.isEmpty()) &&
            (transfer.isEmpty() || transfer.single() == "chunked") &&
            connectionTokens.intersect(setOf("content-length", "transfer-encoding", "host")).isEmpty())
        val length = content.singleOrNull()?.toLongOrNull() ?: 0
        require(length >= 0 && (content.isEmpty() || content.single().matches(Regex("[0-9]+")) && content.single().toLongOrNull() != null))
        val removed = setOf("host", "proxy-authorization", "proxy-connection", "connection", "keep-alive", "upgrade") + connectionTokens
        val headers = listOf("Host: ${authority(host, port)}") + fields.filterNot { it.first in removed }.map { it.second }
        return Request(start[0], host, port, path, headers, length, transfer.isNotEmpty())
    }

    private fun authority(host: String, port: Int) = if (':' in host) "[$host]:$port" else "$host:$port"

    private fun readHeader(input: InputStream, allowEmpty: Boolean = false): List<String> {
        var remaining = 64 * 1024
        val result = mutableListOf<String>()
        while (remaining > 0) {
            val line = readLine(input, remaining)
            if (line.isEmpty()) {
                require(allowEmpty || result.isNotEmpty())
                return result
            }
            result += line
            remaining -= line.length + 2
        }
        error("HTTP 头部过长")
    }

    private fun readLine(input: InputStream, limit: Int): String {
        val line = StringBuilder()
        while (line.length <= limit) {
            val value = input.read()
            if (value < 0) throw EOFException()
            if (value == 13) {
                require(input.read() == 10)
                return line.toString()
            }
            require(value != 10 && value != 0)
            line.append(value.toChar())
        }
        error("HTTP 行过长")
    }

    private fun respond(output: OutputStream, status: Int, text: String) {
        output.write("HTTP/1.1 $status $text\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".toByteArray(ISO_8859_1))
        output.flush()
    }

    companion object {
        private val insecureFactory by lazy {
            SSLContext.getInstance("TLS").apply {
                init(null, arrayOf(object : X509TrustManager {
                    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
                    override fun checkClientTrusted(chain: Array<X509Certificate>, authType: String) = Unit
                    override fun checkServerTrusted(chain: Array<X509Certificate>, authType: String) = Unit
                }), null)
            }.socketFactory
        }
    }
}
