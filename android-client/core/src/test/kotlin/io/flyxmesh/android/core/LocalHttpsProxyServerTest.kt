package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.InputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.KeyStore
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.net.ssl.ExtendedSSLSession
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SNIHostName
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket

class LocalHttpsProxyServerTest {
    @get:Rule val files = TemporaryFolder(File("build").absoluteFile)

    @Test fun directConnectRelaysBothDirectionsAndTracksTraffic() {
        val executor = Executors.newSingleThreadExecutor()
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { destination ->
            val echoed = executor.submit(Callable {
                destination.accept().use { peer ->
                    val bytes = peer.getInputStream().readNBytes(4)
                    peer.getOutputStream().write(bytes.reversedArray())
                }
            })
            try {
                LocalHttpsProxyServer(AppConfig(mode = RoutingMode.DIRECT), 0).start().use { proxy ->
                    Socket("127.0.0.1", proxy.port).use { client ->
                        client.soTimeout = 4000
                        val address = "127.0.0.1:${destination.localPort}"
                        client.getOutputStream().write("CONNECT $address HTTP/1.1\r\nHost: $address\r\n\r\n".toByteArray())
                        assertTrue(readHeader(client.getInputStream()).startsWith("HTTP/1.1 200"))
                        client.getOutputStream().write("abcd".toByteArray())
                        assertEquals("dcba", client.getInputStream().readNBytes(4).decodeToString())
                        assertEquals(-1, client.getInputStream().read())
                    }
                    echoed.get(4, TimeUnit.SECONDS)
                    assertEquals(TrafficTotals(4, 4), proxy.trafficMeter.totals())
                    assertEquals("127.0.0.1", proxy.recentConnections().single().host)
                }
            } finally {
                executor.shutdownNow()
            }
        }
    }

    @Test fun blocksRejectedTargetsAndMalformedFraming() {
        val rule = CustomRule("r", RuleType.DOMAIN, "blocked.example", RuleAction.REJECT, true)
        LocalHttpsProxyServer(AppConfig(customRules = listOf(rule)), 0).start().use { proxy ->
            assertTrue(request(proxy.port, "CONNECT blocked.example:443 HTTP/1.1\r\nHost: blocked.example\r\n\r\n").startsWith("HTTP/1.1 403"))
            assertTrue(request(proxy.port, "POST http://127.0.0.1/ HTTP/1.1\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n")
                .startsWith("HTTP/1.1 400"))
            assertEquals("规则已拒绝连接", proxy.recentConnections().single().error)
        }
    }

    @Test fun closingConnectionsEndsEstablishedTunnelAndKeepsListenerOpen() {
        val executor = Executors.newSingleThreadExecutor()
        try {
            ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { destination ->
                val upstream = executor.submit(Callable {
                    destination.accept().use { peer ->
                        peer.getOutputStream().write(peer.getInputStream().read())
                        peer.getInputStream().read()
                    }
                })
                LocalHttpsProxyServer(AppConfig(mode = RoutingMode.DIRECT), 0).start().use { proxy ->
                    Socket("127.0.0.1", proxy.port).use { client ->
                        client.soTimeout = 4000
                        val address = "127.0.0.1:${destination.localPort}"
                        client.getOutputStream().write("CONNECT $address HTTP/1.1\r\nHost: $address\r\n\r\n".toByteArray())
                        assertTrue(readHeader(client.getInputStream()).startsWith("HTTP/1.1 200"))
                        val next = AppConfig(mode = RoutingMode.GLOBAL)
                        proxy.reload(next, closeConnections = false)
                        client.getOutputStream().write(65)
                        assertEquals(65, client.getInputStream().read())
                        proxy.reload(next, closeConnections = true)
                        assertEquals(-1, client.getInputStream().read())
                        assertEquals(-1, upstream.get(4, TimeUnit.SECONDS))
                    }
                    assertTrue(request(proxy.port, "POST http://127.0.0.1/ HTTP/1.1\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n")
                        .startsWith("HTTP/1.1 400"))
                }
            }
        } finally {
            executor.shutdownNow()
        }
    }

    @Test fun nativeTlsUpstreamUsesPinSniAndBasicAuthentication() = exerciseTLSUpstream { node ->
        AppConfig(mode = RoutingMode.GLOBAL, profiles = listOf(node), active = node.id)
    }

    @Test fun isolatedProbeUsesRequestedNodeDespiteBypassAndDirectRule() = exerciseTLSUpstream { node ->
        val other = ProxyProfile("other", "Default", "127.0.0.1", 1)
        val direct = CustomRule("direct", RuleType.IP_CIDR, "198.51.100.24/32", RuleAction.DIRECT, true)
        val normal = AppConfig(active = other.id, profiles = listOf(other, node), customRules = listOf(direct))
        val source = normal.copy(settings = normal.settings.copy(proxyBypass = "198.51.100.24"))
        assertEquals(RuleAction.DIRECT, RuleEngine(source).evaluate("198.51.100.24"))
        source.httpsDiagnostic(node).also {
            assertEquals(RuleAction.DIRECT, RuleEngine(it).evaluate("127.0.0.1"))
            assertEquals(node.id, it.activeProfile?.id)
        }
    }

    @Test fun customRuleConnectsThroughAnotherManualNode() = exerciseTLSUpstream { node ->
        val other = ProxyProfile("other", "Default", "127.0.0.1", 1)
        val rule = CustomRule("route", RuleType.IP_CIDR, "198.51.100.24/32", RuleAction.PROXY, true, node.name)
        AppConfig(profiles = listOf(other, node), active = other.id, customRules = listOf(rule))
    }

    private fun exerciseTLSUpstream(config: (ProxyProfile) -> AppConfig) {
        val certificate = File(files.root, "server.p12")
        val keytool = File(System.getProperty("java.home"), "bin/keytool")
        val process = ProcessBuilder(keytool.path, "-genkeypair", "-keyalg", "RSA", "-keysize", "2048", "-alias", "server",
            "-keystore", certificate.path, "-storetype", "PKCS12", "-storepass", "flyx-test", "-dname", "CN=proxy.example",
            "-validity", "2").redirectErrorStream(true).start()
        val output = process.inputStream.bufferedReader().readText()
        assertTrue(output, process.waitFor(10, TimeUnit.SECONDS) && process.exitValue() == 0)
        val store = KeyStore.getInstance("PKCS12").apply { certificate.inputStream().use { load(it, "flyx-test".toCharArray()) } }
        val managers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(store, "flyx-test".toCharArray()) }
        val tls = SSLContext.getInstance("TLS").apply { init(managers.keyManagers, null, null) }
        val executor = Executors.newSingleThreadExecutor()
        tls.serverSocketFactory.createServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { upstream ->
            val result = executor.submit(Callable {
                (upstream.accept() as SSLSocket).use { peer ->
                    peer.soTimeout = 5000
                    peer.startHandshake()
                    val sni = (peer.session as ExtendedSSLSession).requestedServerNames.single() as SNIHostName
                    val request = readHeader(peer.getInputStream())
                    peer.getOutputStream().write("HTTP/1.1 200 Connection Established\r\n\r\n".toByteArray())
                    val tunnelBytes = peer.getInputStream().readNBytes(4)
                    peer.getOutputStream().write(tunnelBytes.reversedArray())
                    sni.asciiName to request
                }
            })
            try {
                val node = ProxyProfile("node", "Test", "unresolvable.invalid", upstream.localPort,
                    sni = "proxy.example", username = "user", password = "secret", upstreamIP = "127.0.0.1", insecure = true)
                LocalHttpsProxyServer(config(node), 0).start().use { proxy ->
                    Socket("127.0.0.1", proxy.port).use { client ->
                        client.soTimeout = 6000
                        client.getOutputStream().write("CONNECT 198.51.100.24:443 HTTP/1.1\r\nHost: 198.51.100.24\r\n\r\n".toByteArray())
                        assertTrue(readHeader(client.getInputStream()).startsWith("HTTP/1.1 200"))
                        client.getOutputStream().write("ping".toByteArray())
                        assertEquals("gnip", client.getInputStream().readNBytes(4).decodeToString())
                    }
                }
                val observed = result.get(4, TimeUnit.SECONDS)
                assertEquals("proxy.example", observed.first)
                assertTrue(observed.second.contains("Proxy-Authorization: Basic ${base64("user:secret")}"))
                assertTrue(observed.second.startsWith("CONNECT 198.51.100.24:443 HTTP/1.1"))
            } finally {
                executor.shutdownNow()
            }
        }
    }

    @Test fun fallsBackToAvailablePortWhenRequestedPortIsOccupied() {
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { blocker ->
            val logs = mutableListOf<String>()
            LocalHttpsProxyServer(AppConfig(mode = RoutingMode.DIRECT), blocker.localPort, logs::add).start().use { proxy ->
                assertNotEquals(blocker.localPort, proxy.port)
                assertTrue(proxy.port > 0)
                assertTrue(logs.any { it.contains("${blocker.localPort}") && it.contains("${proxy.port}") })
                assertTrue(request(proxy.port, "POST http://127.0.0.1/ HTTP/1.1\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n")
                    .startsWith("HTTP/1.1 400"))
            }
        }
    }

    private fun request(port: Int, request: String): String = Socket("127.0.0.1", port).use { client ->
        client.soTimeout = 4000
        client.getOutputStream().write(request.toByteArray())
        val input = client.getInputStream()
        val response = readHeader(input)
        input.readAllBytes()
        response
    }

    private fun readHeader(input: InputStream): String {
        val output = StringBuilder()
        while (output.length < 65536) {
            val next = input.read()
            if (next < 0) break
            output.append(next.toChar())
            if (output.endsWith("\r\n\r\n")) return output.toString()
        }
        error("Incomplete HTTP headers")
    }
}
