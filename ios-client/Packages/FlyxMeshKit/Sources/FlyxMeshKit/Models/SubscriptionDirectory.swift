import Foundation

/// Safe to present while the complete link, including its credentials, stays concealed.
public struct SubscriptionPreview: Equatable, Sendable {
    public let host: String
    public let secure: Bool
    public let existingID: String?

    public init?(_ input: String, format: SubscriptionFormat?, feeds: [SubscriptionFeed]) {
        guard let source = try? subscriptionURL(input), let name = source.host else { return nil }
        let display = name.contains(":") && !name.hasPrefix("[") ? "[\(name)]" : name
        host = display + (source.port.map { ":\($0)" } ?? "")
        secure = source.scheme == "https"
        let canonical = format == .pxlocal || isFLYXURL(source) ? flyxURL(source, format: "pxlocal") : source
        guard let link = canonical.string else { return nil }
        existingID = feeds.first { $0.url == link }?.id
    }
}

/// A read-only view of the sources. Sorting and filtering never change activation or sync order.
public struct SubscriptionDirectory: Sendable {
    public enum Filter: String, CaseIterable, Sendable {
        case all = "全部"
        case attention = "需关注"
        case failed = "同步异常"
        case expiring = "到期提醒"
        case low = "余量不足"
        case offline = "离线"
    }

    public enum Order: String, CaseIterable, Sendable {
        case standard = "默认排序"
        case expiry = "到期优先"
        case remaining = "余量最少"
        case recent = "最近更新"
        case name = "名称排序"
    }

    public let feeds: [SubscriptionFeed]
    public let showsManual: Bool
    public let counts: [Filter: Int]

    public init(_ feeds: [SubscriptionFeed], activeID: String?, query: String = "", filter: Filter = .all,
                order: Order = .standard, now: Date = .now) {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        showsManual = filter == .all && words.allSatisfy { "手动节点".contains($0) }
        let deadline = now.addingTimeInterval(7 * 86_400)
        var counts = [Filter: Int]()
        var rows = [SubscriptionFeed]()
        for feed in feeds {
            if !words.isEmpty {
                let host = feed.url.flatMap { URLComponents(string: $0)?.host } ?? ""
                let kind = switch feed.kind {
                case "flyx", "pxlocal": "flyx pxlocal"
                case "clash", "mihomo": "clash mihomo yaml"
                case "singbox": "sing-box singbox json"
                case "base64": "分享链接 base64"
                default: feed.kind
                }
                let searchable = [feed.name, host, kind, feed.url == nil ? "离线" : "在线"]
                    .joined(separator: " ").lowercased()
                guard words.allSatisfy(searchable.contains) else { continue }
            }
            var matches: Set<Filter> = [.all]
            if let error = feed.syncError, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                matches.insert(.failed)
            }
            if let expiry = feed.meta?.expiryDate, expiry <= deadline { matches.insert(.expiring) }
            if let remaining = feed.meta?.remainingBytes, let total = feed.meta?.totalBytes, remaining <= total / 10 {
                matches.insert(.low)
            }
            if matches.count > 1 { matches.insert(.attention) }
            if feed.url == nil { matches.insert(.offline) }
            for key in matches { counts[key, default: 0] += 1 }
            if matches.contains(filter) { rows.append(feed) }
        }
        self.counts = counts
        self.feeds = rows.sorted { a, b in
            switch order {
            case .standard: a.id == activeID && b.id != activeID
            case .expiry: (a.meta?.expiryDate?.timeIntervalSince1970 ?? .infinity) < (b.meta?.expiryDate?.timeIntervalSince1970 ?? .infinity)
            case .remaining: (a.meta?.remainingBytes ?? .max) < (b.meta?.remainingBytes ?? .max)
            case .recent: (a.syncedAt?.timeIntervalSince1970 ?? -.infinity) > (b.syncedAt?.timeIntervalSince1970 ?? -.infinity)
            case .name: a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }
}
