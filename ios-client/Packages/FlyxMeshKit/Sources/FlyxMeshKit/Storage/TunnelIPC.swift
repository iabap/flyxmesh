import CoreFoundation
import Foundation

public struct TunnelSnapshot: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case stopped, starting, running, stopping, failed }

    public struct ConnectionStatus: Equatable, Sendable {
        public let state: State
        public let engine: ProxyEngine
        public let mode: RoutingMode
        public let activeNodeID: String?
        public let activeNodeName: String?
        public let activeFeedID: String?
        public let activeFeedSyncedAt: Date?
        public let policyMembers: [String: String]?
        public let localProxyPort: UInt16?
        public let localSOCKSPort: UInt16?
        public let startedAt: Date?
        public let lastError: String?
    }

    public func exitProbePort(requireTunnel: Bool) throws -> UInt16? {
        if state == .stopped && !requireTunnel { return nil }
        guard state == .running, let localProxyPort, localProxyPort > 0 else {
            throw FlyxMeshError.unavailable("当前 VPN 代理端口不可用，请等待隧道连接后重试。")
        }
        return localProxyPort
    }

    public var connectionStatus: ConnectionStatus {
        ConnectionStatus(state: state, engine: engine, mode: mode, activeNodeID: activeNodeID,
                         activeNodeName: activeNodeName, activeFeedID: activeFeedID,
                         activeFeedSyncedAt: activeFeedSyncedAt, policyMembers: policyMembers,
                         localProxyPort: localProxyPort, localSOCKSPort: localSOCKSPort,
                         startedAt: startedAt, lastError: lastError)
    }

    public var state: State
    public var engine: ProxyEngine
    public var mode: RoutingMode
    public var activeNodeID: String?
    public var activeNodeName: String?
    public var activeFeedID: String?
    public var activeFeedSyncedAt: Date?
    public var policyMembers: [String: String]?
    public var localProxyPort: UInt16?
    public var localSOCKSPort: UInt16?
    public var startedAt: Date?
    public var updatedAt: Date
    // Configuration changes also advance updatedAt. Only a successful counter read advances this date.
    public var trafficMeasuredAt: Date?
    public var totals: TrafficMeter.Totals
    public var samples: [TrafficSample]
    public var lastError: String?

    public init(state: State = .stopped, engine: ProxyEngine = .https, mode: RoutingMode = .rule,
                activeNodeID: String? = nil, activeNodeName: String? = nil, activeFeedID: String? = nil, localProxyPort: UInt16? = nil,
                startedAt: Date? = nil, updatedAt: Date = Date(), totals: TrafficMeter.Totals = .init(),
                samples: [TrafficSample] = [], lastError: String? = nil) {
        self.state = state
        self.engine = engine
        self.mode = mode
        self.activeNodeID = activeNodeID
        self.activeNodeName = activeNodeName
        self.activeFeedID = activeFeedID
        self.localProxyPort = localProxyPort
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.totals = totals
        self.samples = samples
        self.lastError = lastError
    }

    public mutating func clearTraffic() {
        trafficMeasuredAt = nil
        totals = .init()
        samples = []
    }
}

public enum TunnelIPC {
    public static let configChangedNotification = "io.flyxmesh.ios.configChanged"

    public static func notifyConfigChanged() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(configChangedNotification as CFString), nil, nil, true)
    }

    public final class ConfigObserver: @unchecked Sendable {
        private let onChange: @Sendable () -> Void

        public init(onChange: @escaping @Sendable () -> Void) {
            self.onChange = onChange
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(), { _, observer, _, _, _ in
                    guard let observer else { return }
                    Unmanaged<ConfigObserver>.fromOpaque(observer).takeUnretainedValue().onChange()
                }, configChangedNotification as CFString, nil, .deliverImmediately)
        }

        deinit {
            CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(configChangedNotification as CFString), nil)
        }
    }

    /// The provider loads the whole saved config on every update. Keep the latest
    /// request while one is in flight, including an explicit node selection after failover.
    @MainActor public final class ConfigUpdates {
        private var worker: Task<Void, Never>?
        private var pending: Request?
        private let apply: @MainActor (Request) async -> Void

        public init(apply: @escaping @MainActor (Request) async -> Void) {
            self.apply = apply
        }

        public var hasPending: Bool { pending != nil }

        public func enqueue(_ request: Request) {
            if request.command != .reloadConfig || pending?.command != .switchNode {
                pending = request
            }
            guard worker == nil else { return }
            worker = Task {
                defer { worker = nil }
                while let request = pending {
                    pending = nil
                    await apply(request)
                }
            }
        }

        public func waitUntilIdle() async {
            while let worker { await worker.value }
        }
    }

    public struct Request: Codable, Equatable, Sendable {
        public enum Command: String, Codable, Sendable {
            case status, reloadConfig, switchNode, setMode, recentConnections, logs, clearLogs, testDelay
        }

        public var id: UUID
        public var command: Command
        public var nodeID: String?
        public var mode: RoutingMode?
        public var limit: Int?
        public var nodeName: String?
        public var testURL: String?
        public var timeoutMS: Int?
        public var probeToken: String?
        public var logCutoff: Date?

        public init(id: UUID = UUID(), command: Command, nodeID: String? = nil, mode: RoutingMode? = nil, limit: Int? = nil,
                    nodeName: String? = nil, testURL: String? = nil, timeoutMS: Int? = nil, logCutoff: Date? = nil) {
            self.id = id
            self.command = command
            self.nodeID = nodeID
            self.mode = mode
            self.limit = limit
            self.nodeName = nodeName
            self.testURL = testURL
            self.timeoutMS = timeoutMS
            self.logCutoff = logCutoff
        }

        public func validate() throws {
            if command == .switchNode, nodeID?.trimmed.isEmpty != false {
                throw FlyxMeshError.invalid("switchNode requires a node ID")
            }
            if command == .setMode, mode == nil { throw FlyxMeshError.invalid("setMode requires a routing mode") }
            if command == .clearLogs, logCutoff == nil { throw FlyxMeshError.invalid("clearLogs requires a cutoff date") }
            if command == .testDelay {
                guard nodeID?.trimmed.isEmpty == false || nodeName?.trimmed.isEmpty == false,
                      let testURL, !testURL.trimmed.isEmpty, (try? DelayTarget(testURL)) != nil,
                      let timeoutMS, (1...60_000).contains(timeoutMS) else {
                    throw FlyxMeshError.invalid("testDelay requires a node, HTTP(S) URL and valid timeout")
                }
            }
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
        public var delayMS: Int?
        public var succeeded: Bool { error == nil }

        public init(id: UUID, snapshot: TunnelSnapshot? = nil, connections: [ConnectionRecord]? = nil,
                    logs: [LogEntry]? = nil, error: String? = nil, delayMS: Int? = nil) {
            self.id = id
            self.snapshot = snapshot
            self.connections = connections
            self.logs = logs
            self.error = error
            self.delayMS = delayMS
        }

        public func encoded() throws -> Data { try JSONEncoder().encode(self) }
        public static func decode(_ data: Data) throws -> Self { try JSONDecoder().decode(Self.self, from: data) }
    }
}
