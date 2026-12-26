package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class ConnectionHistoryTest {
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
