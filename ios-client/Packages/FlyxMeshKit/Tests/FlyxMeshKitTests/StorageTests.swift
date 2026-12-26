import Foundation
import XCTest
@testable import FlyxMeshKit

final class StorageTests: XCTestCase {
    @MainActor func testDiagnosticsWaitForSelectionsQueuedDuringReload() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        var applied: [String] = []
        let updates = TunnelIPC.ConfigUpdates { request in
            if request.nodeID == "first" {
                signal.yield()
                for await _ in resume { break }
            }
            applied.append(request.nodeID ?? "reload")
        }
        updates.enqueue(.init(command: .switchNode, nodeID: "first"))
        for await _ in started { break }
        updates.enqueue(.init(command: .switchNode, nodeID: "second"))
        updates.enqueue(.init(command: .switchNode, nodeID: "last"))
        updates.enqueue(.init(command: .reloadConfig))
        release.yield()
        await updates.waitUntilIdle()
        XCTAssertEqual(applied, ["first", "last"])
        XCTAssertFalse(updates.hasPending)
    }

    func testConnectionStatusIgnoresTrafficButTracksRoutingChanges() {
        var snapshot = TunnelSnapshot(state: .running)
        let original = snapshot.connectionStatus
        snapshot.updatedAt.addTimeInterval(1)
        snapshot.samples = [TrafficSample(date: snapshot.updatedAt, uploadedBytes: 20, downloadedBytes: 60)]
        XCTAssertEqual(snapshot.connectionStatus, original)
        snapshot.policyMembers = ["Proxy": "Tokyo"]
        XCTAssertNotEqual(snapshot.connectionStatus, original)
        let routed = snapshot.connectionStatus
        snapshot.activeNodeID = "node-2"
        XCTAssertNotEqual(snapshot.connectionStatus, routed)
        let switched = snapshot.connectionStatus
        snapshot.state = .stopped
        XCTAssertNotEqual(snapshot.connectionStatus, switched)
    }

    func testParseProvisioningAppGroupsFromCMSWrappedPlist() throws {
        let groups = ["group.io.example.resigned", "group.io.example.extra"]
        XCTAssertEqual(try SharedStore.parseProvisioningAppGroups(from: provisioningProfile(groups)), groups)
    }

    func testParseProvisioningAppGroupsRejectsInvalidOrMissingData() throws {
        XCTAssertEqual(SharedStore.parseProvisioningAppGroups(from: Data([0x30, 0xFF, 0x00])), [])
        XCTAssertEqual(SharedStore.parseProvisioningAppGroups(from: Data("<plist>truncated".utf8)), [])
        XCTAssertEqual(try SharedStore.parseProvisioningAppGroups(from: provisioningProfile(nil)), [])
        XCTAssertEqual(try SharedStore.parseProvisioningAppGroups(from: provisioningProfile("group.wrong.type")), [])
    }

    func testCandidateAppGroupsKeepProfileDerivedAndDefaultOrder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostURL = root.appendingPathComponent("Resigned.app")
        let host = try fixtureBundle(at: hostURL, identifier: "io.example.resigned",
                                     groups: ["group.rewritten", "group.rewritten", "group.io.example.resigned"])
        let tunnel = try fixtureBundle(at: hostURL.appendingPathComponent("PlugIns/FlyxMeshTunnel.appex"),
                                       identifier: "io.example.custom-extension",
                                       groups: ["group.extension", "group.rewritten"])

        XCTAssertEqual(SharedStore.candidateAppGroups(bundle: host),
                       ["group.rewritten", "group.io.example.resigned", SharedStore.appGroup])
        XCTAssertEqual(SharedStore.candidateAppGroups(bundle: tunnel),
                       ["group.extension", "group.rewritten", "group.io.example.resigned", SharedStore.appGroup])
    }

    func testCandidateAppGroupsFallBackToHostProfileAndExtensionSuffix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostURL = root.appendingPathComponent("Resigned.app")
        _ = try fixtureBundle(at: hostURL, identifier: "io.example.resigned", groups: ["group.rewritten"])
        let nested = try fixtureBundle(at: hostURL.appendingPathComponent("PlugIns/FlyxMeshTunnel.appex"),
                                       identifier: "io.example.custom-extension")
        let detached = try fixtureBundle(at: root.appendingPathComponent("FlyxMeshTunnel.appex"),
                                         identifier: "io.flyxmesh.ios.tunnel")

        XCTAssertEqual(SharedStore.candidateAppGroups(bundle: nested),
                       ["group.rewritten", "group.io.example.resigned", SharedStore.appGroup])
        XCTAssertEqual(SharedStore.candidateAppGroups(bundle: detached), [SharedStore.appGroup])
    }

    private func provisioningProfile(_ groups: Any?) throws -> Data {
        var entitlements: [String: Any] = [:]
        entitlements["com.apple.security.application-groups"] = groups
        let payload = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": entitlements],
                                                         format: .xml, options: 0)
        return Data([0x30, 0x82, 0xFF, 0x00]) + payload + Data([0x00, 0xFF, 0x82, 0x30])
    }

    private func fixtureBundle(at url: URL, identifier: String, groups: [String]? = nil) throws -> Bundle {
        #if os(macOS)
        let contents = url.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        #else
        let contents = url
        let resources = url
        #endif
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier],
                                                      format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        if let groups {
            try provisioningProfile(groups).write(to: resources.appendingPathComponent("embedded.mobileprovision"))
        }
        return try XCTUnwrap(Bundle(url: url))
    }

    func testSharedStoreAndTunnelIPC() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try SharedStore(directory: directory)
        let second = try SharedStore(directory: directory)
        XCTAssertEqual(try first.loadConfig(), AppConfig())
        XCTAssertNil(try second.loadSnapshot())
        let config = AppConfig(mode: .global, customRules: [CustomRule(type: .domain, value: "example.org", action: .reject)])
        try first.saveConfig(config)
        XCTAssertEqual(try second.loadConfig(), config)
        try first.saveFeedBody(Data(), feedID: "fixture", format: .singbox)
        XCTAssertFalse(second.hasFeedBody(feedID: "fixture", format: .singbox))
        for format in SubscriptionFormat.allCases {
            let body = Data(format.rawValue.utf8)
            try first.saveFeedBody(body, feedID: "fixture", format: format)
            XCTAssertEqual(try second.loadFeedBody(feedID: "fixture", format: format), body)
            XCTAssertTrue(second.hasFeedBody(feedID: "fixture", format: format))
        }
        XCTAssertThrowsError(try first.saveFeedBody(Data(), feedID: "../escape", format: .singbox))
        try second.removeFeedBody(feedID: "fixture", format: .singbox)
        XCTAssertFalse(first.hasFeedBody(feedID: "fixture", format: .singbox))
        XCTAssertTrue(first.hasFeedBody(feedID: "fixture", format: .clash))
        try second.removeFeedBodies(feedID: "fixture")
        try second.removeFeedBodies(feedID: "fixture")
        XCTAssertNil(try first.loadFeedBody(feedID: "fixture", format: .singbox))

        let snapshot = TunnelSnapshot(state: .running, localProxyPort: 4321)
        try second.saveSnapshot(snapshot)
        XCTAssertEqual(try first.loadSnapshot(), snapshot)
        let request = TunnelIPC.Request(command: .switchNode, nodeID: "fixture")
        XCTAssertEqual(try TunnelIPC.Request.decode(request.encoded()), request)
        XCTAssertThrowsError(try TunnelIPC.Request(command: .setMode).encoded())
        let response = TunnelIPC.Response(id: request.id, snapshot: snapshot)
        XCTAssertEqual(try TunnelIPC.Response.decode(response.encoded()), response)
    }

    func testSavingOtherSettingsPreservesAnExternalModeChange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try SharedStore(directory: directory)
        let external = try SharedStore(directory: directory)

        var appConfig = try app.loadOrCreateConfig()
        XCTAssertEqual(appConfig.mode, .rule)
        try external.saveConfig(AppConfig(mode: .direct))
        appConfig.theme = .dark
        let saved = try app.saveConfig(appConfig, preservingMode: true)
        XCTAssertEqual(saved.mode, .direct)
        XCTAssertEqual(saved.theme, .dark)
        XCTAssertEqual(try external.loadOrCreateConfig(), saved)
    }

    func testBoundedLogsAndRedaction() {
        let logger = LogStore()
        for i in 0..<501 { logger.log(.debug, "entry-\(i)") }
        logger.log(.warning, "password=fish token=\"fish\" Authorization: Bearer fish 192.168.1.2 [2001:db8::71] https://user:fish@example.org/sub/fish?token=fish")
        let report = logger.diagnosticReport(extra: ["IPv4 203.0.113.44 and IPv6 ::ffff:192.168.0.1"])
        XCTAssertEqual(logger.entries.count, 500)
        XCTAssertEqual(logger.entries.first?.message, "entry-2")
        for secret in ["fish", "192.168.1.2", "203.0.113.44", "2001:db8::71", "192.168.0.1"] { XCTAssertFalse(report.contains(secret), secret) }
        XCTAssertTrue(report.contains("example.org"))
        logger.clear()
        XCTAssertTrue(logger.entries.isEmpty)
    }

    func testUnlinkedRuntimeSurfacesAvailability() async throws {
        #if !canImport(Libbox)
        XCTAssertFalse(LibboxBridge.isLibboxLinked)
        let runtime = LibboxBridge.makeRuntime(directory: URL(fileURLWithPath: "/unused"))
        do {
            try await runtime.start(configuration: Data())
            XCTFail("An unlinked runtime started")
        } catch let error as FlyxMeshError {
            XCTAssertEqual(error, .unavailable("Libbox is unavailable. Link FlyxCore.xcframework or Libbox.xcframework."))
        }
        await runtime.stop()
        #endif
    }
}
