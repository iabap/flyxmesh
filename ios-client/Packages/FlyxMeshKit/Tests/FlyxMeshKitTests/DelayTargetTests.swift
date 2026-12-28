import Foundation
import XCTest
@testable import FlyxMeshKit

final class DelayTargetTests: XCTestCase {
    func testOnlyServerIsDisplayed() throws {
        let target = try DelayTarget(" HTTPS://EDGE.example.com:8443/PRIVATE?token=value%2Babc#omit ")
        XCTAssertEqual(target.value, "https://edge.example.com:8443/PRIVATE?token=value%2Babc")
        XCTAssertEqual(target.label, "https://edge.example.com:8443")
        XCTAssertEqual(target.preset, .custom)
        XCTAssertTrue(target.hasQuery)
        XCTAssertFalse(target.insecure)
        XCTAssertTrue(try DelayTarget("http://example.com/204").insecure)
        XCTAssertEqual(try DelayTarget("http://[2606:4700:4700::1111]:8080/ping").server, "http://[2606:4700:4700::1111]:8080")
        XCTAssertEqual(try DelayTarget("").preset, .gstatic)
        XCTAssertEqual(try DelayTarget("https://cp.cloudflare.com/generate_204").preset, .cloudflare)
    }

    func testInvalidProbeTargetsAreRejectedBeforeIPC() throws {
        for host in ["user:password@example.com", "127.0.0.1", "[::ffff:127.0.0.1]", "router.home.arpa",
                     "example.lan", "localhost", "127.1", "[64:ff9b::a00:1]", "[2002:7f00:1::]", "[2001:db8::3]"] {
            let target = "https://\(host)/PRIVATE"
            XCTAssertThrowsError(try DelayTarget(target)) { error in
                XCTAssertFalse(error.localizedDescription.contains("PRIVATE"))
            }
            XCTAssertThrowsError(try TunnelIPC.Request(command: .testDelay, nodeID: "n", testURL: target, timeoutMS: 5_000).encoded())
        }
        XCTAssertThrowsError(try DelayTarget("https://example.com/" + String(repeating: "中", count: 380)))
    }

    func testRedactedExportOmitsQueryButFullBackupPreservesIt() throws {
        let config = AppConfig(delayTestURL: "https://example.org/ping?token=PRIVATE")
        let safe = try ConfigBackup(config: config).encoded()
        XCTAssertFalse(String(decoding: safe, as: UTF8.self).contains("PRIVATE"))
        let full = try ConfigBackup(config: config, includeSecrets: true).encoded()
        XCTAssertEqual(try ConfigBackup.decode(full).data.delayTestURL, config.delayTestURL)
        let address = "https://example.org/ping"
        XCTAssertEqual(ConfigBackup(config: AppConfig(delayTestURL: address)).data.delayTestURL, address)
    }
}
