package io.flyxmesh.android.core

import com.sun.net.httpserver.HttpServer
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.ConcurrentHashMap

class ParserTest {
    private val clash = """
        proxies:
          - {name: HK fast, type: http, server: hk.example, port: 443, tls: true}
          - {name: JP slow, type: socks5, server: jp.example, port: 1080}
          - {name: HK slow, type: http, server: slow.example, port: 443, tls: true}
          - {name: US Proxy, type: http, server: us.example, port: 80}
        proxy-groups:
          - {name: Proxy, type: select, proxies: [DIRECT], include-all-proxies: true, filter: 'HK`JP', exclude-filter: slow, exclude-type: socks5}
        rules:
          - DOMAIN-SUFFIX,google.com,Proxy
          - MATCH,DIRECT
    """.trimIndent()
    private val singbox = """
        {"outbounds":[
          {"type":"http","tag":"JP Tokyo","server":"jp.example","server_port":443,"tls":{"enabled":true}},
          {"type":"direct","tag":"direct"},
          {"type":"selector","tag":"Proxy","outbounds":["JP Tokyo","direct"],"default":"JP Tokyo"},
          {"type":"urltest","tag":"Auto","outbounds":["JP Tokyo"],"interval":"2m"}],
          "route":{"rules":[{"domain_suffix":[".google.com"],"outbound":"Proxy"}],"final":"Proxy"}}
    """.trimIndent()

    @Test fun parsesClashDynamicMembersAndMatchRule() {
        val result = ClashYAMLParser.parse(clash)
        assertEquals(4, result.profiles.size)
        assertEquals("https", result.profiles.first().protocolName)
        assertEquals(listOf("DIRECT", "HK fast"), result.groups.single().members)
        assertEquals("google.com", result.rules.single().value)
        assertEquals(RuleAction.DIRECT, result.defaultAction)
    }

    @Test fun rejectsRecursiveAndDuplicateClashNodes() {
        assertThrows(IllegalArgumentException::class.java) { ClashYAMLParser.parse("proxies: &loop [*loop]") }
        val repeated = clash.replace("JP slow", "HK fast")
        assertThrows(IllegalArgumentException::class.java) { ClashYAMLParser.parse(repeated) }
    }

    @Test fun parsesSingboxGroupsRulesAndDefault() {
        val result = SingboxJSONParser.parse(singbox)
        assertEquals("JP Tokyo", result.profiles.single().name)
        assertEquals(listOf(GroupKind.DIRECT, GroupKind.SELECTOR, GroupKind.URLTEST), result.groups.map { it.type })
        assertEquals(120, result.groups.last().interval)
        assertEquals("Proxy", result.defaultTarget)
        assertEquals(RuleType.DOMAIN_SUFFIX, result.rules.single().type)
    }

    @Test fun rejectsInvalidSingboxReferencesAndLocalPaths() {
        assertThrows(IllegalArgumentException::class.java) {
            SingboxJSONParser.parse(singbox.replace("\"JP Tokyo\",\"direct\"", "\"missing\",\"direct\""))
        }
        assertThrows(IllegalArgumentException::class.java) {
            SingboxJSONParser.parse(singbox.replace("\"enabled\":true", "\"enabled\":true,\"certificate_path\":\"/private/file\""))
        }
        assertThrows(IllegalArgumentException::class.java) {
            SingboxJSONParser.parse(singbox.replace("\"JP Tokyo\",\"direct\"", "\"Auto\",\"direct\"")
                .replace("\"outbounds\":[\"JP Tokyo\"]", "\"outbounds\":[\"Proxy\"]"))
        }
    }

    @Test fun parsesHttpsCredentialsAndIpv6() {
        val node = ShareURIParser.parse("https://user:p%3Aword@[2001:db8::1]:8443?sni=proxy.example&allowInsecure=1#JP%20Proxy")
        assertEquals("2001:db8::1", node.host)
        assertEquals("p:word", node.password)
        assertEquals("proxy.example", node.sni)
        assertEquals("JP Proxy", node.name)
        assertTrue(node.insecure)
        assertEquals("http", ShareURIParser.parse("http://host.example").protocolName)
        assertEquals(1080, ShareURIParser.parse("socks5://host.example").port)
    }

    @Test fun parsesVlessTrojanAndVmess() {
        val vless = ShareURIParser.parse("vless://8a8820d0-c10c-4c60-b301-aaac1aba35d9@proxy.example:443?type=ws&security=tls&sni=edge.example&path=%2Fsocket#Node")
        val outbound = objectJson(SingboxConfigCompiler.outboundJSON(vless))
        assertEquals("vless", outbound.string("type"))
        assertEquals("/socket", outbound.obj("transport")?.string("path"))
        assertEquals("edge.example", outbound.obj("tls")?.string("server_name"))
        assertEquals("secret:password", objectJson(SingboxConfigCompiler.outboundJSON(
            ShareURIParser.parse("trojan://secret:password@proxy.example:443"))).string("password"))
        val body = base64("""{"ps":"VMess","add":"node.example","port":"443","id":"8a8820d0-c10c-4c60-b301-aaac1aba35d9","net":"grpc","path":"Tunnel","tls":"tls"}""")
        val vmess = ShareURIParser.parse("vmess://$body")
        assertEquals("VMess", vmess.name)
        assertEquals("Tunnel", objectJson(SingboxConfigCompiler.outboundJSON(vmess)).obj("transport")?.string("service_name"))
    }

    @Test fun parsesShadowsocksSip002AndLegacyBase64() {
        val credential = base64("aes-128-gcm:p@ss:word").trimEnd('=')
        val one = ShareURIParser.parse("ss://$credential@proxy.example:8388#SG")
        val full = base64("aes-128-gcm:p@ss:word@proxy.example:8388")
        val two = ShareURIParser.parse("ss://$full#SG")
        assertEquals("p@ss:word", objectJson(SingboxConfigCompiler.outboundJSON(one)).string("password"))
        assertEquals("p@ss:word", objectJson(SingboxConfigCompiler.outboundJSON(two)).string("password"))
        assertEquals("aes-128-gcm", objectJson(SingboxConfigCompiler.outboundJSON(two)).string("method"))
    }

    @Test fun parsesHysteriaAnyTLSAndTUIC() {
        val hy = ShareURIParser.parse("hy2://password@proxy.example:443?obfs=salamander&obfs-password=mask")
        assertEquals("hysteria2", hy.protocolName)
        assertEquals("mask", objectJson(SingboxConfigCompiler.outboundJSON(hy)).obj("obfs")?.string("password"))
        assertEquals("anytls", ShareURIParser.parse("anytls://password@proxy.example:443").protocolName)
        val tuic = ShareURIParser.parse("tuic://8a8820d0-c10c-4c60-b301-aaac1aba35d9:password@proxy.example:443")
        assertEquals("password", objectJson(SingboxConfigCompiler.outboundJSON(tuic)).string("password"))
    }

    @Test fun decodesBase64ListsAndSkipsUnsupportedLines() {
        val input = base64("https://hk.example:443#HK\ninvalid://url\n# comment\nsocks5://jp.example:1080#JP")
        assertEquals(listOf("HK", "JP"), ShareURIParser.parseList(input).map { it.name })
        assertEquals(SubscriptionFormat.BASE64, SubscriptionService().detect(input))
        assertEquals(SubscriptionFormat.SINGBOX, SubscriptionService().detect(singbox))
        assertEquals(SubscriptionFormat.CLASH, SubscriptionService().detect(clash))
    }

    @Test fun parsesStandardQuotaAndUtf8Filename() {
        val quota = SubscriptionService.withQuota(SubscriptionMeta(uploadBytes = 4), mapOf(
            "Subscription-Userinfo" to "upload=1; download=10; total=4096; expire=1800000000",
            "Profile-Update-Interval" to "2.5"))
        assertEquals(14L, quota?.used)
        assertEquals(4096L, quota?.totalBytes)
        assertEquals(1800000000L, quota?.expireTime)
        assertEquals(2.5, quota?.updateIntervalHours ?: 0.0, .01)
        assertEquals("香港 + JP", SubscriptionService.contentDispositionName(
            """attachment; filename="fallback"; filename*=UTF-8''%E9%A6%99%E6%B8%AF%20%2B%20JP"""))
    }

    @Test fun pullsFourFlyxVariantsAndPreservesEncodedToken() {
        val headers = ConcurrentHashMap<String, String>()
        val server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
        server.createContext("/open_api/sub/") { exchange ->
            val values = query(exchange.requestURI.rawQuery, form = true)
            val format = values["format"] ?: "missing"
            headers[format] = "${exchange.requestHeaders.getFirst("X-Flyxmesh-Subscription")}:${values["token"]}"
            val data = when (format) {
                "pxlocal" -> """{"version":1,"name":"FLYX 测试","nodes":[{"id":"one","host":"up.example","port":443}]}"""
                "clash" -> clash
                "singbox" -> singbox
                else -> base64("https://proxy.example#Link")
            }.toByteArray()
            exchange.responseHeaders.set("Subscription-Userinfo", "download=1024; total=4096")
            exchange.sendResponseHeaders(200, data.size.toLong())
            exchange.responseBody.use { it.write(data) }
        }
        server.start()
        try {
            val host = server.address.address.hostAddress.let { if (':' in it) "[$it]" else it }
            val result = SubscriptionService().pull("http://$host:${server.address.port}/open_api/sub/test?token=a%2Bb")
            assertEquals("flyx", result.feed.kind)
            assertEquals(4, result.bodies.size)
            assertEquals(setOf("flyx", "clash", "singbox", "xray"), result.profiles.map { it.source }.toSet())
            assertEquals(4096L, result.feed.meta?.totalBytes)
            assertTrue(headers.values.all { it == "1:a+b" })
            val previous = result.apply(AppConfig())
            val pinned = previous.copy(profiles = previous.profiles.map { it.copy(upstreamIP = "192.0.2.1") })
            assertTrue(result.apply(pinned).profiles.all { it.upstreamIP == "192.0.2.1" })
        } finally {
            server.stop(0)
        }
    }

    @Test fun rejectsUnsafeSubscriptionAndDelayUrls() {
        for (address in listOf("file:///etc/config", "https://user:pass@example.com", "https://example.com:", "https://example.com\\host")) {
            assertThrows(IllegalArgumentException::class.java) { subscriptionURI(address) }
        }
        assertThrows(IllegalArgumentException::class.java) { BackupService.normalizeDelayURL("http://127.0.0.1/") }
        assertEquals("https://cp.cloudflare.com/generate_204", BackupService.normalizeDelayURL("https://cp.cloudflare.com/generate_204"))
    }
}
