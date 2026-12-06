import Foundation

#if canImport(FlyxCore)
import FlyxCore
#elseif canImport(Libbox)
import Libbox
#endif

public enum FlyxCoreAvailability {
    public static let isSingboxLinked = LibboxBridge.isLibboxLinked

    public static var singboxVersion: String? {
        #if canImport(FlyxCore)
        return FlyxsingboxVersion()
        #elseif canImport(Libbox)
        return LibboxVersion()
        #else
        return nil
        #endif
    }
    #if canImport(FlyxCore)
    public static let isMihomoLinked = true
    public static let isXrayLinked = true
    public static let hasSingboxDiagnostics = true
    #else
    public static let isMihomoLinked = false
    public static let isXrayLinked = false
    public static let hasSingboxDiagnostics = false
    #endif
}

public extension ProxyEngine {
    var isLinked: Bool {
        switch self {
        case .https: true
        case .mihomo: FlyxCoreAvailability.isMihomoLinked
        case .singbox: FlyxCoreAvailability.isSingboxLinked
        case .xray: FlyxCoreAvailability.isXrayLinked
        }
    }

    var coreVersion: String? {
        switch self {
        case .https: nil
        case .mihomo: MihomoRuntime.version
        case .singbox: FlyxCoreAvailability.singboxVersion
        case .xray: XrayRuntime.version
        }
    }
}

/// Owns an isolated loopback proxy. Close the session when measurements finish.
public final class CoreDiagnosticSession: @unchecked Sendable {
    public let ports: [String: Int]
    private let lock = NSLock()
    private var onClose: (() -> Void)?

    fileprivate init(ports: [String: Int], onClose: @escaping () -> Void) {
        self.ports = ports
        self.onClose = onClose
    }

    public func port(tag: String) -> Int? { ports[tag] }
    public var port: Int? { ports.count == 1 ? ports.values.first : nil }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        onClose?()
        onClose = nil
    }

    deinit { close() }
}

public enum MihomoRuntime {
    public static var version: String? {
        #if canImport(FlyxCore)
        return FlyxmihomoVersion()
        #else
        return nil
        #endif
    }

    public static func start(homeDirectory: URL, yaml: String) throws {
        #if canImport(FlyxCore)
        var error: NSError?
        guard FlyxmihomoStart(homeDirectory.path, yaml, &error) else { throw coreError("Mihomo could not start", error) }
        #else
        throw coreUnavailable
        #endif
    }

    public static func reload(yaml: String) throws {
        #if canImport(FlyxCore)
        var error: NSError?
        guard FlyxmihomoReload(yaml, &error) else { throw coreError("Mihomo could not reload", error) }
        #else
        throw coreUnavailable
        #endif
    }

    public static func stop() {
        #if canImport(FlyxCore)
        FlyxmihomoStop()
        #endif
    }

    public static func testDelay(yaml: String, proxyName: String, testURL: String, timeoutMS: Int) throws -> Int {
        #if canImport(FlyxCore)
        var error: NSError?
        var delay = 0
        guard FlyxmihomoTestDelay(yaml, proxyName, testURL, timeoutMS, &delay, &error) else {
            throw coreError("Mihomo delay test failed", error)
        }
        return delay
        #else
        throw coreUnavailable
        #endif
    }

    public static func startEphemeralProxy(yaml: String, proxyName: String) throws -> CoreDiagnosticSession {
        #if canImport(FlyxCore)
        var error: NSError?
        guard let proxy = FlyxmihomoStartEphemeralProxy(yaml, proxyName, &error) else {
            throw coreError("Mihomo diagnostic proxy could not start", error)
        }
        return CoreDiagnosticSession(ports: [proxyName: proxy.port()]) { proxy.close() }
        #else
        throw coreUnavailable
        #endif
    }
}

public enum XrayRuntime {
    public static var version: String? {
        #if canImport(FlyxCore)
        return FlyxxrayVersion()
        #else
        return nil
        #endif
    }

    public static func start(json: Data) throws {
        #if canImport(FlyxCore)
        var error: NSError?
        guard FlyxxrayStart(try utf8(json), &error) else { throw coreError("Xray could not start", error) }
        #else
        throw coreUnavailable
        #endif
    }

    public static func stop() {
        #if canImport(FlyxCore)
        FlyxxrayStop()
        #endif
    }

    public static func readTraffic() -> TrafficMeter.Totals? {
        #if canImport(FlyxCore)
        guard let counters = FlyxxrayReadTraffic() else { return nil }
        return .init(uploadedBytes: counters.uploadedBytes, downloadedBytes: counters.downloadedBytes)
        #else
        return nil
        #endif
    }

    public static func testDelay(json: Data, testURL: String, timeoutMS: Int) throws -> Int {
        #if canImport(FlyxCore)
        var error: NSError?
        var delay = 0
        guard FlyxxrayTestDelay(try utf8(json), testURL, timeoutMS, &delay, &error) else {
            throw coreError("Xray delay test failed", error)
        }
        return delay
        #else
        throw coreUnavailable
        #endif
    }

    public static func startDiagnosticProxy(json: Data) throws -> CoreDiagnosticSession {
        #if canImport(FlyxCore)
        var error: NSError?
        guard let proxy = FlyxxrayStartDiagnosticProxy(try utf8(json), &error) else {
            throw coreError("Xray diagnostic proxy could not start", error)
        }
        return CoreDiagnosticSession(ports: ["proxy": proxy.port()]) { proxy.close() }
        #else
        throw coreUnavailable
        #endif
    }
}

public enum SingboxDiagnostics {
    public static func testOutboundDelay(outboundJSON: Data, testURL: String, timeoutMS: Int) throws -> Int {
        #if canImport(FlyxCore)
        try SingboxParser.validateFileReferences(jsonObject(outboundJSON))
        var error: NSError?
        var delay = 0
        guard FlyxsingboxTestOutboundDelay(try utf8(outboundJSON), testURL, timeoutMS, &delay, &error) else {
            throw coreError("sing-box delay test failed", error)
        }
        return delay
        #else
        throw coreUnavailable
        #endif
    }

    public static func startDiagnosticProxy(outboundsJSON: Data) throws -> CoreDiagnosticSession {
        #if canImport(FlyxCore)
        try SingboxParser.validateFileReferences(JSONSerialization.jsonObject(with: outboundsJSON))
        var error: NSError?
        guard let proxy = FlyxsingboxStartDiagnosticProxy(try utf8(outboundsJSON), &error) else {
            throw coreError("sing-box diagnostic proxy could not start", error)
        }
        do {
            let ports = try JSONDecoder().decode([String: Int].self, from: Data(proxy.portsJSON().utf8))
            return CoreDiagnosticSession(ports: ports) { proxy.close() }
        } catch {
            proxy.close()
            throw error
        }
        #else
        throw coreUnavailable
        #endif
    }
}

#if canImport(FlyxCore)
private func utf8(_ data: Data) throws -> String {
    guard let text = String(data: data, encoding: .utf8) else { throw FlyxMeshError.invalid("Invalid UTF-8 core configuration") }
    return text
}

private func coreError(_ message: String, _ error: NSError?) -> any Error {
    if let error { return error }
    return FlyxMeshError.unavailable(message)
}
#else
private let coreUnavailable = FlyxMeshError.unavailable("Link FlyxCore.xcframework to use this engine or diagnostic.")
#endif
