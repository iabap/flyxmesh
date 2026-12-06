package io.flyxmesh.android.core

import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Proxy

data class ProbeResult(val status: Int, val delay: Int, val bytes: Long = 0, val bytesPerSecond: Long = 0) {
    val reachable get() = status in 200..499
}

object Diagnostics {
    data class Site(val name: String, val url: String)
    val sites = listOf(
        Site("Google", "https://www.google.com/generate_204"), Site("YouTube", "https://www.youtube.com/"),
        Site("GitHub", "https://github.com/"), Site("ChatGPT", "https://chatgpt.com/"), Site("Claude", "https://claude.ai/"),
        Site("Telegram", "https://telegram.org/"), Site("X", "https://x.com/"),
        Site("Netflix", "https://www.netflix.com/"), Site("Apple", "https://www.apple.com/library/test/success.html")
    )

    fun probe(url: String, port: Int? = null, timeoutMs: Int = 5000, bytesLimit: Int = 0): ProbeResult {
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
            var received = 0L
            if (bytesLimit > 0 && status in 200..299) {
                connection.inputStream.use { input ->
                    val buffer = ByteArray(16 * 1024)
                    while (received < bytesLimit && System.nanoTime() - start < timeoutMs * 1_000_000L) {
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
