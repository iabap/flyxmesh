import NetworkExtension
import XCTest
@testable import FlyxMeshKit

final class OnDemandScopeTests: XCTestCase {
    func testAllNetworkProfileRemainsCompatibleAndDisabledRulesAreIgnored() {
        let initial = NEOnDemandRuleConnect()
        XCTAssertEqual(OnDemandScope(enabled: true, rules: [initial]), .all)
        XCTAssertEqual(OnDemandScope(enabled: false, rules: [initial]), .off)
        XCTAssertTrue(OnDemandScope.off.rules?.isEmpty == true)
        XCTAssertEqual(OnDemandScope.all.rules?.count, 1)
    }

    func testNetworkRestrictionPreservesExistingSessions() throws {
        var scopes: [OnDemandScope] = [.wifi]
        #if os(iOS)
        scopes.append(.cellular)
        #endif
        for scope in scopes {
            let rules = try XCTUnwrap(scope.rules)
            XCTAssertEqual(rules.count, 2)
            XCTAssertEqual(rules.first?.action, .connect)
            XCTAssertEqual(rules.last?.interfaceTypeMatch, .any)
            XCTAssertEqual(rules.last?.action, .ignore)
            XCTAssertEqual(OnDemandScope(enabled: true, rules: rules), scope)
        }
    }

    func testUnfamiliarRulesAreNeverReportedAsAllNetworks() throws {
        let restricted = NEOnDemandRuleConnect()
        restricted.ssidMatch = ["Office"]
        let unknown: [[NEOnDemandRule]] = [
            [], [restricted], [NEOnDemandRuleDisconnect()],
            [NEOnDemandRuleConnect(), NEOnDemandRuleDisconnect()]
        ]
        for rules in unknown { XCTAssertEqual(OnDemandScope(enabled: true, rules: rules), .custom) }
        XCTAssertNil(OnDemandScope.custom.rules)
        XCTAssertFalse(OnDemandScope.options.contains(.custom))
    }
}
