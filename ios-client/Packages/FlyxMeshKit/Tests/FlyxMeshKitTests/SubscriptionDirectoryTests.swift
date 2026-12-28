import XCTest
@testable import FlyxMeshKit

final class SubscriptionDirectoryTests: XCTestCase {
    func testNodeChangesAcceptOneSidedRecordsAndKeepQueryCounts() throws {
        let added = try JSONDecoder().decode(SubscriptionNodeChanges.self, from: Data(#"{"added":["东京 A"]}"#.utf8))
        let removed = try JSONDecoder().decode(SubscriptionNodeChanges.self, from: Data(#"{"removed":["东京 B"],"added":null}"#.utf8))
        XCTAssertEqual(added.removed, [])
        XCTAssertEqual(removed.added, [])
        let index = NodeChangeDirectory(.init(added: ["东京 A", "香港", "东京 B"], removed: ["东京 b 02", "东京 b 02"]))
        let matches = index.select("B　东 京", filter: .removed)
        XCTAssertEqual(matches.counts, [.all: 3, .added: 1, .removed: 2])
        XCTAssertEqual(matches.rows.map(\.id), [3, 4])
        XCTAssertEqual(index.select("东京", filter: .added).rows.map(\.name), ["东京 A", "东京 B"])
        XCTAssertTrue(index.select("东京 London").rows.isEmpty)
        XCTAssertEqual(index.select().rows.count, 5)
        var feed = feeds[0]
        feed.syncNodeChanges = added
        feed.syncSummary = "新增 1 · 移除 0"
        XCTAssertNil(feed.syncDetail)
        feed.syncSummary = "新增 1 · 移除 0 · 保存的节点选择：A → B"
        XCTAssertEqual(feed.syncDetail, "保存的节点选择：A → B")
        feed.syncSummary = "其他说明"
        XCTAssertEqual(feed.syncDetail, "其他说明")
    }

    private let now = Date(timeIntervalSince1970: 2_000_000_000)
    private var feeds: [SubscriptionFeed] {
        [
            .init(id: "a", name: "Delta", url: "https://edge.example/sensitive?a=secret", kind: "clash",
                  meta: .init(uploadBytes: 50, downloadBytes: 40, totalBytes: 100, expireTime: 2_000_604_800),
                  syncedAt: now, syncError: "同步失败"),
            .init(id: "b", name: "Alpha", kind: "singbox", meta: .init(totalBytes: 50, expireTime: 0), syncError: " "),
            .init(id: "c", name: "Beta", url: "https://other.test/abc", kind: "flyx",
                  meta: .init(downloadBytes: 2, totalBytes: 0, expireTime: 1_999_999_999),
                  syncedAt: now.addingTimeInterval(30)),
            .init(id: "d", name: "Coast", meta: .init(uploadBytes: .max, downloadBytes: 1, totalBytes: 1, expireTime: 253_402_300_800))
        ]
    }

    func testAttentionCombinesReasonsWithoutCountingOfflineOrUnknownQuota() {
        let list = SubscriptionDirectory(feeds, activeID: "b", filter: .attention, now: now)
        XCTAssertEqual(list.feeds.map(\.id), ["a", "c", "d"])
        XCTAssertFalse(list.showsManual)
        XCTAssertEqual(list.counts, [.all: 4, .attention: 3, .expiring: 2, .failed: 1, .low: 2, .offline: 2])
        let future = SubscriptionFeed(name: "Future", meta: .init(downloadBytes: 89, totalBytes: 100, expireTime: 2_000_604_801))
        XCTAssertNil(SubscriptionDirectory([future], activeID: nil, now: now).counts[.attention])
    }

    func testSignedRequestsKeepPathAndQueryOrderAndUseFirstFormat() throws {
        let saved = [SubscriptionFeed(id: "signed", name: "Signed", url: "https://origin.test/sub?a=1&b=2", kind: "clash")]
        func match(_ suffix: String) -> String? {
            SubscriptionPreview("https://origin.test/\(suffix)", format: nil, feeds: saved)?.existingID
        }
        XCTAssertEqual(match("sub?a=1&b=2#fragment"), "signed")
        XCTAssertNil(match("sub?b=2&a=1"))
        XCTAssertNil(match("x/../sub?a=1&b=2"))
        XCTAssertNil(match("x/%2E%2E/sub?a=1&b=2"))
        XCTAssertTrue(isFLYXURL(try subscriptionURL("https://origin.test/sub?format=pxlocal&format=clash")))
        XCTAssertFalse(isFLYXURL(try subscriptionURL("https://origin.test/sub?format=clash&format=pxlocal")))
        for space in ["\u{00a0}", "\u{0085}", "\u{3000}"] {
            XCTAssertNil(SubscriptionPreview("https://origin.test/bad\(space)url", format: nil, feeds: saved))
        }
    }

    func testPreviewOmitsSecretsAndFindsEquivalentMultiFormatLinks() {
        let links = [SubscriptionFeed(id: "saved", name: "Home", url: "https://provider.test/open_api/sub/PRIVATE?format=pxlocal&token=a%2Bb")]
        let value = SubscriptionPreview(" HTTPS://provider.test/open_api/sub/PRIVATE?token=a%2Bb&format=clash#fragment ",
                                        format: nil, feeds: links)
        XCTAssertEqual(value?.host, "provider.test")
        XCTAssertEqual(value?.existingID, "saved")
        XCTAssertEqual(value?.secure, true)
        XCTAssertFalse(String(describing: value).contains("PRIVATE"))
        let local = SubscriptionPreview("http://[::1]:8080/v1?key=secret", format: nil, feeds: links)
        XCTAssertEqual(local?.host, "[::1]:8080")
        XCTAssertEqual(local?.secure, false)
        for text in ["https://user:pass@example.test/path", "https://host:0/", "ftp://example.test", "bad"] {
            XCTAssertNil(SubscriptionPreview(text, format: nil, feeds: links))
        }
    }

    func testStableSortAndSearchNeverLookAtSubscriptionSecrets() {
        func ids(_ order: SubscriptionDirectory.Order = .standard, _ text: String = "") -> [String] {
            SubscriptionDirectory(feeds, activeID: "c", query: text, order: order, now: now).feeds.map(\.id)
        }
        XCTAssertEqual(ids(), ["c", "a", "b", "d"])
        XCTAssertEqual(ids(.expiry), ["c", "a", "b", "d"])
        XCTAssertEqual(ids(.remaining), ["d", "a", "b", "c"])
        XCTAssertEqual(ids(.recent), ["c", "a", "b", "d"])
        XCTAssertEqual(ids(.name), ["b", "c", "d", "a"])
        XCTAssertEqual(ids(.standard, "edge.EXAMPLE　DElta YAML"), ["a"])
        XCTAssertEqual(ids(.standard, "离线 sing-box"), ["b"])
        XCTAssertTrue(ids(.standard, "sensitive").isEmpty)
        XCTAssertTrue(ids(.standard, "secret").isEmpty)
        XCTAssertTrue(SubscriptionDirectory(feeds, activeID: nil, query: "手动 节点").showsManual)
    }
}
