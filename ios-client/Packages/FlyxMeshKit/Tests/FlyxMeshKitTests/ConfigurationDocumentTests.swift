import Foundation
import XCTest
@testable import FlyxMeshKit

final class ConfigurationDocumentTests: XCTestCase {
    private func fixture(count: Int = 520) -> AppConfig {
        let nodes = (0..<count).map { i in
            ProxyProfile(id: "p-\(i)", name: "西安 / \(i)", host: "n-\(i).example",
                         port: 443, username: "test", password: "\u{e9}", outboundJSON: Data("{}".utf8))
        }
        return AppConfig(mode: .global, active: "p-1", groupSelections: ["profiles": "[]", "选择": #""profiles":[]"#],
                         profiles: nodes)
    }

    func testSavedBytesMatchFullEncoderAcrossReusedAndDetachedArrays() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try SharedStore(directory: directory).cachingConfiguration()
        let url = directory.appendingPathComponent("config.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var config = fixture()
        func verify() throws {
            try app.saveConfig(config)
            let bytes = try Data(contentsOf: url)
            XCTAssertEqual(bytes, try encoder.encode(config))
        }
        try verify()
        config.theme = .dark
        config.active = "p-514"
        config.groupSelections["选择"] = "异常字符 / \n💫"
        try verify()
        config.profiles[9].password = "e\u{301}"
        try verify()
        config.mode = .direct
        try verify()
        let external = try SharedStore(directory: directory).loadConfig()
        XCTAssertEqual(Array(external.profiles[9].password.utf8), [0x65, 0xcc, 0x81])
        config.profiles.removeLast(9)
        try verify()
    }

    func testSameLengthExternalChangeStaleGuardAndCorruptFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try SharedStore(directory: directory).cachingConfiguration()
        let widget = try SharedStore(directory: directory)
        let file = directory.appendingPathComponent("config.json")
        let source = fixture()
        try app.saveConfig(source)
        let initial = try app.loadConfig()
        XCTAssertEqual(try app.loadConfig(), initial)
        let size = try Data(contentsOf: file).count
        var external = initial
        external.mode = .direct
        try widget.saveConfig(external)
        XCTAssertEqual(try Data(contentsOf: file).count, size)
        XCTAssertThrowsError(try app.saveConfig(source, ifUnchanged: initial))
        XCTAssertEqual(try app.loadConfig(), external)

        try widget.saveConfig(initial)
        var edited = external
        edited.theme = .dark
        let saved = try app.saveConfig(edited, preservingMode: true)
        XCTAssertEqual(saved.mode, .global)
        XCTAssertEqual(try widget.loadConfig(), saved)
        let damaged = Data(repeating: 0x20, count: try Data(contentsOf: file).count)
        try damaged.write(to: file, options: .atomic)
        XCTAssertThrowsError(try app.loadConfig())
        XCTAssertThrowsError(try app.saveConfig(edited, preservingMode: true))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try app.loadConfig(), AppConfig())
    }

    func testCacheHonorsDecoderDefaultsAndMigrationAfterSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try SharedStore(directory: root).cachingConfiguration()
        let external = try SharedStore(directory: root)
        var config = fixture(count: 2)
        config.active = "gone"
        config.profiles[0].name = ""
        config.selectedGroup = "legacy"
        try app.saveConfig(config)
        let resolved = try app.loadConfig()
        XCTAssertEqual(resolved.profiles.first?.name, config.profiles[0].host)
        XCTAssertEqual(resolved.active, "p-0")
        XCTAssertEqual(try app.loadOrCreateConfig(), resolved)
        XCTAssertEqual(try external.loadConfig(), resolved)
        let disk = try Data(contentsOf: root.appendingPathComponent("config.json"))
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: disk), resolved)
    }
}
