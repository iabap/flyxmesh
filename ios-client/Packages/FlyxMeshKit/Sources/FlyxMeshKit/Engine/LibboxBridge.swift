import Foundation

#if canImport(FlyxCore)
import FlyxCore
#elseif canImport(Libbox)
import Libbox
#endif

/// The packet tunnel owns the platform hooks and the OS tunnel settings.
public protocol TunnelCoreRuntime: Sendable {
    func start(configuration: Data) async throws
    func reload(configuration: Data) async throws
    func stop() async
}

public enum LibboxBridge {
    public static func commandSocketBasePath(directory: URL,
                                             temporaryDirectory: URL = FileManager.default.temporaryDirectory) throws -> String {
        func shortened(_ url: URL) -> String {
            let path = url.path
            return path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        }
        func fits(_ path: String) -> Bool {
            (path as NSString).appendingPathComponent("command.sock").utf8.count < 100
        }
        let preferred = shortened(directory)
        if fits(preferred) { return preferred }
        let temporary = shortened(temporaryDirectory)
        if fits(temporary) { return temporary }

        // App and extension containers have a shorter private root than their tmp subdirectory.
        let home = shortened(URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
        if fits(home) { return home }
        throw FlyxMeshError.unavailable("No writable location fits the Libbox command socket path")
    }

    #if canImport(FlyxCore) || canImport(Libbox)
    public static let isLibboxLinked = true

    /// The extension implements these two gomobile protocols to provide its TUN interface and handle core callbacks.
    public static func makeRuntime(directory: URL, platform: LibboxPlatformInterfaceProtocol,
                                   handler: LibboxCommandServerHandlerProtocol) -> any TunnelCoreRuntime {
        LinkedLibboxRuntime(directory: directory, platform: platform, handler: handler)
    }
    #else
    public static let isLibboxLinked = false

    public static func makeRuntime(directory: URL) -> any TunnelCoreRuntime {
        UnavailableLibboxRuntime()
    }
    #endif
}

#if canImport(FlyxCore) || canImport(Libbox)
private final class LinkedLibboxRuntime: TunnelCoreRuntime, @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.flyxmesh.libbox")
    private let directory: URL
    private let platform: LibboxPlatformInterfaceProtocol
    private let handler: LibboxCommandServerHandlerProtocol
    private var server: LibboxCommandServer?

    init(directory: URL, platform: LibboxPlatformInterfaceProtocol, handler: LibboxCommandServerHandlerProtocol) {
        self.directory = directory
        self.platform = platform
        self.handler = handler
    }

    func start(configuration: Data) async throws {
        try await perform {
            guard self.server == nil else { throw FlyxMeshError.invalid("Libbox is already running") }
            let content = try Self.configString(configuration)
            let options = LibboxSetupOptions()
            let working = self.directory.appendingPathComponent("work", isDirectory: true)
            let temporary = self.directory.appendingPathComponent("tmp", isDirectory: true)
            for path in [working, temporary] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            }
            let basePath = try LibboxBridge.commandSocketBasePath(directory: self.directory)
            try FileManager.default.createDirectory(atPath: basePath, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            options.basePath = basePath
            options.workingPath = working.path
            options.tempPath = temporary.path
            options.logMaxLines = 500
            options.oomKillerEnabled = true
            var error: NSError?
            LibboxSetup(options, &error)
            if let error { throw error }
            guard let server = LibboxNewCommandServer(self.handler, self.platform, &error) else {
                if let error { throw error }
                throw FlyxMeshError.unavailable("Libbox could not create its command server")
            }
            do {
                try server.start()
                try server.startOrReloadService(content, options: LibboxOverrideOptions())
                self.server = server
            } catch {
                try? server.closeService()
                server.close()
                throw error
            }
        }
    }

    func reload(configuration: Data) async throws {
        try await perform {
            guard let server = self.server else { throw FlyxMeshError.unavailable("Libbox is stopped") }
            try server.startOrReloadService(Self.configString(configuration), options: LibboxOverrideOptions())
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                let server = self.server
                self.server = nil
                try? server?.closeService()
                server?.close()
                continuation.resume()
            }
        }
    }

    private func perform(_ body: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private static func configString(_ data: Data) throws -> String {
        try SingboxParser.validate(data)
        try SingboxParser.validateFileReferences(jsonObject(data))
        guard let string = String(data: data, encoding: .utf8) else {
            throw FlyxMeshError.invalid("Invalid UTF-8 sing-box configuration")
        }
        return string
    }
}
#else
private struct UnavailableLibboxRuntime: TunnelCoreRuntime {
    func start(configuration: Data) async throws {
        throw FlyxMeshError.unavailable("Libbox is unavailable. Link FlyxCore.xcframework or Libbox.xcframework.")
    }

    func reload(configuration: Data) async throws { try await start(configuration: configuration) }
    func stop() async {}
}
#endif
