import XCTest
@testable import FlyxMeshKit

final class RuleDirectoryTests: XCTestCase {
    private let custom: [CustomRule] = [
        .init(id: "off", type: .domainSuffix, value: "cloud.test", action: .reject, enabled: false),
        .init(id: "first", type: .domainSuffix, value: "*.Cloud.test", action: .proxy, target: "东京"),
        .init(id: "other", type: .domain, value: "cloud.test", action: .direct),
        .init(id: "next", type: .domainSuffix, value: "cloud.test.", action: .direct)
    ]
    private let rule = FeedRule(type: .domainSuffix, value: "cloud.test", action: .direct)

    func testPlacementMatchesOnlyOtherEnabledRulesAndPreservesIdentity() throws {
        var draft = custom[3]
        let plan = RulePlacement(rules: custom, editingID: draft.id)
        XCTAssertEqual(plan.index, 3)
        XCTAssertEqual(plan.equivalent(type: .domainSuffix, value: "*.CLOUD.test."), 1)
        XCTAssertNil(plan.equivalent(type: .domainKeyword, value: "cloud.test"))
        XCTAssertNil(plan.equivalent(type: .ipCIDR, value: "cloud.test"))
        XCTAssertEqual(RulePlacement(rules: custom, editingID: "first").equivalent(type: .domainSuffix, value: "cloud.test"), 3)
        draft.action = .reject
        let pinned = try RulePlacement.applying(draft, to: custom, editing: true, pin: true)
        XCTAssertEqual(pinned.map(\.id), ["next", "off", "first", "other"])
        XCTAssertEqual(pinned[0].action, .reject)
        XCTAssertEqual(pinned[0].value, "cloud.test")
        XCTAssertEqual(try RulePlacement.applying(draft, to: custom, editing: true, pin: false).map(\.id), custom.map(\.id))
        XCTAssertThrowsError(try RulePlacement.applying(draft, to: [], editing: true, pin: true))
        XCTAssertThrowsError(try RulePlacement.applying(draft, to: custom, editing: false, pin: false))
        draft.id = "new"
        XCTAssertEqual(RulePlacement(rules: custom, editingID: nil).index, custom.count)
        XCTAssertEqual(try RulePlacement.applying(draft, to: custom, editing: false, pin: false).last?.id, "new")
        XCTAssertEqual(try RulePlacement.applying(draft, to: custom, editing: false, pin: true).first?.id, "new")
    }

    func testPriorityAndCountsAreComputedBeforeFiltering() {
        let index = RuleDirectory(custom: custom)
        XCTAssertEqual(index.select(query: "东京　SUFFIX 代理").rows.map(\.index), [1])
        let filtered = index.select(query: "cloud 直连", filter: .overridden)
        XCTAssertEqual(filtered.rows.map(\.index), [3])
        XCTAssertEqual(filtered.rows.first?.overriddenBy, 1)
        XCTAssertEqual(filtered.counts, [.all: 2, .direct: 2, .overridden: 1])
        XCTAssertEqual(index.select(filter: .disabled).rows.map(\.id), ["off"])
        XCTAssertEqual(index.select(query: "域名后缀").rows.filter(\.enabled).map(\.id), ["first", "next"])
        XCTAssertTrue(index.select(query: "no match").rows.isEmpty)
    }

    func testFeedLookupIncludesHiddenPrecedenceAndExactMatches() throws {
        let exact = RouteDecision(action: .direct, matchedRuleDescription: "", layer: .feed,
                                  ruleType: .domainSuffix, ruleValue: rule.value)
        let index = RuleDirectory(custom: custom, subscription: [rule, .init(type: .domain, value: rule.value, action: .direct)],
                                  disabled: [rule.signature])
        let selected = index.select(exact: exact)
        XCTAssertEqual(selected.rows.count, 1)
        let match = try XCTUnwrap(selected.rows.first)
        XCTAssertFalse(match.enabled)
        XCTAssertEqual(match.editableOverride?.id, "first")
        XCTAssertEqual(match.overriddenBy, 1)
        let inactive = RuleDirectory(custom: [custom[0]], subscription: [rule]).rows.first
        XCTAssertEqual(inactive?.editableOverride?.id, "off")
        XCTAssertNil(inactive?.overriddenBy)
    }

    func testRestoringALegacyExclusionOnlyChangesTheVisibleSubscription() {
        let first = SubscriptionFeed(id: "a", name: "Alpha", rules: [rule])
        let other = SubscriptionFeed(id: "b", name: "Beta", rules: [rule])
        var config = AppConfig(activeFeedID: "a", feeds: [first, other], disabledFeedRules: ["domain_suffix,*.Cloud.test."])
        config.setFeedRuleDisabled(false, rule: rule, feedID: "b")
        XCTAssertTrue(config.enabledFeedRules(in: first).isEmpty)
        config.setFeedRuleDisabled(false, rule: rule, feedID: "a")
        XCTAssertEqual(config.enabledFeedRules(in: first), [rule])
        XCTAssertTrue(config.enabledFeedRules(in: config.feeds[1]).isEmpty)
        XCTAssertEqual(config.feeds[1].disabledFeedRules, [rule.signature])
    }
}
