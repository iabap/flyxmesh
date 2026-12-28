import Foundation

/// An in-memory preview. Keep credentials and raw documents out of Codable
/// state, error messages, the clipboard preview and UI labels.
public struct LocalImportPlan: Sendable {
    private let source: AppConfig
    private let nodes: [ProxyProfile]
    public let subscription: SubscriptionImport?
    public let format: SubscriptionFormat?
    public let repeated: Int
    public let existing: Int
    public let invalid: Int
    public let subscriptionLinks: Int
    public let compatible: Int
    public let insecure: Int
    public let protocols: String
    public let alreadyImported: Bool
    public let renamed: Bool

    public var count: Int { nodes.count }
    public var canSave: Bool { !alreadyImported && (subscription != nil || !nodes.isEmpty) }
    public var canActivate: Bool { canSave && compatible > 0 && source.activeFeedID != subscription?.feed.id }
    public var activateInitially: Bool { canActivate && source.activeFeedID == nil && source.activeProfiles.isEmpty }
    public var engine: ProxyEngine { source.engine }

    public func isCurrent(in config: AppConfig) -> Bool { config == source }

    public static func shares(_ text: String, source: AppConfig) throws -> Self {
        guard text.utf8.count <= 8 << 20 else { throw FlyxMeshError.invalid("分享内容不能超过 8 MiB。") }
        let known = Set(source.profiles.map(\.id))
        var seen = Set<String>()
        var nodes: [ProxyProfile] = []
        var invalid = 0, repeated = 0, existing = 0, subscriptions = 0
        for line in ShareURIParser.lines(text) {
            try Task.checkCancellation()
            guard line.utf8.count <= 16_384 else { invalid += 1; continue }
            if ShareURIParser.isSubscription(line) {
                subscriptions += 1
                continue
            }
            guard let profile = try? ShareURIParser.parse(line) else { invalid += 1; continue }
            if !seen.insert(profile.id).inserted { repeated += 1 }
            else if known.contains(profile.id) { existing += 1 }
            else { nodes.append(profile) }
        }
        guard !seen.isEmpty || subscriptions > 0 else {
            throw FlyxMeshError.invalid("未识别到节点。请粘贴分享链接或 Base64，每条链接单独一行。")
        }
        return Self(source: source, nodes: nodes, repeated: repeated, existing: existing,
                    invalid: invalid, subscriptionLinks: subscriptions)
    }

    public static func offline(_ text: String, source: AppConfig, format: SubscriptionFormat? = nil, name: String = "",
                               cached: (String, SubscriptionFormat) throws -> Data? = { _, _ in nil }) throws -> Self {
        let body = Data(text.utf8)
        let result: SubscriptionImport
        guard body.count <= 8 << 20 else { throw FlyxMeshError.invalid("订阅内容不能超过 8 MiB。") }
        do { result = try SubscriptionService().importOffline(body, format: format, name: "离线订阅") }
        catch let error as FlyxMeshError where error == ShareURIParser.subscriptionAddress { throw error }
        catch { throw FlyxMeshError.invalid("未识别到完整配置，请核对文件内容和订阅格式。") }
        guard let kind = result.bodies.keys.first, body.count <= kind.limit else {
            throw FlyxMeshError.invalid("文件超过此格式的大小限制。")
        }
        let trimmed = text.trimmed
        var same = false
        var used = Set<String>()
        for feed in source.feeds {
            try Task.checkCancellation()
            used.insert(feed.name.trimmed.lowercased())
            if !same, feed.url?.isEmpty != false, feed.kind == result.feed.kind,
               let previous = try cached(feed.id, kind) {
                same = previous == body || String(data: previous, encoding: .utf8)?.trimmed == trimmed
            }
        }
        var imported = result
        let label = name.trimmed.isEmpty ? result.feed.name.trimmed : name.trimmed
        let sensitive = label.isEmpty || label.count > 80 || label.rangeOfCharacter(from: .controlCharacters) != nil ||
            label.range(of: #"(?i)[?@/\\]|(?:token|password|secret|passwd|sig(?:nature)?|api[-_]?key|access[-_]?key)\s*[:=]|[a-z0-9_-]{32,}"#,
                        options: .regularExpression) != nil
        let base = sensitive ? "离线订阅" : label
        var proposed = base
        var number = 2
        while used.contains(proposed.lowercased()) {
            proposed = "\(base) \(number)"
            number += 1
        }
        imported.feed.name = proposed
        return Self(source: source, nodes: imported.profiles, subscription: imported, format: kind,
                    alreadyImported: same, renamed: proposed != base)
    }

    private init(source: AppConfig, nodes: [ProxyProfile], subscription: SubscriptionImport? = nil,
                 format: SubscriptionFormat? = nil, repeated: Int = 0, existing: Int = 0, invalid: Int = 0,
                 subscriptionLinks: Int = 0, alreadyImported: Bool = false, renamed: Bool = false) {
        self.source = source
        self.nodes = nodes
        self.subscription = subscription
        self.format = format
        self.repeated = repeated
        self.existing = existing
        self.invalid = invalid
        self.subscriptionLinks = subscriptionLinks
        self.alreadyImported = alreadyImported
        self.renamed = renamed
        compatible = nodes.lazy.filter { $0.isCompatible(with: source.engine) }.count
        insecure = nodes.lazy.filter(\.insecure).count
        let known = Set(["http", "https", "socks", "socks5", "vless", "vmess", "ss", "trojan", "tuic",
                         "shadowsocks", "shadowtls", "anytls", "snell", "hysteria", "hysteria2", "wireguard", "ssh"])
        var counts: [String: Int] = [:]
        for node in nodes {
            let type = node.protocolName.lowercased()
            let label = known.contains(type) ? (type == "shadowsocks" ? "SS" : type.uppercased()) : "其他"
            counts[label, default: 0] += 1
        }
        protocols = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { "\($0.key) \($0.value)" }.joined(separator: " · ")
    }

    public func applying(to config: AppConfig, activate: Bool) throws -> AppConfig {
        guard isCurrent(in: config) else { throw FlyxMeshError.invalid("配置已变化，请重新预览。") }
        guard canSave else { throw FlyxMeshError.invalid("没有可新增的内容。") }
        var next = config
        if let subscription {
            guard !next.feeds.contains(where: { $0.id == subscription.feed.id }),
                  subscription.apply(to: &next, activateIfNeeded: false) else {
                throw FlyxMeshError.invalid("订阅已变化，请重新预览。")
            }
        } else {
            next.profiles.append(contentsOf: nodes)
        }
        if canActivate && activate { next.activateFeed(subscription?.feed.id) }
        else if subscription == nil, next.activeFeedID == nil, next.active.isEmpty { next.activateFeed(nil) }
        try subscription?.validateCandidate(next)
        return next
    }
}
