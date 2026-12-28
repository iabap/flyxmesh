import Foundation
import XCTest
@testable import FlyxMeshKit

final class LocalImportPlanTests: XCTestCase {
    let link = "https://member:secret@edge.example:443#Tokyo"
    let second = "https://other:secret@osaka.example:443?insecure=1#Osaka"
    let subscription = "https://sub.example/subscription?token=private"
    let json = #"{"outbounds":[{"type":"http","tag":"Test","server":"edge.example","server_port":443,"tls":{"enabled":true}}]}"#

    func testBase64KeepsEarlierEditsAndCountsOnlyNewUniqueLinks() throws {
        var local = try ShareURIParser.parse(link)
        local.name = "Edited"
        local.upstreamIP = "192.0.2.4"
        let source = AppConfig(active: local.id, profiles: [local])
        let raw = ["# ignored", "", link, link, "broken", subscription, second, second].joined(separator: "\r\n")
        let plan = try LocalImportPlan.shares(Data(raw.utf8).base64EncodedString(), source: source)
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan.existing, 1)
        XCTAssertEqual(plan.repeated, 2)
        XCTAssertEqual(plan.subscriptionLinks, 1)
        XCTAssertEqual(plan.invalid, 1)
        XCTAssertEqual(plan.insecure, 1)
        XCTAssertEqual(plan.protocols, "HTTPS 1")
        let next = try plan.applying(to: source, activate: false)
        XCTAssertEqual(next.profiles.first, local)
        XCTAssertEqual(next.profiles.count, 2)
        XCTAssertEqual(next.active, local.id)
        XCTAssertThrowsError(try plan.applying(to: next, activate: true))
        let duplicate = try LocalImportPlan.shares(link, source: next)
        XCTAssertFalse(duplicate.canSave)
        XCTAssertThrowsError(try duplicate.applying(to: next, activate: false))
    }

    func testSwitchingAwayFromCurrentSubscriptionIsOptIn() throws {
        var old = try ShareURIParser.parse(second)
        old.feed = "current"
        let config = AppConfig(active: old.id, activeFeedID: "current", profiles: [old], feeds: [.init(id: "current", name: "Current")])
        let plan = try LocalImportPlan.shares(link, source: config)
        XCTAssertFalse(plan.activateInitially)
        XCTAssertTrue(plan.canActivate)
        XCTAssertEqual(try plan.applying(to: config, activate: false).activeFeedID, "current")
        var switched = try plan.applying(to: config, activate: true)
        XCTAssertNil(switched.activeFeedID)
        XCTAssertEqual(switched.activeProfile?.host, "edge.example")
        switched.activateFeed("current")
        XCTAssertEqual(switched.active, old.id)
        let unsupported = try LocalImportPlan.shares("socks5://socks.example:1080", source: config)
        XCTAssertFalse(unsupported.canActivate)
        XCTAssertEqual(try unsupported.applying(to: config, activate: true).activeFeedID, "current")
    }

    func testOfflinePreviewsDoNotReplaceOrDuplicateLocalDocuments() throws {
        let feed = SubscriptionFeed(id: "f", name: "Offline", kind: "singbox")
        let source = AppConfig(feeds: [feed])
        let duplicate = try LocalImportPlan.offline(json, source: source, name: "Different") { _, _ in Data((self.json + "\n").utf8) }
        XCTAssertFalse(duplicate.canSave)
        XCTAssertThrowsError(try duplicate.applying(to: source, activate: true))
        let plan = try LocalImportPlan.offline(json, source: source, name: "Offline")
        XCTAssertTrue(plan.renamed)
        XCTAssertEqual(plan.subscription?.feed.name, "Offline 2")
        XCTAssertEqual(plan.compatible, 1)
        let stored = try plan.applying(to: source, activate: false)
        XCTAssertEqual(stored.feeds.first, feed)
        XCTAssertNil(stored.activeFeedID)
        XCTAssertEqual(try plan.applying(to: source, activate: true).activeFeedID, plan.subscription?.feed.id)
    }

    func testOfflineDocumentDoesNotRetainSignedAddressesOrExposePrivateLabels() throws {
        for address in [subscription, "https://sub.test/?%74oken=private", "https://sub.test/?X-Amz-Signature=private"] {
            let mixed = "\(link)\n\(address)\n"
            XCTAssertThrowsError(try ShareURIParser.parse(address))
            for input in [mixed, Data(mixed.utf8).base64EncodedString()] {
                XCTAssertThrowsError(try LocalImportPlan.offline(input, source: .init())) {
                    XCTAssertTrue($0.localizedDescription.contains("订阅地址"))
                    XCTAssertFalse($0.localizedDescription.contains("private"))
                }
            }
        }
        for label in ["Token=private", "x/signature", "password: private", String(repeating: "c", count: 40)] {
            let result = try LocalImportPlan.offline(json, source: .init(), name: label)
            XCTAssertEqual(result.subscription?.feed.name, "离线订阅")
        }
        XCTAssertEqual(try LocalImportPlan.offline(second, source: .init()).count, 1)
    }

    func testNeverTurnsSubscriptionPathsOrSignedLinksIntoHTTPSProxies() throws {
        let plan = try LocalImportPlan.shares([subscription, "https://sub.test/?%74oken=secret", "https://edge.test/api/private"].joined(separator: "\n"),
                                             source: .init())
        XCTAssertEqual(plan.subscriptionLinks, 3)
        XCTAssertFalse(plan.canSave)
        XCTAssertThrowsError(try LocalImportPlan.offline("{\"password\":\"secret\"", source: .init())) {
            XCTAssertFalse($0.localizedDescription.contains("secret"))
        }
    }
}
