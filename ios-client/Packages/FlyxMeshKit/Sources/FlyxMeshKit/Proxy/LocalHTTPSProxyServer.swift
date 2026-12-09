import Darwin
import Foundation
import Network
import Security

public final class LocalHTTPSProxyServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.flyxmesh.local-proxy")
    private let resolverQueue = DispatchQueue(label: "io.flyxmesh.local-proxy.dns", attributes: .concurrent)
    private var listener: NWListener?
    private var starting: CheckedContinuation<UInt16, Error>?
    private var listenerStart: ListenerStart?
    private var sessions: [UUID: ProxyConnection] = [:]
    private var ruleEngine: RuleEngine
    private var activeProfile: ProxyProfile?
    private var profilesByName: [String: ProxyProfile] = [:]
    public let trafficMeter: TrafficMeter

    public init(ruleEngine: RuleEngine = .init(), activeProfile: ProxyProfile? = nil,
                trafficMeter: TrafficMeter = .init()) {
        self.ruleEngine = ruleEngine
        self.activeProfile = activeProfile
        self.trafficMeter = trafficMeter
    }

    public convenience init(config: AppConfig) {
        self.init()
        reload(config: config)
    }

    deinit { listener?.cancel() }

    public var boundPort: UInt16? { queue.sync { listener?.port }?.rawValue }

    @discardableResult
    public func start(port: UInt16 = 0) async throws -> UInt16 {
        let attempt = ListenerStart()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !attempt.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard self.listener == nil else {
                        continuation.resume(throwing: FlyxMeshError.invalid("Local proxy is already running"))
                        return
                    }
                    do {
                        let params = NWParameters.tcp
                        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
                        params.allowLocalEndpointReuse = true
                        let listener = try NWListener(using: params)
                        self.listener = listener
                        self.listenerStart = attempt
                        self.starting = continuation
                        listener.stateUpdateHandler = { [weak self, weak listener] state in
                            guard let self, let listener, self.listener === listener else { return }
                            switch state {
                            case .ready:
                                if let bound = listener.port {
                                    self.starting?.resume(returning: bound.rawValue)
                                    self.starting = nil
                                } else {
                                    self.stopOnQueue(FlyxMeshError.unavailable("Listener did not bind a port"))
                                }
                            case let .failed(error), let .waiting(error):
                                self.stopOnQueue(error)
                            case .cancelled:
                                self.stopOnQueue(CancellationError())
                            default: break
                            }
                        }
                        listener.newConnectionHandler = { [weak self, weak listener] connection in
                            guard let self, let listener, self.listener === listener, self.sessions.count < 256 else {
                                connection.cancel()
                                return
                            }
                            let id = UUID()
                            let session = ProxyConnection(client: connection, queue: self.queue, resolverQueue: self.resolverQueue,
                                                          meter: self.trafficMeter, snapshot: { [weak self] in
                                                (self?.ruleEngine ?? RuleEngine(mode: .direct), self?.activeProfile,
                                                 self?.profilesByName ?? [:])
                            }, onClose: { [weak self] in self?.sessions.removeValue(forKey: id) })
                            self.sessions[id] = session
                            session.start()
                        }
                        listener.start(queue: self.queue)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            attempt.cancel()
            self.queue.async {
                if self.listenerStart === attempt { self.stopOnQueue(CancellationError()) }
            }
        }
    }

    public func reload(ruleEngine: RuleEngine, activeProfile: ProxyProfile?, closeConnections: Bool = false) {
        reload(ruleEngine: ruleEngine, activeProfile: activeProfile, profilesByName: [:], closeConnections: closeConnections)
    }

    public func reload(config: AppConfig, closeConnections: Bool = false) {
        var profilesByName: [String: ProxyProfile] = [:]
        for profile in config.activeProfiles where profilesByName[profile.name] == nil {
            profilesByName[profile.name] = profile
        }
        if let active = config.activeProfile { profilesByName[active.name] = active }
        reload(ruleEngine: RuleEngine(config: config), activeProfile: config.activeProfile,
               profilesByName: profilesByName, closeConnections: closeConnections)
    }

    private func reload(ruleEngine: RuleEngine, activeProfile: ProxyProfile?, profilesByName: [String: ProxyProfile],
                        closeConnections: Bool) {
        queue.sync {
            self.ruleEngine = ruleEngine
            self.activeProfile = activeProfile
            self.profilesByName = profilesByName
            if closeConnections { closeSessionsOnQueue() }
        }
    }

    public func closeAllConnections() {
        queue.sync { closeSessionsOnQueue() }
    }

    public func stop() {
        queue.sync { stopOnQueue(CancellationError()) }
    }

    private func stopOnQueue(_ error: Error) {
        let current = listener
        listener = nil
        listenerStart = nil
        current?.cancel()
        starting?.resume(throwing: error)
        starting = nil
        closeSessionsOnQueue()
    }

    private func closeSessionsOnQueue() {
        let open = Array(sessions.values)
        sessions.removeAll()
        for session in open { session.finish() }
    }
}

private final class ListenerStart: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

private final class ProxyConnection: @unchecked Sendable {
    private let client: NWConnection
    private var upstream: NWConnection?
    private let queue: DispatchQueue
    private let resolverQueue: DispatchQueue
    private let meter: TrafficMeter
    private let snapshot: () -> (RuleEngine, ProxyProfile?, [String: ProxyProfile])
    private let onClose: () -> Void
    private var timeout: DispatchSourceTimer?
    private var closed = false
    private var relayStarted = false
    private var responding = false
    private var record: ConnectionRecord?
    private var eofCount = 0
    private var body: ProxyRequestBody?

    init(client: NWConnection, queue: DispatchQueue, resolverQueue: DispatchQueue, meter: TrafficMeter,
         snapshot: @escaping () -> (RuleEngine, ProxyProfile?, [String: ProxyProfile]), onClose: @escaping () -> Void) {
        self.client = client
        self.queue = queue
        self.resolverQueue = resolverQueue
        self.meter = meter
        self.snapshot = snapshot
        self.onClose = onClose
    }

    deinit {
        client.cancel()
        upstream?.cancel()
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if !self.relayStarted, !self.responding, self.record != nil {
                self.respond("504 Gateway Timeout", error: "Connection timed out")
            } else {
                self.finish("Connection timed out")
            }
        }
        timer.schedule(deadline: .now() + 20)
        timeout = timer
        timer.resume()
        client.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish("Client connection failed") }
        }
        client.start(queue: queue)
        readHeader(from: client) { [weak self] data, remainder, ended in
            guard let self else { return }
            guard let data, let request = try? ProxyRequest(data) else {
                self.respond("400 Bad Request")
                return
            }
            if IPAddress(request.host) != nil || RuleEngine.isLocal(request.host) {
                self.connect(request, remainder: remainder, clientEnded: ended, addresses: [])
                return
            }
            self.resolverQueue.async { [weak self] in
                let addresses = SystemDNS.addresses(for: request.host)
                self?.queue.async { [weak self] in
                    self?.connect(request, remainder: remainder, clientEnded: ended, addresses: addresses)
                }
            }
        }
    }

    private func connect(_ request: ProxyRequest, remainder: Data, clientEnded: Bool, addresses: [String]) {
        guard !closed else { return }
        let (engine, activeProfile, profilesByName) = snapshot()
        let decision = engine.evaluate(host: request.host, resolvedAddresses: addresses)
        let profile = decision.target.flatMap { profilesByName[$0] } ?? activeProfile
        record = ConnectionRecord(host: request.host, port: Int(request.port), decision: decision,
                                  nodeName: decision.action == .proxy ? profile?.name : nil)
        if decision.action == .reject {
            respond("403 Forbidden")
            return
        }

        let settings: (host: String, port: UInt16, params: NWParameters)
        if decision.action == .proxy {
            guard let profile = profile.flatMap({ try? $0.normalized() }),
                  ["https", "http"].contains(profile.protocolName), let port = UInt16(exactly: profile.port) else {
                respond("502 Bad Gateway", error: "No compatible HTTP or HTTPS upstream")
                return
            }
            settings = (profile.upstreamIP.isEmpty ? profile.host : profile.upstreamIP, port,
                        profile.protocolName == "https" ? NWParameters(tls: proxyTLSOptions(profile)) : .tcp)
        } else {
            let privateAddress = addresses.first { address in IPAddress(address).map(RuleEngine.isPrivate) ?? false }
            settings = (privateAddress ?? request.host, request.port, .tcp)
        }
        guard let port = NWEndpoint.Port(rawValue: settings.port) else {
            respond("502 Bad Gateway", error: "Invalid destination port")
            return
        }
        let remote = NWConnection(host: NWEndpoint.Host(settings.host), port: port, using: settings.params)
        upstream = remote
        remote.stateUpdateHandler = { [weak self, weak remote] state in
            guard let self, let remote, !self.closed, !self.responding else { return }
            switch state {
            case .ready:
                if decision.action == .proxy {
                    if request.isConnect {
                        self.openUpstreamTunnel(remote, request: request, profile: profile,
                                                initial: remainder, clientEnded: clientEnded)
                    } else {
                        self.startHTTP(remote, request: request, initial: remainder, clientEnded: clientEnded,
                                       upstreamProfile: profile)
                    }
                } else if request.isConnect {
                    self.startTunnel(remote, initial: remainder, clientEnded: clientEnded, remoteInitial: Data(), remoteEnded: false)
                } else {
                    self.startHTTP(remote, request: request, initial: remainder, clientEnded: clientEnded, upstreamProfile: nil)
                }
            case .failed, .waiting:
                if self.relayStarted { self.finish("Destination connection failed") }
                else { self.respond("502 Bad Gateway", error: "Destination connection failed") }
            default: break
            }
        }
        remote.start(queue: queue)
    }

    private func openUpstreamTunnel(_ remote: NWConnection, request: ProxyRequest, profile: ProxyProfile?,
                                    initial: Data, clientEnded: Bool) {
        let auth = Self.basicAuth(profile).map { "Proxy-Authorization: \($0)\r\n" } ?? ""
        let header = "CONNECT \(request.authority) HTTP/1.1\r\nHost: \(request.authority)\r\n\(auth)\r\n"
        remote.send(content: Data(header.utf8), completion: .contentProcessed { [weak self, weak remote] error in
            guard let self, let remote, !self.closed else { return }
            guard error == nil else {
                self.respond("502 Bad Gateway", error: "Upstream CONNECT failed")
                return
            }
            self.readHeader(from: remote) { [weak self, weak remote] data, remainder, ended in
                guard let self, let remote, !self.closed else { return }
                let status = data.flatMap { String(data: $0, encoding: .isoLatin1) }?
                    .components(separatedBy: "\r\n").first?.split(separator: " ")
                guard let status, status.count >= 2, status[0].hasPrefix("HTTP/"), status[1] == "200" else {
                    self.respond("502 Bad Gateway", error: "Upstream declined CONNECT")
                    return
                }
                self.startTunnel(remote, initial: initial, clientEnded: clientEnded, remoteInitial: remainder, remoteEnded: ended)
            }
        })
    }

    private static func basicAuth(_ profile: ProxyProfile?) -> String? {
        guard let profile, !profile.username.isEmpty else { return nil }
        return "Basic " + Data("\(profile.username):\(profile.password)".utf8).base64EncodedString()
    }

    private func startTunnel(_ remote: NWConnection, initial: Data, clientEnded: Bool, remoteInitial: Data, remoteEnded: Bool) {
        relayStarted = true
        touch()
        client.send(content: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), completion: .contentProcessed { [weak self, weak remote] error in
            guard let self, let remote, !self.closed else { return }
            guard error == nil else {
                self.finish("Client disconnected")
                return
            }
            self.relay(from: self.client, to: remote, uploading: true, initial: initial, ended: clientEnded)
            self.relay(from: remote, to: self.client, uploading: false, initial: remoteInitial, ended: remoteEnded)
        })
    }

    private func startHTTP(_ remote: NWConnection, request: ProxyRequest, initial: Data, clientEnded: Bool,
                           upstreamProfile: ProxyProfile?) {
        relayStarted = true
        body = request.body
        touch()
        let auth = Self.basicAuth(upstreamProfile)
        let header = request.forwardedHeader(absolute: upstreamProfile != nil, authorization: auth)
        remote.send(content: header, completion: .contentProcessed { [weak self, weak remote] error in
            guard let self, let remote, !self.closed else { return }
            guard error == nil else {
                self.finish("Destination write failed")
                return
            }
            self.count(header.count, uploading: true)
            self.relay(from: remote, to: self.client, uploading: false)
            self.relay(from: self.client, to: remote, uploading: true, initial: initial, ended: clientEnded)
        })
    }

    private func relay(from source: NWConnection, to destination: NWConnection, uploading: Bool,
                       initial: Data = Data(), ended: Bool = false) {
        guard !closed else { return }
        if !initial.isEmpty || ended {
            transfer(initial, from: source, to: destination, uploading: uploading, ended: ended)
        } else if uploading, body?.isFinished == true {
            endStream(destination, httpRequest: true)
        } else {
            source.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self, weak source, weak destination] data, _, complete, error in
                guard let self, let source, let destination, !self.closed else { return }
                guard error == nil else {
                    self.finish("Relay read failed")
                    return
                }
                self.transfer(data ?? Data(), from: source, to: destination, uploading: uploading, ended: complete)
            }
        }
    }

    private func transfer(_ data: Data, from source: NWConnection, to destination: NWConnection, uploading: Bool, ended: Bool) {
        let httpRequest = uploading && body != nil
        let bytes: Data
        if httpRequest {
            do { bytes = try body?.consume(data) ?? Data() }
            catch {
                finish("Invalid HTTP request body")
                return
            }
        } else {
            bytes = data
        }
        let finished = ended || httpRequest && body?.isFinished == true
        if ended, httpRequest, body?.isFinished == false {
            finish("Truncated HTTP request")
            return
        }
        if bytes.isEmpty {
            if finished { endStream(destination, httpRequest: httpRequest) }
            else { relay(from: source, to: destination, uploading: uploading) }
            return
        }

        destination.send(content: bytes, completion: .contentProcessed { [weak self, weak source, weak destination] error in
            guard let self, let source, let destination, !self.closed else { return }
            guard error == nil else {
                self.finish("Relay write failed")
                return
            }
            self.count(bytes.count, uploading: uploading)
            if finished { self.endStream(destination, httpRequest: httpRequest) }
            else { self.relay(from: source, to: destination, uploading: uploading) }
        })
    }

    private func endStream(_ destination: NWConnection, httpRequest: Bool) {
        if httpRequest {
            // HTTP framing already marks the end of the request, including on a TLS upstream.
            return
        }
        destination.send(content: nil, contentContext: .finalMessage, isComplete: true,
                         completion: .contentProcessed { [weak self] _ in
            guard let self, !self.closed else { return }
            self.eofCount += 1
            if self.body != nil || self.eofCount == 2 { self.finish() }
        })
    }

    private func readHeader(from connection: NWConnection, buffered: Data = Data(),
                            completion: @escaping (Data?, Data, Bool) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, !self.closed else { return }
            var buffer = buffered
            if let data { buffer.append(data) }
            if let boundary = buffer.range(of: Data([13, 10, 13, 10])), boundary.lowerBound <= 32 * 1024, error == nil {
                completion(Data(buffer[..<boundary.lowerBound]), Data(buffer[boundary.upperBound...]), complete)
            } else if buffer.count > 32 * 1024 || complete || error != nil {
                completion(nil, Data(), true)
            } else {
                self.readHeader(from: connection, buffered: buffer, completion: completion)
            }
        }
    }

    private func respond(_ status: String, error: String? = nil) {
        guard !closed, !responding else { return }
        responding = true
        record?.error = error
        client.send(content: Data("HTTP/1.1 \(status)\r\n\r\n".utf8), contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { [weak self] _ in self?.finish(error) })
    }

    private func count(_ bytes: Int, uploading: Bool) {
        touch()
        if uploading {
            meter.recordBytes(uploaded: bytes)
            record?.uploadedBytes += Int64(bytes)
        } else {
            meter.recordBytes(downloaded: bytes)
            record?.downloadedBytes += Int64(bytes)
        }
    }

    private func touch() { timeout?.schedule(deadline: .now() + 180) }

    func finish(_ error: String? = nil) {
        guard !closed else { return }
        closed = true
        timeout?.cancel()
        timeout = nil
        if let error { record?.error = error }
        if let record { meter.recordConnection(record) }
        client.cancel()
        upstream?.cancel()
        onClose()
    }
}

func proxyTLSOptions(_ profile: ProxyProfile) -> NWProtocolTLS.Options {
    let tls = NWProtocolTLS.Options()
    let serverName = profile.sni.isEmpty ? profile.host : profile.sni
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_tls_server_name(options, serverName)
    sec_protocol_options_add_tls_application_protocol(options, "http/1.1")
    if profile.insecure || !profile.sni.isEmpty || !profile.upstreamIP.isEmpty {
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            if profile.insecure {
                complete(true)
            } else {
                let reference = sec_trust_copy_ref(trust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, serverName as CFString)
                complete(SecTrustSetPolicies(reference, policy) == errSecSuccess && SecTrustEvaluateWithError(reference, nil))
            }
        }, DispatchQueue.global(qos: .utility))
    }
    return tls
}
