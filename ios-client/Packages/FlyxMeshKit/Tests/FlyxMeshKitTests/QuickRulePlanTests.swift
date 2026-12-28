import XCTest
@testable import FlyxMeshKit

final class QuickRulePlanTests: XCTestCase {
    func testUpdatesEffectiveRuleWithoutDroppingAlternatives() throws {
        let disabled = CustomRule(id: "d", type: .domain, value: "shop.example.org", action: .reject, enabled: false)
        let active = CustomRule(id: "a", type: .domain, value: "shop.example.org", action: .proxy, target: "Pacific")
        let fallback = CustomRule(id: "f", type: .domainSuffix, value: "example.org", action: .direct)
        let rules = [disabled, active, fallback]
        let plan = try QuickRulePlan(host: "Shop.Example.ORG.", includeSubdomains: false, rules: rules)
        XCTAssertEqual(plan.existing, active)
        XCTAssertFalse(plan.unchanged(.proxy))
        XCTAssertEqual(try plan.applying(to: rules, action: .proxy), [active, disabled, fallback])
        let changed = try plan.applying(to: rules, action: .direct)
        XCTAssertEqual(changed.map(\.id), ["a", "d", "f"])
        XCTAssertNil(changed[0].target)
        XCTAssertEqual(changed[0].action, .direct)
        XCTAssertThrowsError(try plan.applying(to: [disabled, active], action: .direct))
        let noChange = try QuickRulePlan(host: active.value, includeSubdomains: false, rules: changed)
        XCTAssertTrue(noChange.unchanged(.direct))
        XCTAssertEqual(try noChange.applying(to: changed, action: .direct), changed)
    }

    func testSuffixScopeCountsOnlyNestedEnabledDomains() throws {
        let rules = [
            CustomRule(type: .domain, value: "example.org", action: .direct),
            CustomRule(type: .domainSuffix, value: "api.example.org", action: .proxy),
            CustomRule(type: .domain, value: "notexample.org", action: .proxy),
            CustomRule(type: .domain, value: "cdn.example.org", action: .direct, enabled: false),
            CustomRule(type: .domainKeyword, value: "a.example.org", action: .direct)
        ]
        let plan = try QuickRulePlan(host: "example.org", includeSubdomains: true, rules: rules)
        XCTAssertNil(plan.existing)
        XCTAssertEqual(plan.overriddenCount, 2)
        let next = try plan.applying(to: rules, action: .reject)
        XCTAssertEqual(next[0].type, .domainSuffix)
        XCTAssertEqual(Array(next.dropFirst()), rules)
    }

    func testSingleAddressesAndInvalidTargets() throws {
        let old = CustomRule(id: "ip", type: .ipCIDR, value: "2001:0db8::1/128", action: .proxy, enabled: false)
        let v6 = try QuickRulePlan(host: "[2001:db8::1]", includeSubdomains: true, rules: [old])
        XCTAssertEqual(v6.existing, old)
        XCTAssertEqual(v6.value, "2001:db8::1/128")
        XCTAssertFalse(v6.unchanged(.proxy))
        let updated = try v6.applying(to: [old], action: .proxy)
        XCTAssertEqual(updated.first?.id, old.id)
        XCTAssertTrue(updated.first?.enabled == true)
        let v4 = try QuickRulePlan(host: "192.0.2.7", includeSubdomains: true, rules: [])
        XCTAssertEqual(v4.value, "192.0.2.7/32")
        for input in ["", "https://example.org/private", "192.0.2.0/24", "shop.example:443", "*.example.org"] {
            XCTAssertThrowsError(try QuickRulePlan(host: input, includeSubdomains: false, rules: []))
        }
    }
}
