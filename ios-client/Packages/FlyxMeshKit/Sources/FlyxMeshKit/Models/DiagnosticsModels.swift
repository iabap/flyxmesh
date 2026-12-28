import Foundation

/// Safe display and opt-in origin-only action for an in-memory URL draft.
/// The original URL stays with the caller and is never part of this preview.
public struct DiagnosticAddressPreview: Equatable, Sendable {
    public let origin: String?
    public let hasCredentials: Bool
    public var display: String { origin.map { $0 + "/…" } ?? "地址已隐藏" }
    public var hint: String {
        if origin == nil { return "请核对 HTTP(S) 地址" }
        return hasCredentials ? "请移除地址中的登录信息" : "将按完整地址检测"
    }

    public init?(_ input: String) {
        let raw = input.trimmed
        let scheme = raw.lowercased()
        let tail = scheme.hasPrefix("https://") ? String(raw.dropFirst(8)) :
            scheme.hasPrefix("http://") ? String(raw.dropFirst(7)) : raw
        let path = tail.hasSuffix("/") ? String(tail.dropLast()) : tail
        guard path.contains(where: { "/?#@\\".contains($0) }) else { return nil }
        let full = raw.contains("://") ? raw : "https://" + raw
        guard !tail.hasPrefix("/"), !raw.contains("\\"), !raw.contains(where: \.isWhitespace),
              let parts = URLComponents(string: full), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.url?.host,
              validHost(canonicalHost(host)), parts.port.map(validPort) ?? true else {
            origin = nil
            hasCredentials = false
            return
        }
        let name = canonicalHost(host)
        let authority = name.contains(":") ? "[\(name)]" : name
        let port = parts.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" }
        origin = "\(scheme)://\(authority)\(port ?? "")"
        hasCredentials = parts.user != nil || parts.password != nil
    }
}

public struct SiteTarget: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let url: URL

    public init(id: String = "custom", name: String, url: URL) {
        self.id = id
        self.name = name
        self.url = url
    }

    public static let presets = [
        ("google", "Google", "https://www.google.com/generate_204"),
        ("chatgpt", "ChatGPT", "https://chatgpt.com/"),
        ("openai", "OpenAI API", "https://api.openai.com/v1/models"),
        ("gemini", "Gemini", "https://gemini.google.com/app"),
        ("claude", "Claude", "https://claude.ai/login"),
        ("github", "GitHub", "https://github.com/"),
        ("youtube", "YouTube", "https://www.youtube.com/generate_204"),
        ("netflix", "Netflix", "https://www.netflix.com/title/81280792"),
        ("disney", "Disney+", "https://www.disneyplus.com/")
    ].map { Self(id: $0.0, name: $0.1, url: URL(string: $0.2)!) }
}

public enum SiteProbeState: String, Codable, Sendable { case ok, challenge, blocked, timeout, error }

public struct DomainTraceResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case ok, warning, failed, skipped }
    public enum Stage: String, Codable, Sendable { case dns, rule, route, handshake }

    public struct DNS: Codable, Equatable, Sendable {
        public var status: Status = .skipped
        public var addresses: [String] = []
        public var latencyMS: Int?
        public var message: String?
    }

    public struct Rule: Codable, Equatable, Sendable {
        public var status: Status = .skipped
        public var label: String?
        public var layer: RouteDecision.Layer?
        public var action: RuleAction?
        public var target: String?
        public var estimated: Bool = false
    }

    public struct Route: Codable, Equatable, Sendable {
        public var status: Status = .skipped
        public var chain: [String] = []
        public var exitNode: String?
        public var exitProtocol: String?
        public var message: String?
    }

    public struct Handshake: Codable, Equatable, Sendable {
        public var status: Status = .skipped
        public var latencyMS: Int?
        public var httpStatus: Int?
        public var viaLocalProxy: Bool?
        public var message: String?
    }

    public let domain: String
    public let url: URL?
    public let engine: ProxyEngine
    public let mode: RoutingMode
    public var totalMS = 0
    public var ok: Bool { failedStage == nil && handshake.status == .ok }
    public var failedStage: Stage?
    public var dns = DNS()
    public var rule = Rule()
    public var route = Route()
    public var handshake = Handshake()

    // The panel consumes only this allowlist. The trace also holds a URL, DNS answers and policy names.
    public var routingSummary: String? {
        let host = canonicalHost(domain)
        guard let action = rule.action, validHost(host), !host.contains("_") else { return nil }
        let fields: [String: Any] = [
            "type": "flyx-routing-v1", "domain": host, "engine": engine.rawValue,
            "mode": mode.rawValue, "action": action.rawValue, "estimated": rule.estimated
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

public struct SiteProbeResult: Codable, Equatable, Identifiable, Sendable {
    public var id: String { target.id }
    public var target: SiteTarget
    public var state: SiteProbeState
    public var statusCode: Int?
    public var latencyMS: Int
    public var reason: String
    public var checkedAt: Date
    public var route: RouteDecision?
    public var exitNode: String?

    public init(target: SiteTarget, state: SiteProbeState, statusCode: Int? = nil, latencyMS: Int,
                reason: String, checkedAt: Date = Date(), route: RouteDecision? = nil, exitNode: String? = nil) {
        self.target = target
        self.state = state
        self.statusCode = statusCode
        self.latencyMS = latencyMS
        self.reason = reason
        self.checkedAt = checkedAt
        self.route = route
        self.exitNode = exitNode
    }
}

public struct ExitInfo: Codable, Equatable, Sendable {
    public var ip: String
    public var region: String
    public var city: String
    public var isp: String
    public var asn: String
    public var country: String?
    public var countryCode: String?

    public init(ip: String = "", region: String = "", city: String = "", isp: String = "", asn: String = "",
                country: String? = nil, countryCode: String? = nil) {
        self.ip = ip
        self.region = region
        self.city = city
        self.isp = isp
        self.asn = asn
        self.country = country
        self.countryCode = countryCode
    }
}

public struct ConnectionSearch: Sendable {
    private static let appDomains = [
        "淘宝": ["taobao.com", "taobao.net", "taobao.org", "taobaocdn.com", "tbcdn.com", "tbcdn.cn", "tbcache.com", "tb.cn", "taotian.com", "tmall.com", "alicdn.com"],
        "饿了么": ["ele.me", "ele.to", "eleme.cn", "eleme.io", "elemecdn.com", "elemecdn.cn", "elenet.me", "fengniaojipei.net", "doservice.com"]
    ]
    private let terms: [String]
    public var isEmpty: Bool { terms.isEmpty }

    public init(_ query: String) {
        terms = query.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
    }

    public func matches(_ record: ConnectionRecord) -> Bool {
        guard !terms.isEmpty else { return true }
        var fields: [String?] = [record.endpoint, record.destinationIP, record.nodeName, record.network,
                                 record.observedRule, record.error, record.actualAction?.rawValue]
        fields += record.chain ?? []
        // Keep estimates separate from rules confirmed by the current engine.
        if record.inferred != true {
            let decision = record.decision
            fields += [decision.matchedRuleDescription, decision.ruleType?.label, decision.ruleValue, decision.target]
        }
        switch record.actualAction {
        case .proxy: fields.append("走代理")
        case .direct: fields.append("直连")
        case .reject: fields.append("拒绝 拦截")
        case nil: break
        }
        let text = fields.compactMap { $0 }.joined(separator: " ").lowercased()
        return terms.allSatisfy { term in
            guard let domains = Self.appDomains[term] else { return text.contains(term) }
            let host = record.host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return domains.contains { host == $0 || host.hasSuffix("." + $0) }
        }
    }
}

public struct ConnectionRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var date: Date
    public var host: String
    public var port: Int
    public var decision: RouteDecision
    public var nodeName: String?
    public var uploadedBytes: Int64
    public var downloadedBytes: Int64
    public var error: String?
    public var observedRule: String?
    public var inferred: Bool?
    public var chain: [String]?
    public var destinationIP: String?
    public var network: String?
    public var observedAction: RuleAction?
    public var dispatchOnly: Bool?

    // HTTPS uses this very decision to open the connection. Other engines
    // may have richer rules than the local evaluator.
    public var actualAction: RuleAction? {
        observedAction ?? (inferred == true ? nil : decision.action)
    }

    public static func controllerDate(_ start: String) -> Date? {
        // Go's RFC3339Nano timestamps include an offset even for local time.
        let format = Date.ISO8601FormatStyle().year().month().day().time(includingFractionalSeconds: true)
            .timeZone(separator: .colon)
        return (try? Date(start, strategy: format)) ?? (try? Date(start, strategy: .iso8601))
    }

    public var endpoint: String {
        guard port > 0 else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    // Prepare an editable origin only. Never replay a connection's path, query or credentials.
    public var webTraceTarget: String? {
        let address = canonicalHost(host)
        guard (network ?? "tcp").lowercased() == "tcp", validHost(address) else { return nil }
        let authority = address.contains(":") ? "[\(address)]" : address
        switch port {
        case 80: return "http://\(authority)"
        case 443: return "https://\(authority)"
        case 8080: return "http://\(authority):8080"
        case 8443: return "https://\(authority):8443"
        default: return nil
        }
    }

    public func matchesDestination(_ query: String) -> Bool {
        ConnectionSearch(query).matches(self)
    }

    public init(id: UUID = UUID(), date: Date = Date(), host: String, port: Int, decision: RouteDecision,
                nodeName: String? = nil, uploadedBytes: Int64 = 0, downloadedBytes: Int64 = 0, error: String? = nil,
                observedRule: String? = nil, inferred: Bool? = nil, chain: [String]? = nil) {
        self.id = id
        self.date = date
        self.host = host
        self.port = port
        self.decision = decision
        self.nodeName = nodeName
        self.uploadedBytes = uploadedBytes
        self.downloadedBytes = downloadedBytes
        self.error = error
        self.observedRule = observedRule
        self.inferred = inferred
        self.chain = chain
    }
}

public struct TrafficSample: Codable, Equatable, Identifiable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let uploadedBytes: Int64
    public let downloadedBytes: Int64

    public init(date: Date, uploadedBytes: Int64, downloadedBytes: Int64) {
        self.date = date
        self.uploadedBytes = uploadedBytes
        self.downloadedBytes = downloadedBytes
    }

    /// Only draw the latest uninterrupted run. A clock change can also duplicate chart IDs.
    public static func chartWindow(in samples: [TrafficSample]) -> [TrafficSample] {
        guard !samples.isEmpty else { return [] }
        var start = samples.count - 1
        while start > 0 && samples.count - start < 60 {
            let interval = samples[start].date.timeIntervalSince(samples[start - 1].date)
            guard interval > 0, interval <= 5.5 else { break }
            start -= 1
        }
        return Array(samples[start...])
    }
}

public struct NodeLatencyResult: Codable, Equatable, Identifiable, Sendable {
    public var id: String { profileID }
    public var profileID: String
    public var latencyMS: Int?
    public var error: String?

    public var isTimeout: Bool {
        guard let message = error?.lowercased(), !message.hasPrefix("无法设置") else { return false }
        return message.contains("timed out") || message.contains("timeout") || message.contains("time out") ||
            message.contains("deadline exceeded") || message.contains("超时") || message.contains("-1001")
    }

    public init(profileID: String, latencyMS: Int? = nil, error: String? = nil) {
        self.profileID = profileID
        self.latencyMS = latencyMS
        self.error = error
    }
}

public struct BandwidthTestResult: Codable, Equatable, Sendable {
    public var bytes: Int64
    public var seconds: Double
    public var mbps: Double { seconds > 0 ? Double(bytes) * 8 / seconds / 1_000_000 : 0 }

    public init(bytes: Int64, seconds: Double) {
        self.bytes = bytes
        self.seconds = seconds
    }
}

public struct NodeMatrixRow: Codable, Equatable, Identifiable, Sendable {
    public var id: String { profileID }
    public var profileID: String
    public var nodeName: String
    public var exit: ExitInfo?
    public var results: [SiteProbeResult]
    public var error: String?

    public init(profileID: String, nodeName: String, exit: ExitInfo? = nil,
                results: [SiteProbeResult] = [], error: String? = nil) {
        self.profileID = profileID
        self.nodeName = nodeName
        self.exit = exit
        self.results = results
        self.error = error
    }
}

public enum LogLevel: String, Codable, CaseIterable, Sendable { case debug, info, warning, error }

public struct LogEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let level: LogLevel
    public let message: String

    public init(id: UUID = UUID(), date: Date = Date(), level: LogLevel, message: String) {
        self.id = id
        self.date = date
        self.level = level
        self.message = message
    }
}
