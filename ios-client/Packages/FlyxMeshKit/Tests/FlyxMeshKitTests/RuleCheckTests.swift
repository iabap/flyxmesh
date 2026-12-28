import XCTest
@testable import FlyxMeshKit

final class RuleCheckTests: XCTestCase {
    private let rules: [CustomRule] = [
        .init(id: "off", type: .domain, value: "api.cloud.test", action: .reject, enabled: false),
        .init(id: "suffix", type: .domainSuffix, value: "Cloud.Test", action: .proxy),
        .init(id: "keyword", type: .domainKeyword, value: "api", action: .direct),
        .init(id: "numbers", type: .domainKeyword, value: "203", action: .reject),
        .init(id: "range", type: .ipCIDR, value: "203.0.113.0/24", action: .direct),
        .init(id: "v6", type: .ipCIDR, value: "2001:db8::/32", action: .proxy),
        .init(id: "process", type: .processName, value: "api.cloud.test", action: .reject)
    ]

    func testOrderAndDecisionMatchWithoutResolution() throws {
        let sample = try RuleCheck(" https://API.CLOUD.test.:443/v1?token=PRIVATE ", rules: rules)
        XCTAssertEqual(sample.host, "api.cloud.test")
        XCTAssertEqual(sample.matches.map(\.id), ["off", "suffix", "keyword"])
        XCTAssertEqual(sample.firstEnabled?.index, 1)
        let engine = RuleEngine(customRules: rules)
        for (host, winner) in [("API.Cloud.test", "suffix"), ("203.0.113.127", "range"),
                               ("[2001:db8::203]", "v6"), ("api.test", "keyword")] {
            let sample = try RuleCheck(host, rules: rules)
            XCTAssertEqual(sample.firstEnabled?.id, winner)
            XCTAssertEqual(engine.evaluate(host: sample.host).ruleID, winner)
        }
        XCTAssertTrue(try RuleCheck("fakecloud.test", rules: rules).matches.isEmpty)
        XCTAssertTrue(try RuleCheck("127.0.0.1", rules: rules).local)
        XCTAssertTrue(try RuleCheck("router.local", rules: rules).local)
        XCTAssertNil(try RuleCheck("api.cloud.test", rules: [rules[0]]).firstEnabled)
    }

    func testInvalidTargetsNeverEchoSensitiveInput() {
        for input in ["", "a b", "https://user:PRIVATE@example.test", "ftps://example.test/x", "[example.test]",
                      "cloud.test/path?token=PRIVATE", "203.0.113.0/24", "1.999.0.1", "[::1", "[[::1]]"] {
            XCTAssertThrowsError(try RuleCheck(input, rules: rules)) {
                XCTAssertFalse($0.localizedDescription.contains("PRIVATE"))
            }
        }
    }
}
