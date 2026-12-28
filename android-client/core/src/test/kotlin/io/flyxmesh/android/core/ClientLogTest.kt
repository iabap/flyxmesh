package io.flyxmesh.android.core

import org.junit.Assert.*
import org.junit.Test

class ClientLogTest {
    @Test fun connectionRecoveryClassification() {
        assertEquals(LogIssue.PERMISSION, LogIssue.from("VPN 授权未完成 · timeout"))
        assertEquals(LogIssue.PORT, LogIssue.from("本地 TCP 端口 7890 已被占用"))
        assertEquals(LogIssue.NODES, LogIssue.from("请先添加此内核支持的节点"))
        assertEquals(LogIssue.TLS, LogIssue.from("TLS 证书失效"))
    }

    @Test fun redactionHandlesPunctuationAndRepeatedPreviews() {
        listOf(
            "UserName=swordfish user_name: 'swordfish text' login=swordfish 账号：swordfish",
            """{"User":"swordfish","private_key":"swordfish key"}""",
            "https://example.org/token(foo)swordfish?q=hidden#swordfish",
            "连接到192.0.2.1. 目标 2001:db8::1. IP:2001:db8::2",
            "http://[2001:db8::23]:8080/private/swordfish"
        ).forEach { line ->
            val value = LogPrivacy.redact(line)
            assertEquals(value, LogPrivacy.redact(value))
            listOf("swordfish", "192.0.2.", "2001:db8", "hidden").forEach {
                assertFalse(value, value.contains(it))
            }
        }
    }

    @Test fun noCredentialsInTheLogBufferOrDiagnostics() {
        val values = listOf(
            "TLS https://name:swordfish@example.org/secret/swordfish?token=swordfish",
            "ss://swordfish@proxy.example:8888",
            "Proxy-Authorization: Bearer swordfish",
            "Cookie: key=secret; app=swordfish",
            """{"password":"swordfish in quotes", "apiKey":"swordfish"}""",
            """token="swordfish \" in quotes"""",
            "密码：swordfish", "bearer swordfish", "access_token=swordfish",
            "192.0.2.1:443 [2001:db8::fa] ::ffff:192.0.2.1 fe80::33%en1",
            "00000000-1234-5678-9012-0abcdefedcba"
        )
        val report = LogSnapshot(values.map { LogEntry(0, "warn", it) }, "", null, null).redactedLines()
        listOf("swordfish", "192.0.2.", "2001:db8", "fe80:", "0abcdefedcba", "in quotes").forEach {
            assertFalse(it, report.contains(it))
        }
        assertTrue(report.contains("TLS"))
        assertEquals("20:34:00 · HTTP 407", LogPrivacy.redact("20:34:00 · HTTP 407"))
    }

    @Test fun countsReflectSearchBeforeLevelAndSummaryCannotContainFreeText() {
        val entries = listOf(LogEntry(1, "warn", "TLS · secret"), LogEntry(2, "error", "TLS 握手失败 secret"),
            LogEntry(3, "info", "TLS 已连接 secret"), LogEntry(4, "error", "其他"))
        val result = LogSnapshot(entries, "secret　tls", "ERROR", 2)
        assertEquals(mapOf("INFO" to 1, "ERROR" to 1), result.counts)
        assertEquals(listOf(entries[1]), result.visible)
        assertEquals(listOf(entries[1]), LogSnapshot(entries, "错误　TLS", null, null).visible)
        assertEquals(LogIssue.TLS, result.latestIssue?.second)
        assertFalse(result.summary().contains("secret"))
        assertTrue(LogSnapshot(entries, "missing", null, null).visible.isEmpty())
        assertNull(LogIssue.from("HTTP 200"))
        assertEquals(LogIssue.AUTH, LogIssue.from("CONNECT · HTTP 407"))
        assertEquals(LogIssue.DNS, LogIssue.from("no such host"))
    }
}
