import Foundation

public struct BackupFeed: Codable, Equatable, Sendable {
    public var id: String?
    public var name: String
    public var url: String
    public var kind: String
    public var autoSync: Bool
    public var excludeKeywords: [String] = []
    public var disabledFeedRules: [String] = []
    public var useSubscriptionDNS: Bool?

    public init(name: String = "", url: String, kind: String = "", autoSync: Bool = false, excludeKeywords: [String] = [],
                disabledFeedRules: [String] = [], id: String? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.kind = kind
        self.autoSync = autoSync
        self.excludeKeywords = excludeKeywords
        self.disabledFeedRules = disabledFeedRules
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, url, kind, autoSync = "auto_sync", excludeKeywords = "exclude_keywords"
        case disabledFeedRules = "disabled_feed_rules", useSubscriptionDNS = "use_subscription_dns"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(name: try c.decodeIfPresent(String.self, forKey: .name) ?? "",
                  url: try c.decodeIfPresent(String.self, forKey: .url) ?? "",
                  kind: try c.decodeIfPresent(String.self, forKey: .kind) ?? "",
                  autoSync: try c.value(.autoSync, false), excludeKeywords: try c.value(.excludeKeywords, []),
                  disabledFeedRules: try c.value(.disabledFeedRules, []), id: try c.decodeIfPresent(String.self, forKey: .id))
        useSubscriptionDNS = try c.decodeIfPresent(Bool.self, forKey: .useSubscriptionDNS)
    }

    // Desktop backups use the compact form; both mobile apps also store UUIDs with hyphens.
    static func offlineID(_ id: String) -> String? {
        if let uuid = UUID(uuidString: id) {
            return uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        }
        return id.range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) == nil ? nil : id
    }

    public func normalized() throws -> Self {
        if url.isEmpty, let id, let key = Self.offlineID(id),
           !excludeKeywords.isEmpty || !disabledFeedRules.isEmpty || useSubscriptionDNS == true {
            var result = Self(name: name, url: "", kind: kind, excludeKeywords: try NodeExclusionMatcher.validate(excludeKeywords),
                              disabledFeedRules: disabledFeedRules.compactMap(FeedRule.canonicalSignature), id: key)
            result.useSubscriptionDNS = useSubscriptionDNS
            return result
        }
        var url = try subscriptionURL(url)
        let resultKind: String
        switch kind {
        case "", "auto": resultKind = isFLYXURL(url) ? "flyx" : "mihomo"
        case "flyx", "mihomo": resultKind = kind
        default: throw FlyxMeshError.invalid("Invalid desktop subscription kind")
        }
        url.host = url.host?.lowercased()
        if resultKind == "flyx" { url = flyxURL(url, format: "pxlocal") }
        guard let address = url.string, let host = url.host else {
            throw FlyxMeshError.invalid("Invalid subscription URL")
        }
        return Self(name: name.trimmed.isEmpty ? canonicalHost(host) : name.trimmed,
                    url: address, kind: resultKind, autoSync: autoSync, excludeKeywords: try NodeExclusionMatcher.validate(excludeKeywords),
                    disabledFeedRules: disabledFeedRules.compactMap(FeedRule.canonicalSignature))
    }
}

public struct BackupData: Codable, Equatable, Sendable {
    public var engine: String
    public var mode: RoutingMode
    public var delayTestURL: String?
    public var autoFailover: Bool?
    public var interruptOnSwitch: Bool = false
    public var theme: String
    public var httpPort: Int
    public var socksPort: Int
    public var allowLAN: Bool
    public var customRules: [CustomRule]
    public var disabledFeedRules: [String] = []
    public var ruleFallback: String
    public var proxyBypass: String
    public var hotkeys: [String: String]?
    public var xrayGroups: [String: String]?
    public var profiles: [ProxyProfile]?
    public var feeds: [BackupFeed]?
    // Desktop ignores additional keys. Its profile array only supports manual HTTPS nodes.
    public var iosProfiles: [ProxyProfile]?

    private enum CodingKeys: String, CodingKey {
        case engine, mode, theme, profiles, feeds, hotkeys
        case delayTestURL = "delay_test_url", autoFailover = "auto_failover"
        case interruptOnSwitch = "interrupt_on_switch", disabledFeedRules = "disabled_feed_rules"
        case httpPort = "http_port", socksPort = "socks_port", allowLAN = "allow_lan"
        case customRules = "custom_rules", ruleFallback = "rule_fallback", proxyBypass = "proxy_bypass"
        case xrayGroups = "xray_groups", iosProfiles = "ios_profiles"
    }

    public init(config: AppConfig, includeSecrets: Bool) {
        engine = config.engine.rawValue
        mode = config.mode
        let delay = config.delayTestURL
        let safe = !delay.contains("#") && (try? DelayTarget(delay).hasQuery) == false
        delayTestURL = delay.isEmpty || (!includeSecrets && !safe) ? nil : delay
        autoFailover = config.autoFailover ? true : nil
        interruptOnSwitch = config.interruptOnSwitch
        theme = config.theme == .system ? "" : config.theme.rawValue
        httpPort = config.settings.httpPort
        socksPort = config.settings.socksPort
        allowLAN = config.settings.allowLAN
        customRules = config.customRules
        disabledFeedRules = config.disabledFeedRules
        ruleFallback = config.ruleFallback.rawValue
        proxyBypass = config.settings.proxyBypass
        hotkeys = config.settings.hotkeys
        xrayGroups = config.xrayGroups.isEmpty ? nil : config.xrayGroups
        if includeSecrets {
            let manual = config.profiles.filter { $0.feed.isEmpty }
            profiles = manual.filter { ["", "https"].contains($0.protocolName) }
            iosProfiles = manual.filter { !["", "https"].contains($0.protocolName) }
            feeds = config.feeds.compactMap { feed in
                guard let url = feed.url, !url.isEmpty else {
                    guard !feed.excludeKeywords.isEmpty || !feed.disabledFeedRules.isEmpty,
                          let key = BackupFeed.offlineID(feed.id) else { return nil }
                    return BackupFeed(name: feed.name, url: "", kind: feed.kind, excludeKeywords: feed.excludeKeywords,
                                      disabledFeedRules: feed.disabledFeedRules, id: key)
                }
                return BackupFeed(name: feed.name, url: url, kind: feed.kind == "flyx" ? "flyx" : "mihomo",
                                  autoSync: feed.autoSync, excludeKeywords: feed.excludeKeywords,
                                  disabledFeedRules: feed.disabledFeedRules)
            }
            if profiles?.isEmpty == true { profiles = nil }
            if feeds?.isEmpty == true { feeds = nil }
            if iosProfiles?.isEmpty == true { iosProfiles = nil }
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        engine = try c.decode(String.self, forKey: .engine)
        mode = try c.decode(RoutingMode.self, forKey: .mode)
        delayTestURL = try c.decodeIfPresent(String.self, forKey: .delayTestURL)
        autoFailover = try c.decodeIfPresent(Bool.self, forKey: .autoFailover)
        interruptOnSwitch = try c.value(.interruptOnSwitch, false)
        theme = try c.decodeIfPresent(String.self, forKey: .theme) ?? ""
        httpPort = try c.decode(Int.self, forKey: .httpPort)
        socksPort = try c.decode(Int.self, forKey: .socksPort)
        allowLAN = try c.decodeIfPresent(Bool.self, forKey: .allowLAN) ?? false
        customRules = try c.decodeIfPresent([CustomRule].self, forKey: .customRules) ?? []
        disabledFeedRules = try c.value(.disabledFeedRules, [])
        ruleFallback = try c.decodeIfPresent(String.self, forKey: .ruleFallback) ?? ""
        proxyBypass = try c.decodeIfPresent(String.self, forKey: .proxyBypass) ?? ""
        hotkeys = try c.decodeIfPresent([String: String].self, forKey: .hotkeys)
        xrayGroups = try c.decodeIfPresent([String: String].self, forKey: .xrayGroups)
        profiles = try c.decodeIfPresent([ProxyProfile].self, forKey: .profiles)
        feeds = try c.decodeIfPresent([BackupFeed].self, forKey: .feeds)
        iosProfiles = try c.decodeIfPresent([ProxyProfile].self, forKey: .iosProfiles)
    }
}

public struct BackupRestoreSummary: Codable, Equatable, Sendable {
    public var customRules = 0
    public var profiles = 0
    public var feedsAdded = 0
    public var feedsExisting = 0
    public var skippedOfflineFeeds = 0
    public var portsKeptRunning = false

    private enum CodingKeys: String, CodingKey {
        case profiles, customRules = "custom_rules", feedsAdded = "feeds_added"
        case feedsExisting = "feeds_existing", portsKeptRunning = "ports_kept_running"
        case skippedOfflineFeeds = "skipped_offline_feeds"
    }
}

public struct ConfigBackup: Codable, Equatable, Sendable {
    public static let currentFormat = "flyxmesh-backup"
    public static let currentVersion = 1
    public var format: String
    public var version: Int
    public var exportedAt: Date
    public var includesSecrets: Bool
    public var data: BackupData

    public init(config: AppConfig, includeSecrets: Bool = false, exportedAt: Date = Date()) {
        format = Self.currentFormat
        version = Self.currentVersion
        self.exportedAt = exportedAt
        includesSecrets = includeSecrets
        data = BackupData(config: config, includeSecrets: includeSecrets)
    }

    private enum CodingKeys: String, CodingKey {
        case format, version, data, exportedAt = "exported_at", includesSecrets = "includes_secrets"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        version = try c.decode(Int.self, forKey: .version)
        includesSecrets = try c.decodeIfPresent(Bool.self, forKey: .includesSecrets) ?? false
        data = try c.decode(BackupData.self, forKey: .data)
        if let timestamp = try c.decodeIfPresent(String.self, forKey: .exportedAt) {
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let withFraction = parser.date(from: timestamp)
            parser.formatOptions = [.withInternetDateTime]
            guard let date = withFraction ?? parser.date(from: timestamp) else {
                throw FlyxMeshError.invalid("Invalid backup timestamp")
            }
            exportedAt = date
        } else {
            exportedAt = Date(timeIntervalSince1970: -62_135_596_800)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(format, forKey: .format)
        try c.encode(version, forKey: .version)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try c.encode(formatter.string(from: exportedAt), forKey: .exportedAt)
        try c.encode(includesSecrets, forKey: .includesSecrets)
        try c.encode(data, forKey: .data)
    }

    public static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= 2 << 20 else { throw FlyxMeshError.invalid("Backup exceeds 2 MiB") }
        let body = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? Data(bytes.dropFirst(3)) : bytes
        let backup = try JSONDecoder().decode(Self.self, from: body)
        _ = try backup.validated()
        return backup
    }

    public func encoded() throws -> Data {
        _ = try validated()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(self)
        if bytes.count > 2 << 20 {
            // Prefer a compact, restorable file to failing on indentation alone.
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            bytes = try encoder.encode(self)
        }
        guard bytes.count <= 2 << 20 else { throw FlyxMeshError.invalid("Backup exceeds 2 MiB") }
        return bytes
    }

    public func validated() throws -> BackupData {
        guard format == Self.currentFormat, version == Self.currentVersion else {
            throw FlyxMeshError.invalid("Unsupported backup format or version")
        }
        guard ProxyEngine(rawValue: data.engine) != nil, ["", "light", "dark"].contains(data.theme),
              validPort(data.httpPort), validPort(data.socksPort), data.httpPort != data.socksPort,
              data.ruleFallback == "auto" || RuleFallback(rawValue: data.ruleFallback) != nil else {
            throw FlyxMeshError.invalid("Invalid backup engine, theme, ports, or fallback")
        }
        guard includesSecrets || (data.profiles ?? []).isEmpty && (data.feeds ?? []).isEmpty && (data.iosProfiles ?? []).isEmpty else {
            throw FlyxMeshError.invalid("Redacted backup contains nodes or subscriptions")
        }

        var normalized = data
        if normalized.ruleFallback == "auto" { normalized.ruleFallback = "" }
        normalized.customRules = try data.customRules.map { try $0.normalized() }
        normalized.disabledFeedRules = data.disabledFeedRules.compactMap(FeedRule.canonicalSignature)
        normalized.proxyBypass = try LocalProxyDraft.normalizeBypass(data.proxyBypass)
        normalized.delayTestURL = try data.delayTestURL.map(Self.normalizeDelayURL)
        normalized.hotkeys = try data.hotkeys.map(Self.normalizeHotkeys)
        for (group, name) in data.xrayGroups ?? [:] {
            guard [group, name].allSatisfy({ $0 == $0.trimmed && !$0.isEmpty && $0.utf8.count <= 4096 &&
                $0.rangeOfCharacter(from: .controlCharacters) == nil }) else {
                throw FlyxMeshError.invalid("Invalid Xray policy group or member")
            }
        }

        var ids = Set<String>()
        func normalizeProfile(_ input: ProxyProfile, desktop: Bool) throws -> ProxyProfile {
            guard !input.id.isEmpty, ids.insert(input.id).inserted, input.feed.isEmpty,
                  !desktop || ["", "https"].contains(input.protocolName) else {
                throw FlyxMeshError.invalid("Invalid or duplicate manual proxy profile")
            }
            var profile = try input.normalized()
            profile.source = "manual"
            if let raw = profile.outboundJSON { try SingboxParser.validateFileReferences(jsonObject(raw)) }
            return profile
        }
        normalized.profiles = try data.profiles?.map { try normalizeProfile($0, desktop: true) }
        normalized.iosProfiles = try data.iosProfiles?.map { try normalizeProfile($0, desktop: false) }
        normalized.feeds = try data.feeds?.map { try $0.normalized() }
        return normalized
    }

    @discardableResult
    public func restore(into config: inout AppConfig, isRunning: Bool = false) throws -> BackupRestoreSummary {
        let data = try validated()
        var next = config
        var summary = BackupRestoreSummary()
        next.engine = ProxyEngine(rawValue: data.engine) ?? .https
        next.desktopEngine = nil
        next.mode = data.mode
        next.theme = ThemePreference(rawValue: data.theme) ?? .system
        next.delayTestURL = data.delayTestURL ?? ""
        next.autoFailover = data.autoFailover ?? false
        next.interruptOnSwitch = data.interruptOnSwitch
        next.settings.proxyBypass = data.proxyBypass
        next.settings.hotkeys = data.hotkeys ?? [:]
        next.settings.allowLAN = data.allowLAN
        next.xrayGroups = data.xrayGroups ?? [:]
        next.ruleFallback = RuleFallback(rawValue: data.ruleFallback) ?? .followFeed
        next.disabledFeedRules = data.disabledFeedRules
        if isRunning {
            summary.portsKeptRunning = next.settings.httpPort != data.httpPort || next.settings.socksPort != data.socksPort
        } else {
            next.settings.httpPort = data.httpPort
            next.settings.socksPort = data.socksPort
        }

        var ruleIDs = Set<String>()
        next.customRules = data.customRules.map { input in
            var rule = input
            if rule.id.isEmpty || ruleIDs.contains(rule.id) { rule.id = UUID().uuidString }
            ruleIDs.insert(rule.id)
            return rule
        }
        summary.customRules = next.customRules.count

        var profileIndices: [String: Int] = [:]
        for (index, profile) in next.profiles.enumerated() { profileIndices[profile.id] = index }
        for profile in (data.profiles ?? []) + (data.iosProfiles ?? []) {
            if let index = profileIndices[profile.id] {
                guard next.profiles[index].feed.isEmpty else {
                    throw FlyxMeshError.invalid("Manual node ID conflicts with an existing subscription node")
                }
                next.profiles[index] = profile
            } else {
                next.profiles.append(profile)
            }
            summary.profiles += 1
        }

        var indices: [String: Int] = [:]
        var offline: [String: Int] = [:]
        for (index, feed) in next.feeds.enumerated() {
            if feed.url == nil, let key = BackupFeed.offlineID(feed.id) { offline[key] = index }
            if let url = feed.url,
               let normalized = try? BackupFeed(url: url, kind: feed.kind == "flyx" ? "flyx" : "mihomo").normalized(),
               indices[normalized.url] == nil {
                indices[normalized.url] = index
            }
        }
        var seen = Set<String>()
        for feed in data.feeds ?? [] {
            if let id = feed.id, feed.url.isEmpty {
                let firstImport = seen.insert(id).inserted
                guard let index = offline[id] else {
                    if firstImport { summary.skippedOfflineFeeds += 1 }
                    continue
                }
                if feed.useSubscriptionDNS == true && feed.excludeKeywords.isEmpty && feed.disabledFeedRules.isEmpty { continue }
                next.feeds[index].excludeKeywords = feed.excludeKeywords
                next.feeds[index].disabledFeedRules = feed.disabledFeedRules
                if firstImport { summary.feedsExisting += 1 }
                continue
            }
            let firstImport = seen.insert(feed.url).inserted
            if let index = indices[feed.url] {
                next.feeds[index].name = feed.name
                next.feeds[index].kind = feed.kind
                next.feeds[index].autoSync = feed.autoSync
                next.feeds[index].excludeKeywords = feed.excludeKeywords
                next.feeds[index].disabledFeedRules = feed.disabledFeedRules
                if firstImport { summary.feedsExisting += 1 }
            } else {
                indices[feed.url] = next.feeds.count
                next.feeds.append(SubscriptionFeed(name: feed.name, url: feed.url, kind: feed.kind, autoSync: feed.autoSync,
                                                   excludeKeywords: feed.excludeKeywords, disabledFeedRules: feed.disabledFeedRules))
                summary.feedsAdded += 1
            }
        }
        for feed in next.feeds { try next.validateRelayFilters(in: feed) }
        next.active = next.activeProfile?.id ?? ""
        config = next
        return summary
    }

    public static func normalizeDelayURL(_ raw: String) throws -> String {
        try DelayTarget(raw).value
    }

    private static func normalizeHotkeys(_ hotkeys: [String: String]) throws -> [String: String] {
        let supported = ["toggle_system_proxy", "cycle_mode", "toggle_tun", "toggle_window"]
        let modifiers = ["Ctrl", "Alt", "Shift", "Win"]
        var seen = Set<String>()
        var result: [String: String] = [:]
        for name in supported {
            guard let raw = hotkeys[name]?.trimmed, !raw.isEmpty else { continue }
            let parts = raw.components(separatedBy: "+").map(\.trimmed)
            let flags = Set(parts.dropLast().map { $0.lowercased() })
            let ordered = modifiers.filter { flags.contains($0.lowercased()) }
            let key = parts.last?.uppercased() ?? ""
            guard !ordered.isEmpty, ordered.count == parts.count - 1,
                  key.range(of: #"^(?:[A-Z0-9]|F[1-9]|F1[0-2])$"#, options: .regularExpression) != nil else {
                throw FlyxMeshError.invalid("Invalid desktop hotkey")
            }
            let canonical = (ordered + [key]).joined(separator: "+")
            guard seen.insert(canonical).inserted else { throw FlyxMeshError.invalid("Duplicate desktop hotkey") }
            result[name] = canonical
        }
        return result
    }
}
