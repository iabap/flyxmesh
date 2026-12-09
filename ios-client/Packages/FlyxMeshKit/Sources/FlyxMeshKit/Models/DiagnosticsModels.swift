import Foundation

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
}

public struct NodeLatencyResult: Codable, Equatable, Identifiable, Sendable {
    public var id: String { profileID }
    public var profileID: String
    public var latencyMS: Int?
    public var error: String?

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
