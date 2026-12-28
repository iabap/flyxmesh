import Foundation

/// One in-memory snapshot of config.json. Only the app opts in. The tunnel and
/// widget keep their existing memory footprint and share the same file format.
struct ConfigurationDocument: Sendable {
    let bytes: Data
    let source: AppConfig
    let migrated: AppConfig?
    private let profileRange: Range<Data.Index>?

    init(decoding bytes: Data) throws {
        let raw = try JSONDecoder().decode(AppConfig.self, from: bytes)
        var current = raw
        current.migrateActiveSource()
        self.bytes = bytes
        source = raw
        migrated = current
        profileRange = nil
    }

    init(saving config: AppConfig, previous: Self?, encoder: JSONEncoder) throws {
        source = config
        // A real read must apply decoder defaults and active source migration.
        migrated = nil
        guard config.profiles.count >= 512 else {
            bytes = try encoder.encode(config)
            profileRange = nil
            return
        }

        // Use only a placeholder generated in this call. Never scan imported
        // JSON for row boundaries. Fall back to normal encoding on ambiguity.
        var header = config
        header.profiles = []
        let envelope = try encoder.encode(header)
        let placeholder = Data(#""profiles":[]"#.utf8)
        guard let slot = envelope.range(of: placeholder),
              slot == envelope.range(of: placeholder, options: .backwards) else {
            bytes = try encoder.encode(config)
            profileRange = nil
            return
        }
        let rows: Data
        if let previous, let range = previous.profileRange,
           config.sharesProfileStorage(with: previous.source) {
            rows = previous.bytes[range]
        } else {
            rows = try encoder.encode(config.profiles)
        }
        let start = slot.upperBound - 2
        var output = Data(capacity: envelope.count - 2 + rows.count)
        output.append(envelope.prefix(start))
        output.append(rows)
        output.append(envelope.suffix(from: slot.upperBound))
        bytes = output
        profileRange = start..<(start + rows.count)
    }
}
