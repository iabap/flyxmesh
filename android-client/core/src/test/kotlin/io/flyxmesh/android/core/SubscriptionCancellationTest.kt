package io.flyxmesh.android.core

import com.sun.net.httpserver.HttpServer
import org.junit.Assert.*
import org.junit.Test
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.URL
import java.util.concurrent.CancellationException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class SubscriptionCancellationTest {
    private val inline = Executor { it.run() }

    @Test fun networkMessagesDoNotRevealRequestCredentials() {
        val privateLink = "https://subscription.example/secret?token=PRIVATE"
        val failures = listOf(java.net.UnknownHostException(privateLink), java.net.SocketTimeoutException(privateLink),
            javax.net.ssl.SSLHandshakeException(privateLink), java.io.IOException(privateLink))
        failures.forEach { assertFalse(SubscriptionService.failureMessage(it).contains("PRIVATE")) }
        assertTrue(SubscriptionService.failureMessage(failures.first()).contains("DNS"))
        mapOf(403 to "拒绝", 404 to "地址", 429 to "频繁", 503 to "稍后", 504 to "超时").forEach { (status, hint) ->
            val reason = SubscriptionService.statusMessage(status)
            assertTrue(reason.contains(hint) && reason.contains("HTTP $status"))
        }
    }

    @Test fun cancelDisconnectsOnlyCurrentRequestsAndCannotBeReused() {
        class Stream : HttpURLConnection(URL("http://localhost/")) {
            var disconnected = 0
            override fun disconnect() { disconnected++ }
            override fun usingProxy() = false
            override fun connect() = Unit
        }
        val request = HttpCancellation()
        val finished = Stream()
        val active = List(4) { Stream() }
        request.register(finished)
        active.forEach(request::register)
        request.release(finished)
        request.cancel(inline)
        request.cancel(inline)
        assertEquals(0, finished.disconnected)
        assertTrue(active.all { it.disconnected == 1 })
        assertThrows(CancellationException::class.java) { request.register(Stream()) }
        assertThrows(CancellationException::class.java) { SubscriptionService(request).pull("http://localhost/") }
    }

    @Test fun interruptionOfParallelDownloadsDoesNotProduceAPartialSubscription() {
        val pool = Executors.newCachedThreadPool()
        val waiting = CountDownLatch(4)
        val release = CountDownLatch(1)
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.executor = pool
        server.createContext("/") { exchange ->
            val retry = exchange.requestURI.path == "/retry"
            val body = if (retry) "proxies:\n  - { name: Demo, type: http, server: demo.example, port: 8080 }\n"
                else """{"version":1,"name":"stale","nodes":[]}"""
            val bytes = body.toByteArray()
            try {
                exchange.sendResponseHeaders(200, bytes.size.toLong())
                exchange.responseBody.use { output ->
                    if (!retry) {
                        output.write(bytes, 0, 1)
                        output.flush()
                        waiting.countDown()
                        release.await(5, TimeUnit.SECONDS)
                        output.write(bytes, 1, bytes.size - 1)
                    } else output.write(bytes)
                }
            } finally { exchange.close() }
        }
        server.start()
        try {
            val url = "http://127.0.0.1:${server.address.port}"
            val handle = HttpCancellation()
            val job = pool.submit<SubscriptionImport> {
                SubscriptionService(handle).pull("$url/open_api/sub/demo", SubscriptionFormat.PXLOCAL)
            }
            assertTrue("four formats should run concurrently", waiting.await(3, TimeUnit.SECONDS))
            handle.cancel(pool)
            val retry = SubscriptionService(HttpCancellation()).pull("$url/retry", SubscriptionFormat.CLASH)
            assertEquals("Demo", retry.profiles.single().name)
            release.countDown()
            val result = assertThrows(ExecutionException::class.java) { job.get(3, TimeUnit.SECONDS) }
            assertTrue(result.cause is CancellationException)
        } finally {
            release.countDown()
            server.stop(0)
            pool.shutdownNow()
        }
    }
}
