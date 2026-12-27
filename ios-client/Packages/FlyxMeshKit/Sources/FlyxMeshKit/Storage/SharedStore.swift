import Foundation

public struct SharedStore: Sendable {
    public static let appGroup = "group.io.flyxmesh.ios"
    public let directory: URL

    public init(directory: URL? = nil, appGroup: String? = nil) throws {
        let files = FileManager.default
        if let directory {
            self.directory = directory
        } else if let group = files.containerURL(forSecurityApplicationGroupIdentifier:
            appGroup ?? Self.resolvedAppGroup() ?? Self.appGroup) {
            self.directory = group.appendingPathComponent("FlyxMesh", isDirectory: true)
        } else {
            self.directory = try files.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("FlyxMesh", isDirectory: true)
        }
        try files.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
    }

    public static func parseProvisioningAppGroups(from data: Data) -> [String] {
        guard let start = data.range(of: Data("<plist".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.upperBound..<data.endIndex),
              let profile = (try? PropertyListSerialization.propertyList(
                from: data.subdata(in: start.lowerBound..<end.upperBound), options: [], format: nil
              )) as? [String: Any],
              let entitlements = profile["Entitlements"] as? [String: Any] else { return [] }
        return entitlements["com.apple.security.application-groups"] as? [String] ?? []
    }

    public static func candidateAppGroups(bundle: Bundle = .main) -> [String] {
        let bundleURL = bundle.bundleURL
        let isExtension = bundleURL.pathExtension == "appex"
        let hostURL = bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let host = isExtension && hostURL.pathExtension == "app" ? Bundle(url: hostURL) : nil
        let hostID = host?.bundleIdentifier

        var candidates = ([bundle] + [host].compactMap { $0 }).flatMap { source -> [String] in
            guard let url = source.url(forResource: "embedded", withExtension: "mobileprovision"),
                  let profile = try? Data(contentsOf: url) else { return [] }
            return parseProvisioningAppGroups(from: profile)
        }
        if let identifier = hostID ?? bundle.bundleIdentifier {
            let base = isExtension && hostID == nil && identifier.hasSuffix(".tunnel")
                ? String(identifier.dropLast(".tunnel".count)) : identifier
            candidates.append("group.\(base)")
        }
        candidates.append(appGroup)

        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    public static func resolvedAppGroup(bundle: Bundle = .main) -> String? {
        candidateAppGroups(bundle: bundle).first {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
    }

    @discardableResult
    public func saveConfig(_ config: AppConfig, preservingMode: Bool = false) throws -> AppConfig {
        try SharedStateLock.withLock(in: directory) {
            var next = config
            if preservingMode, let current = try load(AppConfig.self, from: "config.json") {
                next.mode = current.mode
            }
            try save(next, as: "config.json")
            return next
        }
    }

    public func loadOrCreateConfig() throws -> AppConfig {
        try SharedStateLock.withLock(in: directory) {
            if let current = try load(AppConfig.self, from: "config.json") {
                var migrated = current
                migrated.migrateActiveSource()
                if migrated != current { try save(migrated, as: "config.json") }
                return migrated
            }
            let initial = AppConfig()
            try save(initial, as: "config.json")
            return initial
        }
    }
    public func loadConfig() throws -> AppConfig {
        var config = try load(AppConfig.self, from: "config.json") ?? AppConfig()
        config.migrateActiveSource()
        return config
    }

    public func saveSnapshot(_ snapshot: TunnelSnapshot) throws {
        try SharedStateLock.withLock(in: directory) { try save(snapshot, as: "tunnel.json") }
    }
    public func loadSnapshot() throws -> TunnelSnapshot? { try load(TunnelSnapshot.self, from: "tunnel.json") }

    // ConfigUpdates serializes writes. Keep one atomic receipt across processes so a
    // missing NetworkExtension reply never requires guessing from the active node.
    public func saveConfigReceipt(_ response: TunnelIPC.Response) throws {
        try save(response, as: "config-receipt.json")
    }

    public func configReceipt(for id: UUID) throws -> TunnelIPC.Response? {
        let response = try load(TunnelIPC.Response.self, from: "config-receipt.json")
        return response?.id == id ? response : nil
    }

    private struct PendingUpdate: Codable {
        let request: TunnelIPC.Request
        let expires: Date
    }

    public func takePendingUpdate() throws -> TunnelIPC.Request? {
        try SharedStateLock.withLock(in: directory) {
            guard let item = try load(PendingUpdate.self, from: "pending-update.json") else { return nil }
            try remove(directory.appendingPathComponent("pending-update.json"))
            guard item.expires > Date() else { return nil }
            try item.request.validate()
            return item.request
        }
    }

    public func requestSharedConfigUpdate(_ request: TunnelIPC.Request,
                                          timeout: Duration = .seconds(12),
                                          notify: @Sendable () throws -> Void = { TunnelIPC.notifyConfigChanged() }) async throws -> TunnelIPC.Response {
        guard [.switchNode, .reloadConfig, .setMode].contains(request.command) else {
            throw FlyxMeshError.invalid("仅支持传递配置更新请求。")
        }
        try request.validate()
        if let receipt = try configReceipt(for: request.id) { return receipt }
        let deadline = ContinuousClock.now + timeout
        try SharedStateLock.withLock(in: directory) {
            let duration = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            let item = PendingUpdate(request: request, expires: Date().addingTimeInterval(duration))
            try save(item, as: "pending-update.json")
        }
        defer {
            try? SharedStateLock.withLock(in: directory) {
                if try load(PendingUpdate.self, from: "pending-update.json")?.request.id == request.id {
                    try remove(directory.appendingPathComponent("pending-update.json"))
                }
            }
        }
        try notify()
        var retryAt = ContinuousClock.now + .seconds(1)
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            if let receipt = try configReceipt(for: request.id) { return receipt }
            // Darwin notifications can coalesce. Only wake the provider again
            // while it has not yet taken this request, never during a core restart.
            if ContinuousClock.now >= retryAt,
               try load(PendingUpdate.self, from: "pending-update.json")?.request.id == request.id {
                try notify()
                retryAt = ContinuousClock.now + .seconds(2)
            }
        } while ContinuousClock.now < deadline
        throw FlyxMeshError.unavailable("未收到本次配置的确认，请检查 VPN 是否仍在运行，并确认主应用与隧道扩展使用同一 App Group。")
    }

    public func saveFeedBody(_ data: Data, feedID: String, format: SubscriptionFormat) throws {
        guard data.count <= format.limit else { throw FlyxMeshError.invalid("Feed body exceeds the size limit") }
        let file = try bodyFile(feedID: feedID, format: format)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try write(data, to: file)
    }

    public func loadFeedBody(feedID: String, format: SubscriptionFormat) throws -> Data? {
        try read(bodyFile(feedID: feedID, format: format))
    }

    public func hasFeedBody(feedID: String, format: SubscriptionFormat) -> Bool {
        guard let file = try? bodyFile(feedID: feedID, format: format),
              let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return false }
        return (values.fileSize ?? 0) > 0
    }

    public func removeFeedBody(feedID: String, format: SubscriptionFormat) throws {
        try remove(bodyFile(feedID: feedID, format: format))
    }

    public func removeFeedBodies(feedID: String) throws {
        try remove(feedDirectory(feedID))
    }

    private func remove(_ path: URL) throws {
        do { try FileManager.default.removeItem(at: path) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private func feedDirectory(_ id: String) throws -> URL {
        guard !id.isEmpty, id.utf8.count <= 128, id.utf8.allSatisfy({
            $0 == 45 || $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }) else {
            throw FlyxMeshError.invalid("Invalid feed storage ID")
        }
        return directory.appendingPathComponent("feeds", isDirectory: true).appendingPathComponent(id, isDirectory: true)
    }

    private func bodyFile(feedID: String, format: SubscriptionFormat) throws -> URL {
        let name: String
        switch format {
        case .pxlocal: name = "pxlocal.json"
        case .singbox: name = "singbox.json"
        case .clash: name = "clash.yaml"
        case .base64: name = "base64.txt"
        }
        return try feedDirectory(feedID).appendingPathComponent(name)
    }

    private func save<T: Encodable>(_ value: T, as name: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try write(encoder.encode(value), to: directory.appendingPathComponent(name))
    }

    private func load<T: Decodable>(_ type: T.Type, from name: String) throws -> T? {
        guard let bytes = try read(directory.appendingPathComponent(name)) else { return nil }
        return try JSONDecoder().decode(type, from: bytes)
    }

    private func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where [.fileReadNoSuchFile, .fileNoSuchFile].contains(error.code) { return nil }
    }

    private func write(_ bytes: Data, to url: URL) throws {
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try bytes.write(to: url, options: [.atomic])
        #endif
    }
}
