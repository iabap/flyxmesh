package io.flyxmesh.android.core

import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class SubscriptionDnsTest {
    private val clash = """
        proxies:
          - {name: Edge, type: socks5, server: 192.0.2.1, port: 1080}
        proxy-groups:
          - {name: 'DNS,Proxy', type: select, proxies: [Edge]}
    """.trimIndent()

    private val policy = """
        dns:
          listen: 0.0.0.0:53
          hosts: {example.org: 127.0.0.1}
          hosts-file: /etc/hosts
          ipv6: false
          enhanced-mode: fake-ip
          fake-ip-range: 198.19.0.1/16
          fake-ip-filter: ['+.example.org']
          nameserver: ['https://dns.example/query#DNS,Proxy&disable-ipv6=true']
          fallback: ['tls://1.1.1.1#DNS,Proxy']
          fallback-filter: {geoip: true, geoip-code: CN}
          direct-nameserver: ['1.2.3.4#DNS,Proxy']
          nameserver-policy:
            '+.example.org': 'tls://dns.example#DNS,Proxy'
            '+.example.net': ['tls://dns.example#DNS,Proxy', 'system']
        sniffer:
          enable: true
          parse-pure-ip: false
          sniff: {TLS: {ports: [8443]}}
          skip-domain: ['+.example.org']
          listen: 0.0.0.0:80
          output: /tmp/log
    """.trimIndent()

    private fun parse(body: String) = requireNotNull(ClashYAMLParser.parse("$clash\n$body").clashRouting)

    @Test fun clashKeepsOnlySafePoliciesAndReadsOlderConfig() {
        val routing = parse(policy)
        val dns = requireNotNull(routing.dns)
        assertTrue(dns.bool("enable"))
        assertEquals(setOf("enable", "ipv6", "enhanced-mode", "fake-ip-range", "fake-ip-filter", "nameserver",
            "fallback", "fallback-filter", "direct-nameserver", "nameserver-policy"), dns.keys)
        assertEquals(setOf("enable", "parse-pure-ip", "sniff", "skip-domain"), routing.sniffer?.keys)
        val older = flyxJson.decodeFromString<AppConfig>(
            """{"feeds":[{"id":"old","name":"Old","clash_routing":{"rules":["MATCH,DIRECT"]}}]}""")
        assertEquals(ClashRouting(listOf("MATCH,DIRECT")), older.feeds.single().clashRouting)
    }

    @Test fun clashDropsDisabledOrIncompletePoliciesAndRejectsNestedFileReferences() {
        val disabled = parse("dns: {enable: false, nameserver: [system]}\nsniffer: {enable: false}")
        assertNull(disabled.dns)
        assertNull(disabled.sniffer)
        assertNull(parse("dns: {enable: true}").dns)
        assertNull(parse("dns: {nameserver: null}").dns)
        assertThrows(IllegalArgumentException::class.java) { parse(policy.replace("geoip: true", "geoip: /tmp/db")) }
        assertThrows(IllegalArgumentException::class.java) { parse(policy.replace("ports: [8443]", "key-path: /tmp/key")) }
    }

    @Test fun mihomoRestoresPoliciesWithoutRulesAndRemapsDnsDetours() {
        val config = SubscriptionService().importOffline("$clash\n$policy").apply(AppConfig(engine = ProxyEngine.MIHOMO))
        val restored = BackupService.import(BackupService.export(config, includeSecrets = true))
        val compiled = MihomoConfigCompiler.compile(restored, controllerPort = 9090, secret = "test", tunFd = 42)
        val tag = compiled.groupTargets.getValue("DNS,Proxy").controllerTag
        assertEquals("DNS Proxy", tag)
        val root = objectJson(compiled.configuration)
        assertEquals(parse(policy).sniffer, root.obj("sniffer"))
        val dns = requireNotNull(root.obj("dns"))
        assertEquals(JsonPrimitive(false), dns["ipv6"])
        assertEquals("fake-ip", dns.string("enhanced-mode"))
        assertEquals("198.19.0.1/16", dns.string("fake-ip-range"))
        assertEquals(listOf("+.example.org"), dns.words("fake-ip-filter"))
        assertEquals(listOf("223.5.5.5", "119.29.29.29"), dns.words("default-nameserver"))
        assertEquals(listOf("https://dns.example/query#$tag&disable-ipv6=true"), dns.words("nameserver"))
        assertEquals(listOf("tls://1.1.1.1#$tag"), dns.words("fallback"))
        assertEquals(objectJson("""{"geoip":true,"geoip-code":"CN"}"""), dns.obj("fallback-filter"))
        assertEquals(listOf("1.2.3.4#$tag"), dns.words("direct-nameserver"))
        val policies = requireNotNull(dns.obj("nameserver-policy"))
        assertEquals("tls://dns.example#$tag", policies.string("+.example.org"))
        assertEquals(listOf("tls://dns.example#$tag", "system"), policies.words("+.example.net"))
    }

    @Test fun mihomoRechecksJsonPoliciesAndPreservesExplicitBootstrapAndRedirHost() {
        val config = SubscriptionService().importOffline(clash).apply(AppConfig(engine = ProxyEngine.MIHOMO))
        val routing = ClashRouting(listOf("MATCH,DIRECT"),
            dns = objectJson("""{"nameserver":["tls://dns.example"],"default-nameserver":["system"],
                "enhanced-mode":"redir-host","listen":"0.0.0.0:53","hosts":{"example.org":"127.0.0.1"}}"""),
            sniffer = objectJson("""{"enable":true,"force-dns-mapping":true,"output":"/tmp/log"}"""))
        val backup = config.copy(feeds = config.feeds.map { it.copy(clashRouting = routing) })
        val restored = BackupService.import(BackupService.export(backup, includeSecrets = true))
        val root = objectJson(MihomoConfigCompiler.compile(restored,
            controllerPort = 9090, secret = "test", tunFd = 42).configuration)
        assertEquals(objectJson("""{"enable":true,"nameserver":["tls://dns.example"],
            "default-nameserver":["system"],"enhanced-mode":"redir-host"}"""), root.obj("dns"))
        assertEquals(objectJson("""{"enable":true,"force-dns-mapping":true}"""), root.obj("sniffer"))
    }

    @Test fun mihomoDefaultsToSplitDnsOnlyInTunAndAlwaysSniffs() {
        val config = SubscriptionService().importOffline(clash).apply(AppConfig(engine = ProxyEngine.MIHOMO))
        fun compile(fd: Int?) = objectJson(MihomoConfigCompiler.compile(config,
            controllerPort = 9090, secret = "test", tunFd = fd).configuration)
        val proxy = compile(null)
        assertNull(proxy["dns"])
        assertTrue(proxy.bool("unified-delay") && proxy.bool("tcp-concurrent"))
        val root = compile(42)
        assertEquals(root["sniffer"], proxy["sniffer"])
        assertEquals(objectJson("""{"enable":true,"parse-pure-ip":true,"sniff":{
            "HTTP":{"ports":[80,"8080-8880"],"override-destination":true},
            "TLS":{"ports":[443,8443]},"QUIC":{"ports":[443,8443]}}}"""), root.obj("sniffer"))
        val dns = requireNotNull(root.obj("dns"))
        assertTrue(dns.bool("enable") && dns.bool("ipv6"))
        assertEquals("fake-ip", dns.string("enhanced-mode"))
        assertEquals("198.18.0.1/16", dns.string("fake-ip-range"))
        assertEquals(listOf("+.lan", "+.local", "+.msftconnecttest.com", "+.msftncsi.com", "captive.apple.com",
            "localhost.ptlogin2.qq.com", "+.stun.*.*", "+.stun.*.*.*", "ntp.*.com", "+.pool.ntp.org"), dns.words("fake-ip-filter"))
        assertEquals(listOf("https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"), dns.words("nameserver"))
        assertEquals(dns["nameserver"], dns["proxy-server-nameserver"])
        assertEquals(dns["nameserver"], dns["direct-nameserver"])
        assertTrue(dns.bool("respect-rules") && dns.bool("direct-nameserver-follow-policy"))
        assertEquals(listOf("https://1.1.1.1/dns-query#DNS Proxy", "https://8.8.8.8/dns-query#DNS Proxy"), dns.words("fallback"))
        assertEquals(objectJson("""{"geoip":true,"geoip-code":"CN","ipcidr":["240.0.0.0/4","0.0.0.0/32","127.0.0.1/8"]}"""),
            dns.obj("fallback-filter"))
    }

    @Test fun singboxRemapsDnsAndRemoteRuleSetDetoursAndOwnsCachePath() {
        val body = """
            {"outbounds":[{"type":"selector","tag":"DNS,Proxy","outbounds":["Edge"]},
              {"type":"socks","tag":"Edge","server":"192.0.2.1","server_port":1080}],
             "dns":{"servers":[{"type":"local","tag":"local"},
               {"type":"tls","server":"1.1.1.1","tag":"remote","detour":"DNS,Proxy"}],"final":"remote"},
             "route":{"rule_set":[{"type":"remote","tag":"domains","format":"binary",
               "url":"https://example.org/domains.srs","download_detour":"DNS,Proxy"}]},
             "experimental":{"cache_file":{"enabled":true,"path":"/tmp/unsafe"}}}
        """.trimIndent()
        val config = SubscriptionService().importOffline(body).apply(AppConfig(engine = ProxyEngine.SINGBOX))
        val compiled = SingboxConfigCompiler.compile(config, 9090, "test", subscriptionJson = body)
        val root = objectJson(compiled.configuration)
        val tag = compiled.groupTargets.getValue("DNS,Proxy").controllerTag
        assertEquals("DNS Proxy", tag)
        val dns = requireNotNull(root.obj("dns"))
        assertEquals("remote", dns.string("final"))
        assertNull(dns.array("servers").first().jsonObject["detour"])
        assertEquals(tag, dns.array("servers").last().jsonObject.string("detour"))
        val remote = root.obj("route")!!.array("rule_set").single().jsonObject
        assertEquals(tag, remote.string("download_detour"))
        assertEquals("https://example.org/domains.srs", remote.string("url"))
        assertEquals(objectJson("""{"enabled":true}"""), root.obj("experimental")?.obj("cache_file"))
        val plain = objectJson(SingboxConfigCompiler.compile(config, 9090, "test").configuration)
        assertNull(plain.obj("experimental")?.get("cache_file"))
    }
}
