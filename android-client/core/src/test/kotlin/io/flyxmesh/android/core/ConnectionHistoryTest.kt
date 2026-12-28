package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class ConnectionHistoryTest {
    @Test fun onlyWebOriginsAreSuggestedForDiagnosticInput() {
        val sample = ConnectionRecord("example", "EXAMPLE.org.", port = 443)
        assertEquals("https://example.org", sample.webTraceTarget)
        assertEquals("http://[2001:db8::1]:8080", sample.copy(host = "2001:db8::1", port = 8080).webTraceTarget)
        assertEquals("https://[2001:db8::1]:8443", sample.copy(host = "[2001:db8::1]", port = 8443).webTraceTarget)
        assertNull(sample.copy(network = "udp").webTraceTarget)
        assertNull(sample.copy(port = 22).webTraceTarget)
        assertNull(sample.copy(host = "name@host.example/private").webTraceTarget)
    }

    @Test fun routingSummaryMatchesPanelAndExcludesTraceDetails() {
        val sample = DomainTraceResult("EXAMPLE.ORG.", "https://example.org/private?token=key",
            ProxyEngine.SINGBOX, RoutingMode.RULE, DomainTraceResult.Dns(1, listOf("203.0.113.3")),
            DomainTraceResult.Rule("private rule", "custom", RuleAction.PROXY, "private node", true),
            DomainTraceResult.Route(listOf("private chain")), totalMs = 5, ok = true)
        val json = flyxJson.parseToJsonElement(requireNotNull(sample.routingSummary()))
        val expected = """{"type":"flyx-routing-v1","domain":"example.org","engine":"singbox","mode":"rule","action":"proxy","estimated":true}"""
        assertEquals(flyxJson.parseToJsonElement(expected), json)
        assertNull(sample.copy(domain = "user@bad.example").routingSummary())
        assertNull(sample.copy(rule = null).routingSummary())
    }

    @Test fun searchesConnectionFieldsAndOwnersTogether() {
        val record = ConnectionRecord("1", "img.taobao.com.", port = 443, network = "tcp",
            destinationIP = "203.0.113.16", rule = ConnectionRule("domain-suffix", "taobao.com", target = "视频"),
            chain = listOf("东京", "Prime"), owner = "测试应用 (com.example.app)", action = RuleAction.DIRECT)
        assertTrue(ConnectionSearch(" 淘宝　TCP\t443 直连 113.16 domain-suffix ").matches(record))
        assertTrue(record.matchesDestination("应用 东京 prime 视频"))
        assertFalse(record.matchesDestination("淘宝 udp"))
        assertFalse(record.copy(host = "taobao.com.example.org").matchesDestination("淘宝 443"))
        assertTrue(record.copy(action = RuleAction.REJECT).matchesDestination("拦截 REJECT"))
        assertTrue(record.copy(host = "example.org", owner = "淘宝").matchesDestination("淘宝 443"))
        assertTrue(record.matchesDestination("　 \n"))
    }

    @Test fun matchesOnlyDomainBoundaries() {
        val row = ConnectionRecord("1", "m.taobao.com", port = 443)
        assertTrue(row.matchesDestination("淘宝"))
        assertTrue(row.matchesDestination("com:443"))
        assertFalse(row.copy(host = "taobao.com.example.org").matchesDestination("淘宝"))
        assertFalse(row.copy(host = "notele.me").matchesDestination("饿了么"))
        assertTrue(row.copy(host = "img.elemecdn.com").matchesDestination("饿了么"))
        assertTrue(row.copy(owner = "测试应用 (com.example.app)").matchesDestination("com.example.app"))
        assertEquals("[2001:db8::1]:443", row.copy(host = "2001:db8::1").endpoint)
    }

    @Test fun historyIsBoundedAndDeduplicated() {
        val history = ConnectionHistory()
        val row = ConnectionRecord("first", "img.elemecdn.com", startedAt = 1L)
        history.update(listOf(row), 2L)
        assertEquals(40L, history.update(listOf(row.copy(upload = 40L)), 3L).single().upload)
        assertEquals(4L, history.update(emptyList(), 4L).single().endedAt)
        assertEquals(4L, history.update(emptyList(), 5L).single().endedAt)
        val recent = history.update((1..200).map { row.copy(id = it.toString(), startedAt = it.toLong()) }, 250L)
        assertEquals(150, recent.size)
        assertEquals("200", recent.first().id)
    }

    @Test fun xrayReportsDispatchedAction() {
        for ((tag, action) in mapOf("direct" to RuleAction.DIRECT, "reject" to RuleAction.REJECT, "台湾" to RuleAction.PROXY)) {
            val row = xrayConnections("""[{"id":"1","host":"api.ele.me","port":443,"start":10,"network":"tcp","outbound":"$tag"}]""").single()
            assertEquals(action, row.action)
            assertTrue(row.dispatchOnly)
        }
    }
}
