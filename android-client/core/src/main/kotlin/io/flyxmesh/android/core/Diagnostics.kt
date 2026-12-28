package io.flyxmesh.android.core

import java.net.ConnectException
import java.net.HttpURLConnection
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.SocketTimeoutException
import java.net.URI
import java.net.UnknownHostException
import java.util.concurrent.Callable
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import javax.net.ssl.SSLException

/** Only the scheme, validated host and optional port can leave this preview.
 * The caller keeps the full draft for editing and for the requested check. */
data class DiagnosticAddressPreview private constructor(val origin: String?, val hasCredentials: Boolean = false) {
    val display get() = origin?.plus("/…") ?: "地址已隐藏"
    val hint get() = when {
        origin == null -> "请核对 HTTP(S) 地址"
        hasCredentials -> "请移除地址中的登录信息"
        else -> "将按完整地址检测"
    }

    companion object {
        fun from(input: String): DiagnosticAddressPreview? {
            val raw = input.trim()
            val tail = when {
                raw.startsWith("https://", true) -> raw.drop(8)
                raw.startsWith("http://", true) -> raw.drop(7)
                else -> raw
            }
            if (tail.removeSuffix("/").none { it in "/?#@\\" }) return null
            val invalid = DiagnosticAddressPreview(null)
            if (tail.startsWith('/') || raw.any { it.isWhitespace() || it == '\\' }) return invalid
            val url = runCatching { URI(if ("://" in raw) raw else "https://$raw") }.getOrNull() ?: return invalid
            val scheme = url.scheme?.lowercase()
            val host = url.host?.let(::canonicalHost) ?: return invalid
            if (scheme !in setOf("http", "https") || !validHost(host) || url.port != -1 && url.port !in 1..65535) return invalid
            val authority = if (':' in host) "[$host]" else host
            val default = if (scheme == "https") 443 else 80
            val port = if (url.port == -1 || url.port == default) "" else ":${url.port}"
            return DiagnosticAddressPreview("$scheme://$authority$port", url.rawUserInfo != null)
        }
    }
}

data class ProbeResult(val status: Int, val delay: Int, val bytes: Long = 0, val bytesPerSecond: Long = 0,
                       val restriction: SiteRestriction? = null) {
    val reachable get() = status in 200..499

    // A captive portal, login redirect or rejection can still be a reachable
    // website. None is a successful response from a delay endpoint.
    fun verifiedDelay(): Int {
        check(status == 204) { "预期 HTTP 204，实际收到 HTTP $status" }
        return delay.coerceAtLeast(1)
    }
}

object Diagnostics {
    data class Site(val name: String, val url: String)
    val sites = listOf(
        Site("Google", "https://www.google.com/generate_204"), Site("YouTube", "https://www.youtube.com/"),
        Site("GitHub", "https://github.com/"), Site("ChatGPT", "https://chatgpt.com/"), Site("Claude", "https://claude.ai/"),
        Site("Telegram", "https://telegram.org/"), Site("X", "https://x.com/"),
        Site("Netflix", "https://www.netflix.com/"), Site("Apple", "https://www.apple.com/library/test/success.html")
    )

    private val dnsWorkers = ThreadPoolExecutor(0, 2, 30, TimeUnit.SECONDS, SynchronousQueue()) { task ->
        Thread(task, "flyx-trace-dns").apply { isDaemon = true }
    }
    private val proxyDnsWarning = "本地未返回公网 IP，代理模式下交由节点/内核解析"

    fun traceDomain(target: String, config: AppConfig, localPort: Int? = null,
                    liveMembers: Map<String, String> = emptyMap(), checkActive: () -> Unit = {}): DomainTraceResult {
        checkActive()
        val start = System.nanoTime()
        val uri = runCatching { traceURI(target) }.getOrElse {
            return DomainTraceResult("", "", config.engine, config.mode,
                DomainTraceResult.Dns(elapsedMs(start), emptyList(), error = "请输入有效的域名或 HTTP(S) 地址"),
                totalMs = elapsedMs(start), ok = false, failedStage = "dns")
        }
        val host = canonicalHost(uri.host)
        val url = uri.toASCIIString()
        val proxied = config.mode != RoutingMode.DIRECT
        val dnsStart = System.nanoTime()
        val lookup = runCatching { resolveDomain(host) }
        checkActive()
        val addresses = lookup.getOrDefault(emptyList())
        val publicAddresses = addresses.filter(DelayTarget::publicAddress)
        val dnsError = when {
            lookup.exceptionOrNull() is TimeoutException -> "DNS 解析超时"
            lookup.exceptionOrNull() is RejectedExecutionException -> "DNS 解析繁忙"
            addresses.isEmpty() -> "DNS 解析失败"
            else -> null
        }
        val dns = DomainTraceResult.Dns(elapsedMs(dnsStart), addresses.take(4).mapNotNull { it.hostAddress },
            warning = proxyDnsWarning.takeIf { proxied && publicAddresses.isEmpty() }, error = dnsError.takeUnless { proxied })
        fun result(rule: DomainTraceResult.Rule? = null, route: DomainTraceResult.Route? = null,
                   handshake: DomainTraceResult.Handshake? = null, failedStage: String? = null) =
            DomainTraceResult(host, url, config.engine, config.mode, dns, rule, route, handshake,
                totalMs = elapsedMs(start), ok = failedStage == null, failedStage = failedStage)

        if (dns.error != null) return result(failedStage = "dns")
        val (action, match) = RuleEngine(config).decision(host, if (proxied) publicAddresses else addresses)
        val label = listOf(match.type, match.value).filter(String::isNotBlank).joinToString(" · ")
        val estimated = proxied && config.engine != ProxyEngine.HTTPS
        val rule = DomainTraceResult.Rule(label, match.source.orEmpty(), action, match.target, estimated)
        if (action == RuleAction.REJECT && !estimated) return result(rule, failedStage = "rule")
        val route = traceRoute(config, match.target, liveMembers)
        val handshakeStart = System.nanoTime()
        if (proxied && localPort == null) {
            return result(rule, route, DomainTraceResult.Handshake(0, error = "代理未连接，无法进行握手检测"), "handshake")
        }
        val handshake = try {
            val probe = probe(url, localPort.takeIf { proxied }, checkActive = checkActive)
            DomainTraceResult.Handshake(probe.delay.toLong(), probe.status.takeIf { it in 100..599 },
                when {
                    probe.reachable && probe.status != 407 -> null
                    probe.status in 100..599 -> "HTTP ${probe.status}"
                    else -> "无有效 HTTP 响应"
                }, viaLocalProxy = proxied)
        } catch (cancel: java.util.concurrent.CancellationException) {
            throw cancel
        } catch (error: Exception) {
            val status = Regex("(?i)\\bHTTP(?:/\\d(?:\\.\\d)?)?\\s+(\\d{3})\\b")
                .find(error.message.orEmpty())?.groupValues?.get(1)?.toIntOrNull()
            val reason = when (error) {
                is SocketTimeoutException -> "请求超时"
                is ConnectException -> "连接被拒绝或无法建立"
                is SSLException -> "TLS 握手失败"
                is UnknownHostException -> "握手时域名解析失败"
                else -> status?.let { "代理握手返回 HTTP $it" } ?: "无法完成 HTTP 握手"
            }
            DomainTraceResult.Handshake(elapsedMs(handshakeStart), status, reason, viaLocalProxy = proxied)
        }
        return result(rule, route, handshake, "handshake".takeIf { handshake.error != null })
    }

    private fun traceURI(target: String): URI {
        val input = target.trim()
        val uri = subscriptionURI(when {
            "://" in input -> input
            ':' in input && literalAddress(input) != null -> "https://[$input]"
            else -> "https://$input"
        })
        require(validHost(canonicalHost(uri.host))) { "无效的域名" }
        return uri
    }

    private fun resolveDomain(host: String): List<InetAddress> {
        literalAddress(host)?.let { return listOf(it) }
        val lookup = dnsWorkers.submit(Callable { InetAddress.getAllByName(host).toList() })
        return try {
            lookup.get(1500, TimeUnit.MILLISECONDS)
        } finally {
            lookup.cancel(true)
        }
    }

    private fun traceRoute(config: AppConfig, target: String?, liveMembers: Map<String, String>): DomainTraceResult.Route {
        if (target == null) return DomainTraceResult.Route(emptyList(), "没有可用的出口节点")
        if (config.mode != RoutingMode.RULE || target in NodeExclusions.builtins) return DomainTraceResult.Route(listOf(target))
        val groups = supportedGroups(config.activeGroups, config.activeProfiles).associateBy { it.name }
        val chain = mutableListOf<String>()
        val visited = mutableSetOf<String>()
        var member: String = target
        var warning: String? = null
        while (visited.add(member)) {
            chain += member
            val group = groups[member] ?: return DomainTraceResult.Route(chain, warning)
            member = config.selectedMember(group, liveMembers) ?: group.members.first().also {
                warning = "未获取实时策略，显示配置中的首选成员"
            }
        }
        return DomainTraceResult.Route(chain + member, "策略组存在循环依赖")
    }

    private fun elapsedMs(start: Long) = (System.nanoTime() - start) / 1_000_000

    fun checkSite(site: Site, port: Int? = null, checkActive: () -> Unit = {}): ProbeResult =
        request(site.url, port, 5000, 0, site.name, checkActive)

    fun probe(url: String, port: Int? = null, timeoutMs: Int = 5000, bytesLimit: Int = 0,
              checkActive: () -> Unit = {}): ProbeResult =
        request(url, port, timeoutMs, bytesLimit, null, checkActive)

    private fun request(url: String, port: Int?, timeoutMs: Int, bytesLimit: Int, siteName: String?,
                        checkActive: () -> Unit): ProbeResult {
        checkActive()
        val target = subscriptionURI(url)
        val proxy = port?.let { Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", it)) } ?: Proxy.NO_PROXY
        val start = System.nanoTime()
        val connection = target.toURL().openConnection(proxy) as HttpURLConnection
        try {
            connection.connectTimeout = timeoutMs
            connection.readTimeout = timeoutMs
            connection.instanceFollowRedirects = false
            connection.useCaches = false
            val status = connection.responseCode
            val delay = ((System.nanoTime() - start) / 1_000_000).coerceAtLeast(1).toInt()
            if (siteName != null) {
                checkActive()
                val mitigation = connection.getHeaderField("cf-mitigated")
                val location = connection.getHeaderField("Location")
                // Never follow a redirect. An error body can distinguish a verification prompt from an outage.
                val body = if (status == 403 || status == 503) {
                    try {
                        connection.errorStream?.use { input ->
                            val buffer = ByteArray(8192)
                            var size = 0
                            while (size < buffer.size && System.nanoTime() - start < timeoutMs * 1_000_000L) {
                                checkActive()
                                val read = input.read(buffer, size, buffer.size - size)
                                if (read <= 0) break
                                size += read
                            }
                            buffer.decodeToString(0, size)
                        }.orEmpty()
                    } catch (_: java.io.IOException) { "" }
                } else ""
                checkActive()
                return ProbeResult(status, delay, restriction = siteRestriction(siteName, status, location, mitigation, body))
            }
            var received = 0L
            if (bytesLimit > 0 && status in 200..299) {
                connection.inputStream.use { input ->
                    val buffer = ByteArray(16 * 1024)
                    while (received < bytesLimit && System.nanoTime() - start < timeoutMs * 1_000_000L) {
                        checkActive()
                        val count = input.read(buffer, 0, minOf(buffer.size, bytesLimit - received.toInt()))
                        if (count < 0) break
                        received += count
                    }
                }
            }
            val elapsed = (System.nanoTime() - start).coerceAtLeast(1)
            return ProbeResult(status, delay, received, received * 1_000_000_000L / elapsed)
        } finally {
            connection.disconnect()
        }
    }

    data class Exit(val ip: String, val country: String, val countryCode: String, val city: String, val isp: String = "", val asn: String = "")

    fun exit(port: Int?): Exit {
        val proxy = port?.let { Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", it)) } ?: Proxy.NO_PROXY
        val connection = java.net.URL("https://ipwho.is/").openConnection(proxy) as HttpURLConnection
        try {
            connection.connectTimeout = 6000
            connection.readTimeout = 6000
            connection.instanceFollowRedirects = false
            val value = connection.inputStream.use { objectJson(it.readLimited(64 * 1024).decodeToString()) }
            val ip = value.string("ip").orEmpty()
            require(ip.isNotBlank() && value.bool("success")) { "无法查询出口 IP" }
            val owner = value.obj("connection")
            return Exit(ip, value.string("country").orEmpty(), value.string("country_code").orEmpty(), value.string("city").orEmpty(),
                owner?.string("isp").orEmpty(), owner?.string("asn")?.let { "AS$it" }.orEmpty())
        } finally {
            connection.disconnect()
        }
    }
}
