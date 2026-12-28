import FlyxMeshKit
import Foundation

actor MihomoProbeCache {
    private var source: (id: UUID, document: MihomoConfigCompiler.DiagnosticSource)?

    func yaml(for profile: ProxyProfile, catalog: ActiveNodeCatalog, shared: SharedStore?) throws -> String {
        try Task.checkCancellation()
        let catalogID = catalog.id
        if let source, source.id == catalogID { return try source.document.yaml(for: profile) }
        let data = try catalog.activeFeed.flatMap { try shared?.loadFeedBody(for: $0, format: .clash) }
        let document = try MihomoConfigCompiler.DiagnosticSource(clashYAML: data)
        source = (catalogID, document)
        return try document.yaml(for: profile)
    }
}

/// Use the selected engine for all measurements, including HTTP and SOCKS
/// profiles with custom transports. Never fall back to the bare exit.
struct NodeDiagnosticCore: Sendable {
    let shared: SharedStore?
    let catalog: ActiveNodeCatalog
    let liveMembers: [String: String]
    let cache: MihomoProbeCache

    private static let queue = DispatchQueue(label: "io.flyxmesh.node-diagnostics", attributes: .concurrent)

    func testDelay(_ profile: ProxyProfile, engine: ProxyEngine, url: URL, timeoutMS: Int) async -> NodeLatencyResult {
        do {
            return try await run(profile, engine: engine) { service in
                await service.testNodeLatency(profile: profile, delayTestURL: url, timeout: Double(timeoutMS) / 1000)
            }
        } catch {
            return NodeLatencyResult(profileID: profile.id, error: LogStore.redact(error.localizedDescription))
        }
    }

    func run<Result: Sendable>(_ profile: ProxyProfile, engine: ProxyEngine,
                               operation: @Sendable (DiagnosticsService) async throws -> Result) async throws -> Result {
        try Task.checkCancellation()
        guard catalog.node(id: profile.id) == profile else { throw FlyxMeshError.invalid("节点已变化，请重新检测。") }
        let session: CoreDiagnosticSession
        switch engine {
        case .https:
            guard profile.isCompatible(with: .https) else {
                throw FlyxMeshError.unavailable("此节点需要切换到支持其协议的代理内核。")
            }
            return try await operation(DiagnosticsService())
        case .mihomo:
            let yaml = try await cache.yaml(for: profile, catalog: catalog, shared: shared)
            session = try await Self.perform { try MihomoRuntime.startEphemeralProxy(yaml: yaml, proxyName: profile.name) }
        case .singbox:
            session = try await Self.perform {
                let data = try SingboxConfigCompiler.diagnosticOutbounds(for: profile, catalog: catalog, liveMembers: liveMembers)
                return try SingboxDiagnostics.startDiagnosticProxy(outboundsJSON: data)
            }
        case .xray:
            session = try await Self.perform {
                try XrayRuntime.startDiagnosticProxy(json: XrayConfigCompiler.singleNodeConfig(profile: profile))
            }
        }
        defer { session.close() }
        try Task.checkCancellation()
        let rawPort = engine == .singbox ? session.port(tag: "proxy") : session.port
        guard let rawPort, let port = UInt16(exactly: rawPort), port > 0 else {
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

    // The mobile core exposes synchronous entry points, including network calls.
    private static func perform<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }
}
