import Foundation

public struct TunnelSnapshot: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case stopped, starting, running, stopping, failed }

    public var state: State
    public var engine: ProxyEngine
    public var mode: RoutingMode
    public var activeNodeID: String?
    public var activeNodeName: String?
    public var localProxyPort: UInt16?
    public var startedAt: Date?
    public var updatedAt: Date
    public var totals: TrafficMeter.Totals
    public var samples: [TrafficSample]
    public var lastError: String?

    public init(state: State = .stopped, engine: ProxyEngine = .https, mode: RoutingMode = .rule,
                activeNodeID: String? = nil, activeNodeName: String? = nil, localProxyPort: UInt16? = nil,
                startedAt: Date? = nil, updatedAt: Date = Date(), totals: TrafficMeter.Totals = .init(),
                samples: [TrafficSample] = [], lastError: String? = nil) {
        self.state = state
        self.engine = engine
        self.mode = mode
        self.activeNodeID = activeNodeID
        self.activeNodeName = activeNodeName
        self.localProxyPort = localProxyPort
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.totals = totals
        self.samples = samples
        self.lastError = lastError
    }
}

public enum TunnelIPC {
    public struct Request: Codable, Equatable, Sendable {
        public enum Command: String, Codable, Sendable {
            case status, reloadConfig, switchNode, setMode, recentConnections, logs
        }

        public var id: UUID
        public var command: Command
        public var nodeID: String?
        public var mode: RoutingMode?
        public var limit: Int?

        public init(id: UUID = UUID(), command: Command, nodeID: String? = nil, mode: RoutingMode? = nil, limit: Int? = nil) {
            self.id = id
            self.command = command
            self.nodeID = nodeID
            self.mode = mode
            self.limit = limit
        }

        public func validate() throws {
            if command == .switchNode, nodeID?.trimmed.isEmpty != false {
                throw FlyxMeshError.invalid("switchNode requires a node ID")
            }
            if command == .setMode, mode == nil { throw FlyxMeshError.invalid("setMode requires a routing mode") }
            if let limit, !(1...500).contains(limit) { throw FlyxMeshError.invalid("Invalid IPC result limit") }
        }

        public func encoded() throws -> Data {
            try validate()
            return try JSONEncoder().encode(self)
        }

        public static func decode(_ data: Data) throws -> Self {
            guard data.count <= 16 * 1024 else { throw FlyxMeshError.invalid("IPC request exceeds 16 KiB") }
            let request = try JSONDecoder().decode(Self.self, from: data)
            try request.validate()
            return request
        }
    }

    public struct Response: Codable, Equatable, Sendable {
        public var id: UUID
        public var snapshot: TunnelSnapshot?
        public var connections: [ConnectionRecord]?
        public var logs: [LogEntry]?
        public var error: String?
        public var succeeded: Bool { error == nil }

        public init(id: UUID, snapshot: TunnelSnapshot? = nil, connections: [ConnectionRecord]? = nil,
                    logs: [LogEntry]? = nil, error: String? = nil) {
            self.id = id
            self.snapshot = snapshot
            self.connections = connections
            self.logs = logs
            self.error = error
        }

        public func encoded() throws -> Data { try JSONEncoder().encode(self) }
        public static func decode(_ data: Data) throws -> Self { try JSONDecoder().decode(Self.self, from: data) }
    }
}
