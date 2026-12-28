import XCTest
@testable import FlyxMeshKit

final class SubscriptionDocumentsTests: XCTestCase {
    private let feed = SubscriptionFeed(id: "test-source", name: "Test", url: "https://subscriptions.example/path")
    private func bundle(_ bodies: [SubscriptionFormat: Data]) -> SubscriptionImport {
        SubscriptionImport(feed: feed, profiles: [], bodies: bodies, formatErrors: [:])
    }

    func testSubscriptionMessagesKeepStatusButDoNotEchoSignedURLs() {
        let hidden = URL(string: "https://subscription.example/private?token=secret")!
        let failure = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: hidden])
        XCTAssertEqual(SubscriptionService.failureMessage(failure), "订阅下载超时，请检查网络后重试")
        XCTAssertTrue(SubscriptionService.failureMessage(URLError(.cannotFindHost)).contains("DNS"))
        for (status, hint) in [(403, "拒绝"), (404, "地址"), (429, "频繁"), (503, "稍后"), (504, "超时")] {
            let text = SubscriptionService.failureMessage(FlyxMeshError.httpStatus(status))
            XCTAssertTrue(text.contains(hint) && text.contains("HTTP \(status)"))
        }
    }

    func testReadersSeeOnlyTheDocumentsFromTheirConfigRevision() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try SharedStore(directory: root)
        let tunnel = try SharedStore(directory: root)
        let initial = AppConfig(activeFeedID: feed.id, feeds: [feed])
        try app.saveConfig(initial)
        try app.saveFeedBody(Data("legacy".utf8), feedID: feed.id, format: .clash)
        XCTAssertEqual(try tunnel.loadFeedBody(for: feed, format: .clash), Data("legacy".utf8))

        let first = bundle([.clash: Data("one".utf8), .base64: Data("backup".utf8)])
        let committed = try app.saveConfig(initial, download: first)
        let fromTunnel = try XCTUnwrap(tunnel.loadConfig().activeFeed)
        XCTAssertNotNil(fromTunnel.bodyRevision)
        XCTAssertEqual(fromTunnel, committed.activeFeed)
        XCTAssertEqual(try tunnel.loadFeedBody(for: fromTunnel, format: .clash), Data("one".utf8))
        XCTAssertTrue(tunnel.hasFeedBody(for: fromTunnel, format: .base64))
        XCTAssertNil(try app.loadFeedBody(for: feed, format: .clash))

        var missing = bundle([.clash: Data("should not replace".utf8)])
        missing.formatErrors[.base64] = "missing"
        var checked = committed
        XCTAssertFalse(missing.applyDownload(to: &checked, allowFirstSource: false, store: app))
        XCTAssertEqual(checked.activeFeed?.bodyRevision, fromTunnel.bodyRevision)
        XCTAssertEqual(try app.loadFeedBody(feedID: feed.id, format: .clash), Data("one".utf8))

        let second = bundle([.clash: Data("two".utf8)])
        let latest = try app.saveConfig(committed, download: second)
        XCTAssertNotEqual(latest.activeFeed?.bodyRevision, fromTunnel.bodyRevision)
        XCTAssertNil(try tunnel.loadFeedBody(for: fromTunnel, format: .clash))
        XCTAssertEqual(try tunnel.loadFeedBody(feedID: feed.id, format: .clash), Data("two".utf8))
        XCTAssertFalse(tunnel.hasFeedBody(feedID: feed.id, format: .base64))
        XCTAssertFalse(latest.canSync(fromTunnel))
    }

    func testFailedPullMergesWithWidgetChangesButNeverWithANewerDownload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try SharedStore(directory: root)
        let widget = try SharedStore(directory: root)
        var saved = feed
        saved.syncedAt = Date(timeIntervalSince1970: 1)
        saved.attemptedAt = saved.syncedAt
        saved.syncError = "optional format not available"
        XCTAssertTrue(saved.partialSync)
        try app.saveConfig(AppConfig(activeFeedID: feed.id, feeds: [saved]))
        var latest = try widget.loadConfig()
        latest.mode = .direct
        latest.feeds[0].autoSync = true
        try widget.saveConfig(latest)
        let attempted = Date(timeIntervalSince1970: 60)
        let updated = try XCTUnwrap(app.recordSyncFailure(for: saved, message: "HTTP 503 https://example.org/signed?token=private", now: attempted))
        XCTAssertEqual(updated.mode, .direct)
        XCTAssertEqual(updated.activeFeed?.ignoringSyncNotice, latest.activeFeed?.ignoringSyncNotice)
        XCTAssertEqual(updated.activeFeed?.attemptedAt, attempted)
        XCTAssertEqual(updated.activeFeed?.partialSync, false)
        XCTAssertEqual(updated.activeFeed?.syncError?.contains("private"), false)
        XCTAssertEqual(try widget.loadConfig(), updated)

        latest.feeds[0].syncedAt = attempted
        try widget.saveConfig(latest)
        XCTAssertNil(try app.recordSyncFailure(for: saved, message: "old failure"))
        XCTAssertEqual(try widget.loadConfig(), latest)
        try widget.saveConfig(AppConfig())
        XCTAssertNil(try app.recordSyncFailure(for: saved, message: "old failure"))
        XCTAssertTrue(try widget.loadConfig().feeds.isEmpty)
    }

    func testWriteFailureAndStaleSavesLeavePublishedDataIntact() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = try SharedStore(directory: root)
        let initial = AppConfig(activeFeedID: feed.id, feeds: [feed])
        let old = try store.saveConfig(initial, download: bundle([.clash: Data("old".utf8)]))
        let body = Data(repeating: 42, count: SubscriptionFormat.pxlocal.limit + 1)
        XCTAssertThrowsError(try store.saveConfig(old, download: bundle([.clash: Data("new".utf8), .pxlocal: body])))
        XCTAssertThrowsError(try store.saveConfig(old, ifUnchanged: initial, download: bundle([.clash: Data("raced".utf8)])))
        let path = root.appendingPathComponent("config.json")
        let held = root.appendingPathComponent("config.held")
        try files.moveItem(at: path, to: held)
        try files.createDirectory(at: path, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.saveConfig(old, download: bundle([.clash: Data("new".utf8)])))
        try files.removeItem(at: path)
        try files.moveItem(at: held, to: path)
        XCTAssertEqual(try store.loadConfig().activeFeed?.bodyRevision, old.activeFeed?.bodyRevision)
        XCTAssertEqual(try store.loadFeedBody(feedID: feed.id, format: .clash), Data("old".utf8))
        let folder = root.appendingPathComponent("feeds").appendingPathComponent(feed.id)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("rev-") }.count, 1)
    }
}
