import XCTest
@testable import FlyxMeshKit

final class ConnectionHistoryTests: XCTestCase {
    func testOnlyWebOriginsAreSuggestedForDiagnosticInput() {
        var record = ConnectionRecord(host: "EXAMPLE.org.", port: 443,
            decision: .init(action: .proxy, matchedRuleDescription: "MATCH", layer: .fallback))
        XCTAssertEqual(record.webTraceTarget, "https://example.org")
        record.host = "2001:db8::1"
        record.port = 8080
        XCTAssertEqual(record.webTraceTarget, "http://[2001:db8::1]:8080")
        record.port = 8443
        XCTAssertEqual(record.webTraceTarget, "https://[2001:db8::1]:8443")
        record.port = 80
        record.network = "udp"
        XCTAssertNil(record.webTraceTarget)
        record.network = "tcp"
        record.host = "name@host.example/private"
        XCTAssertNil(record.webTraceTarget)
        record.host = "valid.example"
        record.port = 22
        XCTAssertNil(record.webTraceTarget)
    }

    func testRoutingSummaryMatchesPanelAndExcludesTraceDetails() throws {
        var trace = DomainTraceResult(domain: "EXAMPLE.ORG.", url: URL(string: "https://example.org/private?token=key"),
                                      engine: .singbox, mode: .rule)
        XCTAssertNil(trace.routingSummary)
        trace.dns.addresses = ["203.0.113.3"]
        trace.rule = .init(status: .warning, label: "private rule", action: .proxy, target: "private node", estimated: true)
        trace.route.chain = ["private chain"]
        let raw = try XCTUnwrap(trace.routingSummary)
        let json = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? NSDictionary
        XCTAssertEqual(json, ["type": "flyx-routing-v1", "domain": "example.org", "engine": "singbox",
                             "mode": "rule", "action": "proxy", "estimated": true] as NSDictionary)
        var invalid = DomainTraceResult(domain: "user@bad.example", url: nil, engine: .https, mode: .global)
        invalid.rule.action = .direct
        XCTAssertNil(invalid.routingSummary)
    }

    func testConnectionTermsCanSpanFieldsWithoutMatchingInferredPolicy() {
        var record = ConnectionRecord(host: "img.taobao.com.", port: 443,
            decision: RouteDecision(action: .direct, matchedRuleDescription: "本地分流", layer: .custom,
                                    ruleType: .domainSuffix, ruleValue: "taobao.com"),
            observedRule: "策略组", chain: ["东京", "Prime"])
        record.network = "tcp"
        record.destinationIP = "203.0.113.16"
        XCTAssertTrue(ConnectionSearch(" 淘宝　TCP\t443 直连 113.16 domain-suffix ").matches(record))
        XCTAssertTrue(record.matchesDestination("策略组 东京 prime"))
        XCTAssertFalse(record.matchesDestination("淘宝 udp"))
        record.inferred = true
        XCTAssertFalse(record.matchesDestination("本地分流"))
        XCTAssertFalse(record.matchesDestination("直连"))
        record.observedAction = .reject
        XCTAssertTrue(record.matchesDestination("淘宝 拦截"))
        XCTAssertTrue(record.matchesDestination("拒绝 REJECT"))
        XCTAssertTrue(record.matchesDestination("　 \n"))
    }

    func testActualActionAndAddressSearch() {
        var record = ConnectionRecord(host: "h5.m.taobao.com", port: 443,
            decision: RouteDecision(action: .direct, matchedRuleDescription: "local", layer: .feed))
        XCTAssertEqual(record.actualAction, .direct)
        record.inferred = true
        XCTAssertNil(record.actualAction)
        record.observedAction = .proxy
        XCTAssertEqual(record.actualAction, .proxy)
        XCTAssertTrue(record.matchesDestination("淘宝"))
        XCTAssertTrue(record.matchesDestination("com:443"))
        record.host = "taobao.com.example.org"
        XCTAssertFalse(record.matchesDestination("淘宝"))
        record.host = "fuss10.elemecdn.com"
        XCTAssertTrue(record.matchesDestination("饿了么"))
        record.host = "notele.me"
        XCTAssertFalse(record.matchesDestination("饿了么"))
        record.host = "2001:db8::1"
        XCTAssertEqual(record.endpoint, "[2001:db8::1]:443")
    }

    func testControllerOffsetIsAppliedBeforeTimeFiltering() throws {
        let local = try XCTUnwrap(ConnectionRecord.controllerDate("2026-12-13T18:30:00.123456789+08:00"))
        let utc = try XCTUnwrap(ConnectionRecord.controllerDate("2026-12-13T10:30:00.123456789Z"))
        XCTAssertEqual(local, utc)
        XCTAssertEqual(try XCTUnwrap(ConnectionRecord.controllerDate("2026-12-13T18:30:00+08:00")),
                       try XCTUnwrap(ConnectionRecord.controllerDate("2026-12-13T10:30:00Z")))
    }

    func testDispatchReportsOutbound() {
        for (tag, action) in [("direct", RuleAction.direct), ("reject", .reject), ("proxy", .proxy)] {
            let payload = #"[{"id":"c0a80101-4ca2-4185-9600-86ebfa38ef40","start":1735700000000,"host":"h5.elenet.me","port":443,"network":"tcp","outbound":"\#(tag)"}]"#
            let first = XrayRuntime.records(json: payload, config: AppConfig()).first
            XCTAssertEqual(first?.actualAction, action)
            XCTAssertEqual(first?.dispatchOnly, true)
            XCTAssertEqual(first?.date.timeIntervalSince1970, 1735700000)
        }
    }
}
