@testable import FlyxMeshKit
import Foundation
import XCTest

final class UpdateServiceTests: XCTestCase {
    func testOldManifestFallsBackToNewerStableReleaseOnly() async throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-07-01T12:00:00Z"))
        func manifest(_ timestamp: String) -> Data {
            Data("""
            {"generated_at":"\(timestamp)","ios":{"version":"v1.0.0","build_number":7,"notes":"old",
              "assets":{"full":{"url":"https://github.com/test/old.ipa"}}}}
            """.utf8)
        }
        let old = manifest("2026-06-30T12:00:00Z")
        let releases = Data("""
        [{"tag_name":"ios-v1.0.0"},
         {"tag_name":"ios-v5.0.0","prerelease":true},
         {"tag_name":"ios-v3.0.0-rc.1"},
         {"tag_name":"ios-v1.2.0","assets":[{"name":"FlyxMesh-ios-v1.2.0.ipa",
          "browser_download_url":"https://github.com/test/new.ipa"}]}]
        """.utf8)
        let result = try await UpdateService.resolveUpdate(old, hasCore: true, now: now) { releases }
        let newer = try XCTUnwrap(result)
        XCTAssertEqual(newer.version, "v1.2.0")
        XCTAssertEqual(newer.ipaURL?.absoluteString, "https://github.com/test/new.ipa")
        XCTAssertEqual(newer.notes, "")
        XCTAssertNil(newer.buildNumber)
        let invalidTime = try await UpdateService.resolveUpdate(manifest("unknown"), hasCore: true, now: now) { releases }
        XCTAssertEqual(invalidTime, newer)
        let existing = UpdateService.parseIOSManifest(old, hasCore: true)
        let unavailable = try await UpdateService.resolveUpdate(old, hasCore: true, now: now) {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(unavailable, existing)
        let same = try await UpdateService.resolveUpdate(old, hasCore: true, now: now) {
            Data(#"[{"tag_name":"ios-v1.0.0"}]"#.utf8)
        }
        XCTAssertEqual(same, existing)
        let fresh = try await UpdateService.resolveUpdate(manifest("2026-07-01T11:00:00Z"), hasCore: true, now: now) {
            XCTFail("fresh manifest should not trigger a release lookup")
            return releases
        }
        XCTAssertEqual(fresh, existing)
    }

    func testManifestDecodingAndInstallLinks() throws {
        let json = """
        {
          "schema": 1,
          "ios": {
            "version": "v1.3.3",
            "build_number": 8,
            "release_url": "https://github.com/iabap/flyxmesh/releases/tag/ios-v1.3.3",
            "altstore_source_url": "https://github.com/iabap/flyxmesh/releases/download/updates-manifest/altstore-source.json",
            "notes": "支持应用内更新检查与 AltStore 源",
            "assets": {
              "full": {
                "name": "FlyxMesh-ios-v1.3.3.ipa",
                "url": "https://github.com/iabap/flyxmesh/releases/download/ios-v1.3.3/FlyxMesh-ios-v1.3.3.ipa",
                "size": 77600000
              },
              "https-only": {
                "name": "FlyxMesh-ios-v1.3.3-https-only.ipa",
                "url": "https://github.com/iabap/flyxmesh/releases/download/ios-v1.3.3/FlyxMesh-ios-v1.3.3-https-only.ipa",
                "size": 3300000
              }
            }
          }
        }
        """.data(using: .utf8)!

        let full = try XCTUnwrap(UpdateService.parseIOSManifest(json, hasCore: true))
        XCTAssertEqual(full.version, "v1.3.3")
        XCTAssertEqual(full.buildNumber, 8)
        XCTAssertEqual(full.ipaURL?.lastPathComponent, "FlyxMesh-ios-v1.3.3.ipa")
        XCTAssertTrue(UpdateService.isNewer(currentVersion: "1.3.2", currentBuild: 7, latestVersion: full.version, latestBuild: full.buildNumber))
        XCTAssertFalse(UpdateService.isNewer(currentVersion: "1.3.3", currentBuild: 8, latestVersion: full.version, latestBuild: full.buildNumber))
        XCTAssertTrue(full.trollStoreInstallURL?.absoluteString.hasPrefix("apple-magnifier://install?url=") == true)
        XCTAssertTrue(full.altStoreAddSourceURL?.absoluteString.hasPrefix("altstore://source?url=") == true)
        XCTAssertTrue(full.sideStoreAddSourceURL?.absoluteString.hasPrefix("sidestore://source?url=") == true)

        let lite = try XCTUnwrap(UpdateService.parseIOSManifest(json, hasCore: false))
        XCTAssertEqual(lite.ipaURL?.lastPathComponent, "FlyxMesh-ios-v1.3.3-https-only.ipa")
    }

    func testUntrustedURLRejected() {
        XCTAssertTrue(UpdateService.isTrustedURL(URL(string: "https://github.com/iabap/flyxmesh/releases/download/a/b.ipa")!))
        XCTAssertFalse(UpdateService.isTrustedURL(URL(string: "http://github.com/iabap/flyxmesh/releases/download/a/b.ipa")!))
        XCTAssertFalse(UpdateService.isTrustedURL(URL(string: "https://evil.example.com/b.ipa")!))
    }
}
