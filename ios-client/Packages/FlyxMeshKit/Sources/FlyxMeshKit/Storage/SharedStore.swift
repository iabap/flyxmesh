import Foundation
import os

public struct SharedStore: Sendable {
    public static let appGroup = "group.io.flyxmesh.ios"
    public let directory: URL
    private var configCache: OSAllocatedUnfairLock<ConfigurationDocument?>?

    /// Opt into retaining a single configuration across reads and writes.
    public func cachingConfiguration() -> Self {
        var copy = self
        copy.configCache = .init(initialState: nil)
        return copy
    }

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
    public func saveConfig(_ config: AppConfig, preservingMode: Bool = false,
                           ifUnchanged expected: AppConfig? = nil,
                           download: SubscriptionImport? = nil) throws -> AppConfig {
        try SharedStateLock.withLock(in: directory) {
            var next = config
            if var expected {
                // A widget or the tunnel may write while the app is reviewing a change.
                expected.migrateActiveSource()
                guard try loadConfig() == expected else {
                    throw FlyxMeshError.invalid("本机配置已变化，请重新核对后再试。")
                }
            } else if preservingMode, let mode = try savedMode() {
                next.mode = mode
            }
            if let download { return try publish(download, in: next) }
            try writeConfiguration(next)
            return next
        }
    }

    /// Merge the notice into the latest app-group snapshot. Widgets and the
    /// tunnel can change the mode or the active node during a network request.
    public func recordSyncFailure(for source: SubscriptionFeed, message: String, now: Date = Date()) throws -> AppConfig? {
        try SharedStateLock.withLock(in: directory) {
            var current = try loadConfig()
            guard current.canSync(source),
                  let index = current.feeds.firstIndex(where: { $0.id == source.id }) else { return nil }
            current.feeds[index].attemptedAt = now
            current.feeds[index].syncError = LogStore.redact(message)
            try writeConfiguration(current)
            return current
        }
    }

    public func loadOrCreateConfig() throws -> AppConfig {
        try SharedStateLock.withLock(in: directory) {
            if let document = try readConfiguration(), let migrated = document.migrated {
                if migrated != document.source { try writeConfiguration(migrated) }
                return migrated
            }
            let initial = AppConfig()
            try writeConfiguration(initial)
            return initial
        }
    }
    public func loadConfig() throws -> AppConfig {
        try readConfiguration()?.migrated ?? AppConfig()
    }

    private var configURL: URL { directory.appendingPathComponent("config.json") }

    // Always read the shared file. Widgets and the provider can replace it
    // with an equally long document before the Darwin notification arrives.
    private func savedMode() throws -> RoutingMode? {
        guard let bytes = try read(configURL) else { return nil }
        if let cached = configCache?.withLock({ $0 }), cached.bytes == bytes { return cached.source.mode }
        return try JSONDecoder().decode(AppConfig.self, from: bytes).mode
    }

    private func readConfiguration() throws -> ConfigurationDocument? {
        guard let bytes = try read(configURL) else {
            configCache?.withLock { $0 = nil }
            return nil
        }
        if let cached = configCache?.withLock({ $0 }), cached.migrated != nil, cached.bytes == bytes {
            return cached
        }
        let document = try ConfigurationDocument(decoding: bytes)
        configCache?.withLock { $0 = document }
        return document
    }

    private func writeConfiguration(_ config: AppConfig) throws {
        guard let configCache else { return try save(config, as: "config.json") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let document = try ConfigurationDocument(saving: config, previous: configCache.withLock { $0 }, encoder: encoder)
        try write(document.bytes, to: configURL)
        configCache.withLock { $0 = document }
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

    // Called under SharedStateLock. A single atomic config write makes all
    // downloaded formats visible together to the app, widgets and tunnel.
    private func publish(_ download: SubscriptionImport, in config: AppConfig) throws -> AppConfig {
        let id = download.feed.id
        guard let index = config.feeds.firstIndex(where: { $0.id == id }),
              config.feeds[index].url == download.feed.url, download.feed.url != nil, !download.bodies.isEmpty else {
            throw FlyxMeshError.invalid("订阅已变化，请重新同步。")
        }
        let revision = UUID()
        let root = try feedDirectory(id)
        let stage = snapshot(in: root, revision: revision)
        let files = FileManager.default
        try files.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var next = config
        next.feeds[index].bodyRevision = revision
        do {
            for (format, bytes) in download.bodies {
                guard bytes.count <= format.limit else { throw FlyxMeshError.invalid("订阅文件过大。") }
                let url = try bodyFile(feedID: id, format: format, revision: revision)
                try write(bytes, to: url)
            }
            try writeConfiguration(next)
        } catch {
            try? remove(stage)
            throw error
        }

        // Clean up pre-versioning documents and abandoned staging directories
        // only after the new revision has been published.
        for format in SubscriptionFormat.allCases { try? removeFeedBody(feedID: id, format: format) }
        for name in (try? files.contentsOfDirectory(atPath: root.path)) ?? [] {
            guard name.hasPrefix("rev-"), let old = UUID(uuidString: String(name.dropFirst(4))), old != revision else { continue }
            try? remove(root.appendingPathComponent(name))
        }
        return next
    }

    public func saveFeedBody(_ data: Data, feedID: String, format: SubscriptionFormat) throws {
        guard data.count <= format.limit else { throw FlyxMeshError.invalid("Feed body exceeds the size limit") }
        let file = try bodyFile(feedID: feedID, format: format)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try write(data, to: file)
    }

    public func loadFeedBody(feedID: String, format: SubscriptionFormat) throws -> Data? {
        let revision = try loadConfig().feeds.first { $0.id == feedID }?.bodyRevision
        return try read(bodyFile(feedID: feedID, format: format, revision: revision))
    }

    public func loadFeedBody(for feed: SubscriptionFeed, format: SubscriptionFormat) throws -> Data? {
        try read(bodyFile(feedID: feed.id, format: format, revision: feed.bodyRevision))
    }

    public func hasFeedBody(feedID: String, format: SubscriptionFormat) -> Bool {
        let revision = try? loadConfig().feeds.first { $0.id == feedID }?.bodyRevision
        return hasFeedBody(feedID: feedID, format: format, revision: revision)
    }

    public func hasFeedBody(for feed: SubscriptionFeed, format: SubscriptionFormat) -> Bool {
        hasFeedBody(feedID: feed.id, format: format, revision: feed.bodyRevision)
    }

    private func hasFeedBody(feedID: String, format: SubscriptionFormat, revision: UUID?) -> Bool {
        guard let file = try? bodyFile(feedID: feedID, format: format, revision: revision),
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

    private func snapshot(in root: URL, revision: UUID) -> URL {
        root.appendingPathComponent("rev-" + revision.uuidString, isDirectory: true)
    }

    private func bodyFile(feedID: String, format: SubscriptionFormat, revision: UUID? = nil) throws -> URL {
        let name: String
        switch format {
        case .pxlocal: name = "pxlocal.json"
        case .singbox: name = "singbox.json"
        case .clash: name = "clash.yaml"
        case .base64: name = "base64.txt"
        }
        let root = try feedDirectory(feedID)
        let folder = revision.map { snapshot(in: root, revision: $0) } ?? root
        return folder.appendingPathComponent(name)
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
