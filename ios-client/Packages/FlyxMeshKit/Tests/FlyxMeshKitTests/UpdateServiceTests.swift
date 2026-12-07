import FlyxMeshKit
import Foundation
import XCTest

final class UpdateServiceTests: XCTestCase {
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
