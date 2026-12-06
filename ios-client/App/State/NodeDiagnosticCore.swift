import FlyxMeshKit
import Foundation

/// Tests one outbound at a time without creating a Libbox command server.
struct NodeDiagnosticCore: Sendable {
    let shared: SharedStore?

    private static let queue = DispatchQueue(label: "io.flyxmesh.node-diagnostics", attributes: .concurrent)

    func testDelay(_ profile: ProxyProfile, engine: ProxyEngine, url: URL, timeoutMS: Int) async -> NodeLatencyResult {
        if Self.isDirect(profile) {
            return await DiagnosticsService().testNodeLatency(profile: profile, delayTestURL: url,
                                                               timeout: Double(timeoutMS) / 1000)
        }
        do {
            let delay = try await Self.perform {
                switch engine {
                case .https:
                    throw Self.unsupportedByHTTPS
                case .mihomo:
                    return try MihomoRuntime.testDelay(yaml: mihomoYAML(profile), proxyName: profile.name,
                                                       testURL: url.absoluteString, timeoutMS: timeoutMS)
                case .singbox:
                    return try SingboxDiagnostics.testOutboundDelay(outboundJSON: Self.singboxOutbound(profile),
                                                                     testURL: url.absoluteString, timeoutMS: timeoutMS)
                case .xray:
                    return try XrayRuntime.testDelay(json: XrayConfigCompiler.singleNodeConfig(profile: profile),
                                                     testURL: url.absoluteString, timeoutMS: timeoutMS)
                }
            }
            return NodeLatencyResult(profileID: profile.id, latencyMS: delay)
        } catch {
            return NodeLatencyResult(profileID: profile.id, error: LogStore.redact(error.localizedDescription))
        }
    }

    func run<Result: Sendable>(_ profile: ProxyProfile, engine: ProxyEngine,
                               operation: @Sendable (DiagnosticsService) async throws -> Result) async throws -> Result {
        if Self.isDirect(profile) { return try await operation(DiagnosticsService()) }

        let session = try await Self.perform {
            switch engine {
            case .https:
                throw Self.unsupportedByHTTPS
            case .mihomo:
                return try MihomoRuntime.startEphemeralProxy(yaml: mihomoYAML(profile), proxyName: profile.name)
            case .singbox:
                let outbound = try Self.singboxOutbound(profile)
                let outbounds = try JSONSerialization.data(withJSONObject: [JSONSerialization.jsonObject(with: outbound)])
                return try SingboxDiagnostics.startDiagnosticProxy(outboundsJSON: outbounds)
            case .xray:
                return try XrayRuntime.startDiagnosticProxy(json: XrayConfigCompiler.singleNodeConfig(profile: profile))
            }
        }
        defer { session.close() }
        try Task.checkCancellation()
        guard let rawPort = session.port, let port = UInt16(exactly: rawPort), port > 0 else {
            throw FlyxMeshError.unavailable("内核未返回有效的本地诊断端口。")
        }
        return try await operation(DiagnosticsService(nodeProxy: { _ in port }))
    }

    func matrixRow(_ profile: ProxyProfile, engine: ProxyEngine) async -> NodeMatrixRow {
        do {
            return try await run(profile, engine: engine) { service in
                guard let row = await service.runNodeMatrix(profiles: [profile]).first else { throw CancellationError() }
                return row
            }
        } catch {
            return NodeMatrixRow(profileID: profile.id, nodeName: profile.name, error: LogStore.redact(error.localizedDescription))
        }
    }

    private static func isDirect(_ profile: ProxyProfile) -> Bool {
        ["", "http", "https", "socks", "socks5"].contains(profile.protocolName.lowercased())
    }

    private static let unsupportedByHTTPS = FlyxMeshError.unavailable("此节点需要切换到支持其协议的代理内核。")

    private func mihomoYAML(_ profile: ProxyProfile) throws -> String {
        let clash = profile.feed.isEmpty ? nil : try shared?.loadFeedBody(feedID: profile.feed, format: .clash)
        return try MihomoConfigCompiler.singleProxyYAML(profile: profile, clashYAML: clash)
    }

    private static func singboxOutbound(_ profile: ProxyProfile) throws -> Data {
        if profile.protocolName.lowercased() == "snell" {
            throw FlyxMeshError.unavailable("原生 sing-box 内核不支持 Snell，请切换到 Mihomo 内核")
        }
        return try SingboxConfigCompiler.outboundJSON(for: profile)
    }

    // The mobile core exposes synchronous entry points, including network calls.
    private static func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }
}
