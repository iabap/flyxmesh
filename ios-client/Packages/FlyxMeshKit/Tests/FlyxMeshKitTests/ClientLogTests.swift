import XCTest
@testable import FlyxMeshKit

final class ClientLogTests: XCTestCase {
    func testConnectionRecoveryClassification() {
        XCTAssertEqual(LogIssue("VPN 配置权限不足 · timeout"), .permission)
        XCTAssertEqual(LogIssue("本地 TCP 端口 7890 已被占用"), .port)
        XCTAssertEqual(LogIssue("找不到可用的中转节点，请检查配置"), .nodes)
        XCTAssertEqual(LogIssue("TLS 证书失效"), .tls)
    }

    func testTunnelClearHasACutoffAndPreservesLogsAfterConfirmation() throws {
        let logger = LogStore()
        logger.log(.debug, "before")
        let cutoff = try XCTUnwrap(logger.entries.last?.date)
        let request = TunnelIPC.Request(command: .clearLogs, logCutoff: cutoff)
        let received = try TunnelIPC.Request.decode(request.encoded())
        XCTAssertEqual(received, request)
        XCTAssertThrowsError(try TunnelIPC.Request(command: .clearLogs).encoded())
        logger.log(.info, "after", at: cutoff.addingTimeInterval(1))
        logger.clear(through: received.logCutoff)
        XCTAssertEqual(logger.entries.map(\.message), ["after"])
        logger.clear(through: received.logCutoff)
        XCTAssertEqual(logger.entries.map(\.message), ["after"])
        logger.clear()
        XCTAssertTrue(logger.entries.isEmpty)
    }

    func testLogSummaryOmitsFreeFormTextAndCountsOnlyMatchingEntries() {
        let start = Date()
        let entries = [
            LogEntry(date: start.addingTimeInterval(-1), level: .warning, message: "TLS · secret"),
            LogEntry(date: start, level: .error, message: "TLS 握手失败 secret"),
            LogEntry(date: start, level: .info, message: "TLS 已连接 secret"),
            LogEntry(date: start, level: .error, message: "其他")
        ]
        let result = LogSnapshot(entries, query: "secret　tls", level: .error, since: start)
        XCTAssertEqual(result.counts, [.error: 1, .info: 1])
        XCTAssertEqual(result.visible, [entries[1]])
        XCTAssertEqual(LogSnapshot(entries, query: "错误　TLS", level: nil, since: nil).visible, [entries[1]])
        XCTAssertEqual(result.latestIssue?.1, .tls)
        XCTAssertFalse(result.summary.contains("secret"))
        XCTAssertTrue(LogSnapshot(entries, query: "missing", level: nil, since: nil).visible.isEmpty)
        XCTAssertNil(LogIssue("HTTP 200"))
        XCTAssertEqual(LogIssue("CONNECT · HTTP 407"), .auth)
        XCTAssertEqual(LogIssue("no such host"), .dns)
    }

    func testRedactionHandlesPunctuationAndRepeatedPreviews() {
        let lines = [
            #"UserName=swordfish user_name: 'swordfish text' login=swordfish 账号：swordfish"#,
            #"{"User":"swordfish","private_key":"swordfish key"}"#,
            "https://example.org/token(foo)swordfish?q=hidden#swordfish",
            "连接到192.0.2.1. 目标 2001:db8::1. IP:2001:db8::2",
            "http://[2001:db8::23]:8080/private/swordfish"
        ]
        for line in lines {
            let value = LogStore.redact(line)
            XCTAssertEqual(LogStore.redact(value), value)
            for secret in ["swordfish", "192.0.2.", "2001:db8", "hidden"] {
                XCTAssertFalse(value.contains(secret), value)
            }
        }
    }

    func testRedactionOfFreeFormHeadersAndKeysPreservesErrorType() {
        let lines = [
            "TLS https://name:swordfish@example.org/secret/swordfish?token=swordfish",
            "ss://swordfish@proxy.example:8888",
            "Proxy-Authorization: Bearer swordfish",
            "Cookie: key=secret; app=swordfish",
            #"{"password":"swordfish in quotes", "apiKey":"swordfish"}"#,
            #"token="swordfish \" in quotes""#,
            "密码：swordfish", "Bearer swordfish", "access_token=swordfish",
            "192.0.2.1:443 [2001:db8::fa] ::ffff:192.0.2.1 fe80::33%en1",
            "00000000-1234-5678-9012-0abcdefedcba"
        ]
        let report = lines.map(LogStore.redact).joined(separator: "\n")
        for secret in ["swordfish", "192.0.2.", "2001:db8", "fe80:", "0abcdefedcba", "in quotes"] {
            XCTAssertFalse(report.contains(secret), secret)
        }
        XCTAssertTrue(report.contains("TLS"))
        XCTAssertEqual(LogStore.redact("20:34:00 · HTTP 407"), "20:34:00 · HTTP 407")
    }
}
