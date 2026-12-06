import FlyxMeshKit
import Foundation

#if canImport(Libbox)
import Darwin
#endif

/// Gives each non-HTTP node an isolated loopback diagnostic route. The app and
/// packet tunnel run in separate processes and use separate core directories.
actor NodeDiagnosticCore {
    private let directory: URL?
    private let logs: LogStore

    #if canImport(Libbox)
    private var inUse = false
    private var waiters: [(UUID, CheckedContinuation<Void, Error>)] = []
    #endif

    init(directory: URL?, logs: LogStore) {
        self.directory = directory
        self.logs = logs
    }

    func run<Result: Sendable>(_ profiles: [ProxyProfile],
                               operation: @Sendable (DiagnosticsService) async throws -> Result) async throws -> Result {
        #if canImport(Libbox)
        let custom = profiles.filter { !["http", "https", "socks", "socks5"].contains($0.protocolName) }
        if !custom.isEmpty, let directory {
            try await claim()
            defer { release() }
            try Task.checkCancellation()
            let setup = try makeConfiguration(custom)
            if setup.ports.isEmpty {
                let service = DiagnosticsService(nodeProxy: { _ in
                    throw FlyxMeshError.unavailable("此节点缺少可独立测试的 sing-box 出站。")
                })
                return try await operation(service)
            }
            let platform = LibboxPlatform(logs: logs)
            let runtime = LibboxBridge.makeRuntime(directory: directory, platform: platform, handler: platform)
            setup.reservations.release()
            try await runtime.start(configuration: setup.configuration)
            do {
                try Task.checkCancellation()
                let ports = setup.ports
                let service = DiagnosticsService(nodeProxy: { profile in
                    guard let port = ports[profile.id] else {
                        throw FlyxMeshError.unavailable("此节点缺少可独立测试的 sing-box 出站。")
                    }
                    return port
                })
                let result = try await operation(service)
                await runtime.stop()
                return result
            } catch {
                await runtime.stop()
                throw error
            }
        }
        #endif
        return try await operation(DiagnosticsService())
    }

    #if canImport(Libbox)
    private func claim() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else if inUse { waiters.append((id, continuation)) }
                else {
                    inUse = true
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.0 == id }) {
            waiters.remove(at: index).1.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if waiters.isEmpty { inUse = false }
        else { waiters.removeFirst().1.resume() }
    }

    private struct Setup {
        let configuration: Data
        let ports: [String: UInt16]
        let reservations: LocalPorts
    }

    private func makeConfiguration(_ profiles: [ProxyProfile]) throws -> Setup {
        var inbounds: [[String: Any]] = []
        var outbounds: [[String: Any]] = [["type": "direct", "tag": "diagnostics-direct"]]
        var rules: [[String: Any]] = []
        var ports: [String: UInt16] = [:]
        let reservations = LocalPorts()
        for (index, profile) in profiles.enumerated() where ports[profile.id] == nil {
            guard let data = try? SingboxConfigCompiler.outboundJSON(for: profile),
                  var outbound = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  outbound["detour"] == nil else { continue }
            let from = "diagnostics-in-\(index)"
            let to = "diagnostics-out-\(index)"
            let port = try reservations.reserve()
            outbound["tag"] = to
            outbounds.append(outbound)
            inbounds.append(["type": "mixed", "tag": from, "listen": "127.0.0.1", "listen_port": port])
            rules.append(["inbound": [from], "action": "route", "outbound": to])
            ports[profile.id] = port
        }
        let dns: [String: Any] = ["servers": [["type": "local", "tag": "diagnostics-dns"]],
                                  "final": "diagnostics-dns"]
        let route: [String: Any] = ["rules": rules, "final": "diagnostics-direct",
                                    "default_domain_resolver": "diagnostics-dns"]
        let configuration = try JSONSerialization.data(withJSONObject: [
            "inbounds": inbounds, "outbounds": outbounds, "route": route,
            "dns": dns, "log": ["level": "warn"],
        ], options: [.sortedKeys])
        return Setup(configuration: configuration, ports: ports, reservations: reservations)
    }
    #endif
}

#if canImport(Libbox)
private final class LocalPorts {
    private var descriptors: [Int32] = []

    deinit { release() }

    func reserve() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        descriptors.append(descriptor)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let port = try withUnsafeMutablePointer(to: &address) { address in
            try address.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                guard bind(descriptor, socketAddress, size) == 0,
                      getsockname(descriptor, socketAddress, &size) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            return UInt16(bigEndian: address.pointee.sin_port)
        }
        return port
    }

    func release() {
        descriptors.forEach { _ = Darwin.close($0) }
        descriptors.removeAll()
    }
}
#endif
