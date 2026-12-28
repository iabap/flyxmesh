import CryptoKit
import Foundation

public enum FlyxMeshError: LocalizedError, Equatable {
    case invalid(String)
    case unavailable(String)
    case httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case let .invalid(message), let .unavailable(message): return message
        case let .httpStatus(status): return "HTTP \(status)"
        }
    }
}

public enum ProxyEngine: String, Codable, CaseIterable, Sendable {
    case https, mihomo, singbox, xray

    public var shortTitle: String {
        switch self {
        case .https: "HTTPS"
        case .mihomo: "Mihomo"
        case .singbox: "sing-box"
        case .xray: "Xray"
        }
    }
}
public enum RoutingMode: String, Codable, CaseIterable, Sendable { case rule, global, direct }
public enum RuleFallback: String, Codable, CaseIterable, Sendable { case followFeed = "", proxy, direct }
public enum ThemePreference: String, Codable, CaseIterable, Sendable { case system, light, dark }
public enum DelayTestPreset: String, Codable, CaseIterable, Sendable {
    case gstatic, cloudflare, custom
    public var url: URL? {
        switch self {
        case .gstatic: return URL(string: "https://www.gstatic.com/generate_204")
        case .cloudflare: return URL(string: "https://cp.cloudflare.com/generate_204")
        case .custom: return nil
        }
    }
}

public struct ProxyProfile: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var host: String
    public var port: Int
    public var sni: String
    public var username: String
    public var password: String
    public var upstreamIP: String
    public var insecure: Bool
    public var source: String
    public var feed: String
    public var protocolName: String
    public var lineType: String
    public var rawURI: String?
    public var outboundJSON: Data?

    public init(id: String = UUID().uuidString, name: String = "", host: String, port: Int,
                sni: String = "", username: String = "", password: String = "",
                upstreamIP: String = "", insecure: Bool = false, source: String = "manual",
                feed: String = "", protocolName: String = "https", lineType: String = "",
                rawURI: String? = nil, outboundJSON: Data? = nil) {
        self.id = id
        self.name = name.isEmpty ? host : name
        self.host = host
        self.port = port
        self.sni = sni
        self.username = username
        self.password = password
        self.upstreamIP = upstreamIP
        self.insecure = insecure
        self.source = source
        self.feed = feed
        self.protocolName = protocolName
        self.lineType = lineType
        self.rawURI = rawURI
        self.outboundJSON = outboundJSON
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, sni, username, password, insecure, source, feed
        case upstreamIP = "upstream_ip", protocolName = "protocol", lineType = "line_type"
        case rawURI = "raw_uri", outboundJSON = "outbound_json"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.value(.id, ""), name: try c.value(.name, ""), host: try c.decode(String.self, forKey: .host),
                  port: try c.decode(Int.self, forKey: .port), sni: try c.value(.sni, ""),
                  username: try c.value(.username, ""), password: try c.value(.password, ""),
                  upstreamIP: try c.value(.upstreamIP, ""), insecure: try c.value(.insecure, false),
                  source: try c.value(.source, "manual"), feed: try c.value(.feed, ""),
                  protocolName: try c.value(.protocolName, "https"), lineType: try c.value(.lineType, ""),
                  rawURI: try c.decodeIfPresent(String.self, forKey: .rawURI),
                  outboundJSON: try c.decodeIfPresent(Data.self, forKey: .outboundJSON))
    }

    /// A native CONNECT or an isolated Xray outbound cannot reproduce a dialer.
    /// Refuse malformed options too, instead of silently using the bare server.
    public var isStandalone: Bool {
        guard let outboundJSON else { return true }
        guard let options = try? jsonObject(outboundJSON) else { return false }
        return ["detour", "dialer-proxy"].allSatisfy { key in
            guard let value = options[key] else { return true }
            return (value as? String)?.trimmed.isEmpty == true
        }
    }

    public func isCompatible(with engine: ProxyEngine) -> Bool {
        let kind = protocolName.lowercased()
        switch engine {
        case .https:
            return (kind == "https" || kind.isEmpty) && isStandalone
        case .mihomo:
            if source == "clash" || ["", "http", "https", "socks", "socks5"].contains(kind) { return true }
            guard ["vless", "vmess", "trojan", "ss", "shadowsocks", "hysteria2", "anytls", "snell", "tuic"].contains(kind) else {
                return false
            }
            return outboundJSON != nil || rawURI.flatMap { try? ShareURIParser.parse($0) } != nil
        case .singbox:
            return kind != "snell" && (outboundJSON != nil || ["", "http", "https", "socks", "socks5"].contains(kind))
        case .xray:
            return ["", "http", "https", "socks", "socks5", "vless", "vmess", "trojan", "ss", "shadowsocks"].contains(kind)
                && (try? XrayConfigCompiler.outbound(for: self)) != nil
        }
    }

    public func normalized() throws -> Self {
        var value = self
        value.host = canonicalHost(host.trimmed)
        value.sni = canonicalHost(sni.trimmed)
        value.upstreamIP = upstreamIP.trimmed
        value.name = name.trimmed.isEmpty ? value.host : name.trimmed
        value.protocolName = protocolName.isEmpty ? "https" : protocolName.lowercased()
        guard validHost(value.host), validPort(port), value.sni.isEmpty || validHost(value.sni),
              value.upstreamIP.isEmpty || IPAddress(value.upstreamIP) != nil else {
            throw FlyxMeshError.invalid("Invalid proxy host, port, SNI, or upstream IP")
        }
        if ["https", "http", "socks5", "socks"].contains(value.protocolName),
           username.contains(":") || username.isEmpty != password.isEmpty {
            throw FlyxMeshError.invalid("Invalid proxy credentials")
        }
        return value
    }
}

public struct SubscriptionMeta: Codable, Equatable, Sendable {
    public var uploadBytes: Int64?
    public var downloadBytes: Int64?
    public var totalBytes: Int64?
    public var expireTime: Int64?
    public var updateIntervalHours: Double?
    public var notices: [String]?

    // Missing counters are distinct from a reported zero. Never add untrusted
    // 64-bit counters without checking overflow.
    public var usedBytes: Int64? {
        guard uploadBytes != nil || downloadBytes != nil else { return nil }
        let (used, overflow) = max(0, uploadBytes ?? 0).addingReportingOverflow(max(0, downloadBytes ?? 0))
        return overflow ? .max : used
    }

    public var remainingBytes: Int64? {
        guard let totalBytes, totalBytes > 0, let usedBytes else { return nil }
        return max(0, totalBytes - usedBytes)
    }

    public var expiryDate: Date? {
        guard let expireTime, (1..<253_402_300_800).contains(expireTime) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(expireTime))
    }

    public init(uploadBytes: Int64? = nil, downloadBytes: Int64? = nil, totalBytes: Int64? = nil,
                expireTime: Int64? = nil, updateIntervalHours: Double? = nil, notices: [String]? = nil) {
        self.uploadBytes = uploadBytes
        self.downloadBytes = downloadBytes
        self.totalBytes = totalBytes
        self.expireTime = expireTime
        self.updateIntervalHours = updateIntervalHours
        self.notices = notices
    }

    enum CodingKeys: String, CodingKey {
        case notices
        case uploadBytes = "upload_bytes", downloadBytes = "download_bytes", totalBytes = "total_bytes"
        case expireTime = "expire_time", updateIntervalHours = "update_interval_hours"
    }
}

public struct SubscriptionNodeChanges: Codable, Equatable, Sendable {
    public let added: [String]
    public let removed: [String]

    public init(added: [String] = [], removed: [String] = []) {
        self.added = added
        self.removed = removed
    }

    // Desktop records omit the empty side of a one-sided change.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        added = try values.decodeIfPresent([String].self, forKey: .added) ?? []
        removed = try values.decodeIfPresent([String].self, forKey: .removed) ?? []
    }
}

public struct NodeExclusionMatcher {
    public static let preset = ["流量", "到期", "官网", "重置"]
    static let builtins: Set<String> = ["DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS", "PASS-RULE"]

    private let keywords: [String]
    private let regexes: [NSRegularExpression]

    public static func validate(_ inputs: [String]) throws -> [String] {
        var seen = Set<String>()
        let keywords = inputs.map(\.trimmed).filter { !$0.isEmpty && seen.insert($0).inserted }
        for keyword in keywords where isRegex(keyword) {
            guard (try? regex(keyword)) != nil else {
                throw FlyxMeshError.invalid("无效的正则表达式：\(keyword)")
            }
        }
        return keywords
    }

    init(_ inputs: [String]) {
        let inputs = inputs.map(\.trimmed).filter { !$0.isEmpty }
        keywords = inputs.filter { !Self.isRegex($0) }
        regexes = inputs.filter(Self.isRegex).compactMap { try? Self.regex($0) }
    }

    func excludes(_ name: String, protecting groupNames: Set<String>) -> Bool {
        guard !Self.builtins.contains(name.uppercased()), !groupNames.contains(name) else { return false }
        if keywords.contains(where: { name.range(of: $0, options: .caseInsensitive) != nil }) { return true }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        return regexes.contains { $0.firstMatch(in: name, range: range) != nil }
    }

    private static func isRegex(_ input: String) -> Bool {
        input.count > 2 && input.first == "/" && input.last == "/"
    }

    private static func regex(_ input: String) throws -> NSRegularExpression {
        try NSRegularExpression(pattern: String(input.dropFirst().dropLast()), options: .caseInsensitive)
    }
}

public struct SubscriptionFeed: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var url: String?
    public var kind: String
    public var meta: SubscriptionMeta?
    public var autoSync: Bool
    public var syncedAt: Date?
    public var attemptedAt: Date?
    public var syncError: String?
    public var partialSync: Bool {
        guard syncError != nil, let attemptedAt, let syncedAt else { return false }
        return attemptedAt <= syncedAt
    }

    /// Notices are presentation state. A failed download must not reset
    /// diagnostics or interrupt work based on the last valid configuration.
    public var ignoringSyncNotice: Self {
        var feed = self
        feed.syncError = nil
        feed.attemptedAt = nil
        return feed
    }
    public var syncSummary: String?
    public var syncNodeChanges: SubscriptionNodeChanges?
    // A nil revision reads the pre-versioning cache and local offline imports.
    public internal(set) var bodyRevision: UUID?
    public var groups: [PolicyGroup]
    public var clashGroups: [PolicyGroup]?
    public var rules: [FeedRule]
    public var defaultAction: RuleAction?
    public var defaultTarget: String?
    public var excludeKeywords: [String] = []
    public var disabledFeedRules: [String] = []

    public init(id: String = UUID().uuidString, name: String, url: String? = nil, kind: String = "",
                meta: SubscriptionMeta? = nil, autoSync: Bool = false, syncedAt: Date? = nil,
                attemptedAt: Date? = nil, syncError: String? = nil, groups: [PolicyGroup] = [],
                rules: [FeedRule] = [], defaultAction: RuleAction? = nil, defaultTarget: String? = nil,
                clashGroups: [PolicyGroup]? = nil, excludeKeywords: [String] = [], disabledFeedRules: [String] = []) {
        self.id = id
        self.name = name
        self.url = url
        self.kind = kind
        self.meta = meta
        self.autoSync = autoSync
        self.syncedAt = syncedAt
        self.attemptedAt = attemptedAt
        self.syncError = syncError
        self.groups = groups
        self.clashGroups = clashGroups
        self.rules = rules
        self.defaultAction = defaultAction
        self.defaultTarget = defaultTarget
        self.excludeKeywords = excludeKeywords
        self.disabledFeedRules = disabledFeedRules
    }

    enum CodingKeys: String, CodingKey {
        case id, name, url, kind, groups, rules
        case clashGroups = "clash_groups"
        case meta = "subscription", autoSync = "auto_sync", syncedAt = "synced_at"
        case attemptedAt = "attempted_at", syncError = "sync_error", syncSummary = "sync_summary"
        case syncNodeChanges = "sync_node_changes"
        case bodyRevision = "body_revision"
        case defaultAction = "default_action", defaultTarget = "default_target"
        case excludeKeywords = "exclude_keywords"
        case disabledFeedRules = "disabled_feed_rules"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                  url: try c.decodeIfPresent(String.self, forKey: .url), kind: try c.value(.kind, ""),
                  meta: try c.decodeIfPresent(SubscriptionMeta.self, forKey: .meta), autoSync: try c.value(.autoSync, false),
                  syncedAt: try c.decodeIfPresent(Date.self, forKey: .syncedAt),
                  attemptedAt: try c.decodeIfPresent(Date.self, forKey: .attemptedAt),
                  syncError: try c.decodeIfPresent(String.self, forKey: .syncError), groups: try c.value(.groups, []),
                  rules: try c.value(.rules, []), defaultAction: try c.decodeIfPresent(RuleAction.self, forKey: .defaultAction),
                  defaultTarget: try c.decodeIfPresent(String.self, forKey: .defaultTarget),
                  clashGroups: try c.decodeIfPresent([PolicyGroup].self, forKey: .clashGroups),
                  excludeKeywords: try c.value(.excludeKeywords, []),
                  disabledFeedRules: try c.value(.disabledFeedRules, []))
        syncSummary = try c.decodeIfPresent(String.self, forKey: .syncSummary)
        syncNodeChanges = try c.decodeIfPresent(SubscriptionNodeChanges.self, forKey: .syncNodeChanges)
        bodyRevision = try c.decodeIfPresent(UUID.self, forKey: .bodyRevision)
    }

    var groupNames: Set<String> { Set(groups.map(\.name) + (clashGroups ?? []).map(\.name)) }
}

public struct ProxySettings: Codable, Equatable, Sendable {
    public var httpPort: Int
    public var socksPort: Int
    public var allowLAN: Bool
    public var proxyBypass: String
    public var hotkeys: [String: String]

    public init(httpPort: Int = 7890, socksPort: Int = 7891, allowLAN: Bool = false,
                proxyBypass: String = "", hotkeys: [String: String] = [:]) {
        self.httpPort = httpPort
        self.socksPort = socksPort
        self.allowLAN = allowLAN
        self.proxyBypass = proxyBypass
        self.hotkeys = hotkeys
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    private struct SourceSelection: Codable, Equatable, Sendable {
        var nodeID: String
        var groupMembers: [String: String]
    }

    public static let currentVersion = 2
    public var version: Int
    public var engine: ProxyEngine
    public var mode: RoutingMode
    public var theme: ThemePreference
    public var settings: ProxySettings
    public var delayTestURL: String
    public var autoFailover: Bool
    public var interruptOnSwitch: Bool = false
    public var active: String
    public var activeFeedID: String?
    public var selectedGroup: String?
    public var groupSelections: [String: String]
    public var profiles: [ProxyProfile]
    public var feeds: [SubscriptionFeed]
    public var customRules: [CustomRule]
    public var disabledFeedRules: [String] = []
    public var ruleFallback: RuleFallback
    public var desktopEngine: String?
    public var xrayGroups: [String: String]
    private var sourceSelections: [String: SourceSelection]?

    public init(version: Int = Self.currentVersion, engine: ProxyEngine = .https, mode: RoutingMode = .rule,
                theme: ThemePreference = .system, settings: ProxySettings = .init(), delayTestURL: String = "",
                autoFailover: Bool = false, active: String = "", activeFeedID: String? = nil,
                selectedGroup: String? = nil, groupSelections: [String: String] = [:],
                profiles: [ProxyProfile] = [], feeds: [SubscriptionFeed] = [], customRules: [CustomRule] = [],
                ruleFallback: RuleFallback = .followFeed, desktopEngine: String? = nil,
                xrayGroups: [String: String] = [:], interruptOnSwitch: Bool = false, disabledFeedRules: [String] = []) {
        self.version = version
        self.engine = engine
        self.mode = mode
        self.theme = theme
        self.settings = settings
        self.delayTestURL = delayTestURL
        self.autoFailover = autoFailover
        self.interruptOnSwitch = interruptOnSwitch
        self.active = active
        self.activeFeedID = activeFeedID
        self.selectedGroup = selectedGroup
        self.groupSelections = groupSelections
        self.profiles = profiles
        self.feeds = feeds
        self.customRules = customRules
        self.disabledFeedRules = disabledFeedRules
        self.ruleFallback = ruleFallback
        self.desktopEngine = desktopEngine
        self.xrayGroups = xrayGroups
    }

    private enum CodingKeys: String, CodingKey {
        case version, engine, mode, theme, settings, delayTestURL, autoFailover, active, activeFeedID
        case selectedGroup, groupSelections, profiles, feeds, customRules, ruleFallback, desktopEngine, xrayGroups, sourceSelections
        case interruptOnSwitch = "interrupt_on_switch", disabledFeedRules = "disabled_feed_rules"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(version: try c.value(.version, 1), engine: try c.value(.engine, .https),
                  mode: try c.value(.mode, .rule), theme: try c.value(.theme, .system),
                  settings: try c.value(.settings, .init()), delayTestURL: try c.value(.delayTestURL, ""),
                  autoFailover: try c.value(.autoFailover, false), active: try c.value(.active, ""),
                  activeFeedID: try c.decodeIfPresent(String.self, forKey: .activeFeedID),
                  selectedGroup: try c.decodeIfPresent(String.self, forKey: .selectedGroup),
                  groupSelections: try c.value(.groupSelections, [:]), profiles: try c.value(.profiles, []),
                  feeds: try c.value(.feeds, []), customRules: try c.value(.customRules, []),
                  ruleFallback: try c.value(.ruleFallback, .followFeed),
                  desktopEngine: try c.decodeIfPresent(String.self, forKey: .desktopEngine),
                  xrayGroups: try c.value(.xrayGroups, [:]), interruptOnSwitch: try c.value(.interruptOnSwitch, false),
                  disabledFeedRules: try c.value(.disabledFeedRules, []))
        sourceSelections = try c.decodeIfPresent([String: SourceSelection].self, forKey: .sourceSelections)
    }

    public var activeProfile: ProxyProfile? {
        activeProfile(for: engine)
    }

    public func activeProfile(for engine: ProxyEngine) -> ProxyProfile? {
        activeProfile(for: engine, feed: nil, sourceID: activeFeedID ?? "")
    }

    func activeProfile(for engine: ProxyEngine, feed: SubscriptionFeed?, sourceID: String) -> ProxyProfile? {
        let candidates = profiles(for: engine, overriding: feed, sourceID: sourceID)
        return selectedProfile(in: candidates, sourceID: sourceID)
    }

    public func selectedProfile(in candidates: [ProxyProfile], sourceID: String) -> ProxyProfile? {
        if let selected = profiles.first(where: { $0.id == active && $0.feed == sourceID }) {
            if candidates.contains(where: { $0.id == selected.id }) { return selected }
            if let match = candidates.first(where: { $0.feed == selected.feed && $0.name == selected.name }) {
                return match
            }
        }
        return candidates.first
    }

    public var activeProfiles: [ProxyProfile] { activeProfiles(for: engine) }

    // The snapshots own both arrays for the duration of the comparison.
    // A write to either array detaches its buffer, even for a credential edit
    // whose UTF-8 bytes differ but whose Swift Strings compare equal.
    func sharesProfileStorage(with other: AppConfig) -> Bool {
        guard profiles.count == other.profiles.count else { return false }
        return profiles.withUnsafeBufferPointer { lhs in
            other.profiles.withUnsafeBufferPointer { rhs in lhs.baseAddress == rhs.baseAddress }
        }
    }

    public func activeProfiles(for engine: ProxyEngine) -> [ProxyProfile] {
        profiles(for: engine, overriding: nil, sourceID: activeFeedID ?? "")
    }

    mutating func replaceSavedNode(_ old: String, with node: ProxyProfile, in feedID: String) {
        guard old != node.id else { return }
        if activeFeedID == feedID {
            if active == old, node.isCompatible(with: engine) { active = node.id }
        } else if sourceSelections?[feedID]?.nodeID == old {
            sourceSelections?[feedID]?.nodeID = node.id
        }
    }

    public mutating func activateFeed(_ id: String?) {
        guard id == nil || feeds.contains(where: { $0.id == id }) else { return }
        if id != activeFeedID {
            var saved = sourceSelections ?? [:]
            saved[activeFeedID ?? ""] = SourceSelection(nodeID: active, groupMembers: groupSelections)
            let selection = saved[id ?? ""]
            sourceSelections = saved
            activeFeedID = id
            active = selection?.nodeID ?? ""
            groupSelections = selection?.groupMembers ?? [:]
        }
        selectedGroup = nil
        if let profile = activeProfile { active = profile.id }
        else if let selected = profiles.first(where: { $0.id == active && $0.feed == (id ?? "") }) {
            if let feed = activeFeed, excludedNodeNames(in: feed).contains(selected.name) { active = "" }
        } else {
            active = ""
        }
    }

    public mutating func setExcludeKeywords(_ inputs: [String], forFeedID id: String) throws {
        guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
        var feed = feeds[index]
        feed.excludeKeywords = try NodeExclusionMatcher.validate(inputs)
        try validateRelayFilters(in: feed)
        feeds[index] = feed
        if activeFeedID == id { activateFeed(id) }
    }

    public var hasNoSources: Bool {
        activeFeedID == nil && profiles.isEmpty && feeds.isEmpty
    }

    public func canSync(_ feed: SubscriptionFeed) -> Bool {
        !feed.id.isEmpty && feed.url?.isEmpty == false && feeds.contains {
            $0.id == feed.id && $0.url == feed.url && $0.kind == feed.kind &&
                $0.syncedAt == feed.syncedAt && $0.bodyRevision == feed.bodyRevision
        }
    }

    public mutating func removeFeed(_ feed: SubscriptionFeed) throws {
        guard !feed.id.isEmpty, let index = feeds.firstIndex(of: feed) else {
            throw FlyxMeshError.invalid("订阅已变化，请核对后再删除。")
        }
        feeds.remove(at: index)
        profiles.removeAll { $0.feed == feed.id }
        removeFeedSelection(feed.id)
    }

    public mutating func removeFeedSelection(_ id: String) {
        if activeFeedID == id { activateFeed(nil) }
        sourceSelections?.removeValue(forKey: id)
    }

    mutating func migrateActiveSource() {
        if version < Self.currentVersion {
            if activeFeedID == nil, let node = profiles.first(where: { $0.id == active }), !node.feed.isEmpty {
                activeFeedID = node.feed
            }
            version = Self.currentVersion
        }
        selectedGroup = nil
        if let activeFeedID, activeFeed == nil { removeFeedSelection(activeFeedID) }
        activateFeed(activeFeedID)
    }

    public var activePolicyGroups: [PolicyGroup] {
        guard let feed = activeFeed else { return [] }
        return routingGroups(for: engine, feed: feed)
    }

    public func routingGroups(for engine: ProxyEngine, feed: SubscriptionFeed) -> [PolicyGroup] {
        if engine == .mihomo || engine == .singbox { return groups(for: engine, feed: feed) }
        // Xray compiles the chosen member into the routing table. Expose the
        // selector when it determines the default exit, not in global mode.
        guard engine == .xray, mode == .rule, ruleFallback == .followFeed,
              feed.defaultAction == .proxy, let target = feed.defaultTarget else { return [] }
        let groups = groups(for: .xray, feed: feed)
        return groups.contains(where: { $0.name == target }) ? groups : []
    }

    public func primaryPolicyGroup(in groups: [PolicyGroup], feed: SubscriptionFeed?) -> PolicyGroup? {
        if engine == .xray, let target = feed?.defaultTarget,
           let group = groups.first(where: { $0.name == target }) { return group }
        let selectors = groups.filter { $0.type == .selector }
        for name in ["代理", "节点选择", "PROXY"] {
            if let group = selectors.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return group }
        }
        if let target = feed?.defaultTarget, let group = selectors.first(where: { $0.name == target }) { return group }
        return selectors.first ?? groups.first(where: { $0.type != .direct })
    }

    public var primaryPolicyGroup: PolicyGroup? {
        primaryPolicyGroup(in: activePolicyGroups, feed: activeFeed)
    }

    public func selectedMember(in group: PolicyGroup, liveMembers: [String: String] = [:]) -> String? {
        if group.type == .direct { return "DIRECT" }
        if let member = groupSelections[group.name], group.members.contains(member) { return member }
        if engine == .xray {
            if let pinned = xrayGroups[group.name], group.members.contains(pinned) { return pinned }
            if group.name == activeFeed?.defaultTarget, let selected = activeProfile?.name,
               group.members.contains(selected) { return selected }
        }
        if let member = liveMembers[group.name], validLiveMember(member, in: group) { return member }
        if let member = group.current, group.members.contains(member) { return member }
        return group.type == .selector ? group.members.first : nil
    }

    func validLiveMember(_ member: String, in group: PolicyGroup) -> Bool {
        guard !group.members.contains(member), let feed = activeFeed, !feed.excludeKeywords.isEmpty else { return true }
        return !NodeExclusionMatcher(feed.excludeKeywords).excludes(member, protecting: feed.groupNames)
    }

    @discardableResult
    public mutating func selectGroupMember(_ member: String?, in groupName: String) -> Bool {
        guard let group = activePolicyGroups.first(where: { $0.name == groupName }), group.type != .direct,
              member.map(group.members.contains) ?? (group.type != .selector) else { return false }
        groupSelections[groupName] = member
        if engine == .xray { xrayGroups.removeValue(forKey: groupName) }
        return true
    }

    public func groupSelectionChange(from previous: Self) -> (group: String, member: String?)? {
        guard activeFeedID == previous.activeFeedID else { return nil }
        var before = previous
        var after = self
        let source = activeFeedID ?? ""
        before.groupSelections = groupSelections
        before.profiles = before.profiles.filter { $0.feed == source }
        after.profiles = after.profiles.filter { $0.feed == source }
        before.feeds = before.activeFeed.map { [$0] } ?? []
        after.feeds = after.activeFeed.map { [$0] } ?? []
        guard before == after else { return nil }
        let keys = Set(previous.groupSelections.keys).union(groupSelections.keys)
        let changes = keys.filter { previous.groupSelections[$0] != groupSelections[$0] }
        guard changes.count == 1, let group = changes.first else { return nil }
        return (group, groupSelections[group])
    }

    public var displayedNodeName: String? { displayedNodeName(liveMembers: [:]) }

    public func displayedNodeName(liveMembers: [String: String]) -> String? {
        if mode == .direct { return "DIRECT" }
        guard let primary = primaryPolicyGroup else { return activeProfile?.name }
        return resolvedMember(in: primary, liveMembers: liveMembers)
    }

    public func resolvedMember(in group: PolicyGroup, liveMembers: [String: String]) -> String? {
        let groups = Dictionary(activePolicyGroups.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return resolvedMember(in: group, liveMembers: liveMembers, groups: groups)
    }

    public func resolvedMember(in group: PolicyGroup, liveMembers: [String: String], groups: [String: PolicyGroup]) -> String? {
        var visited = Set<String>()
        var name = group.name
        while visited.insert(name).inserted {
            guard let group = groups[name] else { return name }
            guard let member = selectedMember(in: group, liveMembers: liveMembers), !member.isEmpty else { return nil }
            name = member
        }
        return nil
    }

    public func profiles(for engine: ProxyEngine) -> [ProxyProfile] {
        profiles(for: engine, overriding: nil)
    }

    func profiles(for engine: ProxyEngine, overriding feed: SubscriptionFeed?, sourceID: String? = nil) -> [ProxyProfile] {
        let order: [String]
        switch engine {
        case .https: order = ["flyx", "clash", "singbox", "xray", "share"]
        case .mihomo: order = ["clash", "flyx", "xray", "share", "singbox"]
        case .singbox: order = ["singbox", "clash", "xray", "share", "flyx"]
        case .xray: order = ["xray", "share", "singbox", "clash", "flyx"]
        }
        let compatible = profiles.filter { (sourceID == nil || $0.feed == sourceID) && $0.isCompatible(with: engine) }
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        var preferred: [String: Int] = [:]
        for profile in compatible where !profile.feed.isEmpty {
            let priority = rank[profile.source] ?? order.count
            preferred[profile.feed] = min(preferred[profile.feed] ?? priority, priority)
        }
        let feeds = feed.map { override in self.feeds.filter { $0.id != override.id } + [override] } ?? self.feeds
        let excluded = feeds.reduce(into: [String: Set<String>]()) { result, feed in
            if (sourceID == nil || feed.id == sourceID) && !feed.excludeKeywords.isEmpty {
                result[feed.id] = excludedNodeNames(in: feed)
            }
        }
        return compatible.filter { profile in
            profile.feed.isEmpty || ((rank[profile.source] ?? order.count) == preferred[profile.feed]
                && excluded[profile.feed]?.contains(profile.name) != true)
        }
    }

    public func excludedNodeNames(in feed: SubscriptionFeed) -> Set<String> {
        guard !feed.excludeKeywords.isEmpty else { return [] }
        let matcher = NodeExclusionMatcher(feed.excludeKeywords)
        let groupNames = feed.groupNames
        return Set(profiles.lazy.filter { $0.feed == feed.id && matcher.excludes($0.name, protecting: groupNames) }.map(\.name))
    }

    public func groups(for engine: ProxyEngine, feed: SubscriptionFeed) -> [PolicyGroup] {
        let groups: [PolicyGroup]
        switch engine {
        case .https: return []
        case .mihomo:
            groups = feed.clashGroups ?? (feed.kind == "clash" || feed.kind == "singbox" ? feed.groups : [])
        case .singbox:
            if feed.kind == "flyx", !profiles.contains(where: { $0.feed == feed.id && $0.source == "singbox" }) {
                groups = feed.clashGroups ?? feed.groups
            } else {
                groups = feed.groups
            }
        case .xray:
            groups = feed.clashGroups ?? feed.groups
        }
        let excluded = excludedNodeNames(in: feed)
        if engine == .xray {
            let names = Set(profiles(for: .xray, overriding: feed, sourceID: feed.id).map(\.name))
                .union(["DIRECT", "REJECT", "REJECT-DROP", "COMPATIBLE", "PASS"])
            var supported = groups
            while true {
                let available = names.union(supported.map(\.name))
                let next = supported.compactMap { original -> PolicyGroup? in
                    guard original.type != .direct else { return original }
                    var group = original
                    group.members = group.members.filter { available.contains($0) }
                    // Xray supports a fixed choice here, not live URL tests.
                    group.type = .selector
                    return group.members.isEmpty ? nil : group
                }
                if next.count == supported.count { return next }
                supported = next
            }
        }
        guard !excluded.isEmpty else { return groups }
        return groups.map { input in
            var group = input
            group.members.removeAll(where: excluded.contains)
            if group.members.isEmpty, !input.members.isEmpty { group.members = ["DIRECT"] }
            if let current = group.current, excluded.contains(current) { group.current = nil }
            return group
        }
    }

    public var activeFeed: SubscriptionFeed? {
        return feeds.first { $0.id == activeFeedID }
    }

    public var disabledFeedRuleSignatures: Set<String> {
        disabledFeedRuleSignatures(in: activeFeed)
    }

    public func disabledFeedRuleSignatures(in feed: SubscriptionFeed?) -> Set<String> {
        Set((disabledFeedRules + (feed?.disabledFeedRules ?? [])).compactMap(FeedRule.canonicalSignature))
    }

    public mutating func setFeedRuleDisabled(_ disabled: Bool, rule: FeedRule, feedID: String? = nil) {
        guard feedID == nil || feedID == activeFeedID,
              let index = feeds.firstIndex(where: { $0.id == activeFeedID }) else { return }
        let signature = rule.signature
        // Restoring one legacy global exclusion must not restore other sources.
        if disabledFeedRules.contains(where: { FeedRule.canonicalSignature($0) == signature }) {
            disabledFeedRules.removeAll { FeedRule.canonicalSignature($0) == signature }
            for other in feeds.indices where other != index {
                if !feeds[other].disabledFeedRules.contains(where: { FeedRule.canonicalSignature($0) == signature }) {
                    feeds[other].disabledFeedRules.append(signature)
                }
            }
        }
        feeds[index].disabledFeedRules.removeAll { FeedRule.canonicalSignature($0) == signature }
        if disabled { feeds[index].disabledFeedRules.append(signature) }
    }

    func enabledFeedRules(in feed: SubscriptionFeed?) -> [FeedRule] {
        let disabled = disabledFeedRuleSignatures(in: feed)
        return (feed?.rules ?? []).filter { !disabled.contains($0.signature) }
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, _ fallback: T) throws -> T {
        try decodeIfPresent(T.self, forKey: key) ?? fallback
    }
}

func validPort(_ port: Int) -> Bool { (1...65535).contains(port) }

func stableID(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
}

func jsonObject(_ data: Data) throws -> [String: Any] {
    let body = data.starts(with: [0xef, 0xbb, 0xbf]) ? Data(data.dropFirst(3)) : data
    guard let result = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
        throw FlyxMeshError.invalid("Expected a JSON object")
    }
    return result
}

func jsonData(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
}
