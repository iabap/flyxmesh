import Darwin
import Foundation
import Network
import Security
import XCTest
@testable import FlyxMeshKit

final class LoopbackTests: XCTestCase {
    @MainActor func testExitRefreshFollowsNodeSwitchOnSameProxyPort() async throws {
        func upstream(ip: String) throws -> LoopbackFixture {
            try LoopbackFixture(exchange: { request, client in
                XCTAssertTrue(request.hasPrefix("CONNECT 203.0.113.8:80 "))
                try client.send("HTTP/1.1 200 Connection Established\r\n\r\n")
                _ = try client.readHeader()
                try client.send(httpResponse(200, body: "{\"ip\":\"\(ip)\"}"))
            })
        }
        let first = try upstream(ip: "192.0.2.1")
        let second = try upstream(ip: "192.0.2.2")
        defer { withExtendedLifetime((first, second)) {} }
        let nodes = [first, second].enumerated().map { index, server in
            ProxyProfile(name: "Node \(index)", host: "proxy.test", port: Int(server.port),
                         upstreamIP: "127.0.0.1", protocolName: "http")
        }
        let config = AppConfig(engine: .mihomo, mode: .global, active: nodes[0].id, profiles: nodes)
        let proxy = LocalHTTPSProxyServer(config: config)
        let port = try await proxy.start()
        defer { proxy.stop() }
        let url = try XCTUnwrap(URL(string: "http://203.0.113.8/exit"))
        let service = DiagnosticsService(ipInfoURL: url, traceURL: url)
        let before = try await service.checkExitInfo(viaLocalProxyPort: port)
        XCTAssertEqual(before.ip, "192.0.2.1")
        let updates = TunnelIPC.ConfigUpdates { request in
            await Task.yield()
            var next = config
            next.active = request.nodeID ?? ""
            proxy.reload(config: next, closeConnections: next.interruptOnSwitch)
        }
        updates.enqueue(.init(command: .switchNode, nodeID: nodes[0].id))
        updates.enqueue(.init(command: .switchNode, nodeID: nodes[1].id))
        updates.enqueue(.init(command: .reloadConfig))
        await updates.waitUntilIdle()
        let after = try await service.checkExitInfo(viaLocalProxyPort: port)
        XCTAssertEqual(after.ip, "192.0.2.2")
        XCTAssertEqual(proxy.boundPort, port)
    }

    func testReloadCanCloseExistingSessionsWithoutDroppingListener() async throws {
        let target = try LoopbackFixture { _ in httpResponse(200, body: "still open") }
        let proxy = LocalHTTPSProxyServer(ruleEngine: RuleEngine(mode: .direct))
        let port = try await proxy.start()
        defer { proxy.stop() }
        func openTunnel() throws -> TestSocket {
            let client = try TestSocket(port: port)
            try client.send("CONNECT 127.0.0.1:\(target.port) HTTP/1.1\r\n\r\n")
            XCTAssertEqual(try client.readHeader(), "HTTP/1.1 200 Connection Established\r\n\r\n")
            return client
        }
        let preserved = try openTunnel()
        proxy.reload(ruleEngine: RuleEngine(mode: .global), activeProfile: nil)
        try preserved.send("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(try preserved.readToEnd().contains("still open"))

        let interrupted = try openTunnel()
        proxy.reload(ruleEngine: RuleEngine(mode: .direct), activeProfile: nil, closeConnections: true)
        XCTAssertEqual(try interrupted.readToEnd(), "")
        XCTAssertEqual(proxy.boundPort, port)
        let fresh = try openTunnel()
        proxy.closeAllConnections()
        XCTAssertEqual(try fresh.readToEnd(), "")
        XCTAssertEqual(proxy.boundPort, port)
    }

    func testHTTPSProxyRoutesNamedCustomTarget() async throws {
        let upstream = try TLSLoopbackFixture()
        let feed = SubscriptionFeed(id: "feed", name: "Feed")
        let primary = ProxyProfile(name: "Primary", host: "primary.invalid", port: 443, feed: feed.id)
        let selected = ProxyProfile(name: "Selected", host: "upstream.test", port: Int(upstream.port), sni: "upstream.test",
                                    username: "user", password: "fixture", upstreamIP: "127.0.0.1", insecure: true, feed: feed.id)
        let config = AppConfig(active: primary.id, activeFeedID: feed.id, profiles: [primary, selected], feeds: [feed],
                               customRules: [.init(type: .ipCIDR, value: "203.0.113.8/32", action: .proxy, target: selected.name)])
        let proxy = LocalHTTPSProxyServer(config: config)
        let port = try await proxy.start()
        defer { proxy.stop() }
        let client = try TestSocket(port: port)
        try client.send("CONNECT 203.0.113.8:443 HTTP/1.1\r\n\r\n")
        XCTAssertEqual(try client.readHeader(), "HTTP/1.1 200 Connection Established\r\n\r\n")
        XCTAssertEqual(try client.readToEnd(), "secure upstream")
    }

    func testDomainTraceDirectProxyAndBlockedHandshakes() async throws {
        let target = try LoopbackFixture { _ in httpResponse(403) }
        let diagnostics = DiagnosticsService()
        let direct = await diagnostics.traceDomain(" HTTP://LOCALHOST.:\(target.port)/test#fragment ", config: .init(mode: .direct),
                                                   localProxyPort: 1, liveMembers: [:])
        XCTAssertTrue(direct.ok)
        XCTAssertEqual(direct.domain, "localhost")
        XCTAssertNil(direct.url?.fragment)
        XCTAssertTrue(direct.dns.addresses.contains("127.0.0.1"))
        XCTAssertEqual(direct.rule.action, .direct)
        XCTAssertEqual(direct.route.chain, ["DIRECT"])
        XCTAssertEqual(direct.handshake.httpStatus, 403)
        XCTAssertEqual(direct.handshake.viaLocalProxy, false)

        let upstream = try LoopbackFixture(exchange: { request, client in
            XCTAssertTrue(request.hasPrefix("CONNECT 203.0.113.8:80 "))
            try client.send("HTTP/1.1 200 Connection Established\r\n\r\n")
            _ = try client.readHeader()
            try client.send(httpResponse(204))
        })
        let profile = ProxyProfile(name: "Proxy", host: "proxy.test", port: Int(upstream.port),
                                   upstreamIP: "127.0.0.1", protocolName: "http")
        let proxy = LocalHTTPSProxyServer(ruleEngine: .init(mode: .global), activeProfile: profile)
        let port = try await proxy.start()
        defer { proxy.stop() }

        let proxied = await diagnostics.traceDomain("http://203.0.113.8/probe",
                                                    config: .init(engine: .mihomo, mode: .global, profiles: [profile]),
                                                    localProxyPort: port, liveMembers: [:])
        XCTAssertTrue(proxied.ok)
        XCTAssertEqual(proxied.dns.status, .warning)
        XCTAssertEqual(proxied.route.chain, ["Proxy"])
        XCTAssertEqual(proxied.handshake.viaLocalProxy, true)
        XCTAssertEqual(proxied.handshake.httpStatus, 204)

        let blockedRule = FeedRule(type: .ipCIDR, value: "203.0.113.0/24", action: .reject)
        let feed = SubscriptionFeed(name: "Feed", rules: [blockedRule])
        var config = AppConfig(activeFeedID: feed.id, feeds: [feed])
        let blocked = await diagnostics.traceDomain("203.0.113.8", config: config, localProxyPort: port, liveMembers: [:])
        XCTAssertEqual(blocked.failedStage, .rule)
        XCTAssertEqual(blocked.handshake.status, .skipped)
        XCTAssertEqual(blocked.handshake.message, "规则已拦截")
        config.disabledFeedRules = [blockedRule.signature]
        config.settings.proxyBypass = "203.0.113.0/24"
        XCTAssertEqual(RuleEngine(config: config).evaluate(host: "203.0.113.8").layer, .protection)

        let invalid = await diagnostics.traceDomain("ftp://localhost", config: .init(mode: .direct),
                                                    localProxyPort: nil, liveMembers: [:])
        XCTAssertEqual(invalid.failedStage, .dns)
        XCTAssertEqual(invalid.rule.status, .skipped)
        XCTAssertEqual(invalid.handshake.status, .skipped)
    }

    func testRealCONNECTPlainHTTPRejectedRouteAndHotReload() async throws {
        let target = try LoopbackFixture { request in
            let expected = request.hasPrefix("GET /inside?key=1 HTTP/1.1\r\n") &&
                !request.lowercased().contains("proxy-authorization:")
            return httpResponse(expected ? 200 : 400, body: expected ? "loopback reply" : "unexpected request")
        }
        let blocked = CustomRule(type: .ipCIDR, value: "203.0.113.0/24", action: .reject)
        let server = LocalHTTPSProxyServer(ruleEngine: RuleEngine(customRules: [blocked], fallback: .proxy))
        let port = try await server.start(port: 0)
        defer { server.stop() }
        XCTAssertNotEqual(port, 0)
        XCTAssertEqual(server.boundPort, port)

        let client = try TestSocket(port: port)
        try client.send("CONNECT 127.0.0.1:\(target.port) HTTP/1.1\r\nHost: 127.0.0.1:\(target.port)\r\n\r\n")
        XCTAssertEqual(try client.readHeader(), "HTTP/1.1 200 Connection Established\r\n\r\n")
        try client.send("GET /inside?key=1 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(try client.readToEnd().contains("loopback reply"))
        client.close()

        let plain = try TestSocket(port: port)
        try plain.send("GET http://127.0.0.1:\(target.port)/inside?key=1 HTTP/1.1\r\nHost: wrong.example\r\nProxy-Authorization: Basic fixture\r\n\r\n")
        XCTAssertTrue(try plain.readToEnd().contains("loopback reply"))
        plain.close()

        let rejected = try TestSocket(port: port)
        try rejected.send("CONNECT 203.0.113.1:443 HTTP/1.1\r\nHost: 203.0.113.1\r\n\r\n")
        XCTAssertEqual(try rejected.readHeader(), "HTTP/1.1 403 Forbidden\r\n\r\n")
        rejected.close()

        server.reload(ruleEngine: RuleEngine(mode: .global), activeProfile: nil)
        XCTAssertEqual(server.boundPort, port)
        let afterReload = try TestSocket(port: port)
        try afterReload.send("CONNECT 203.0.113.1:443 HTTP/1.1\r\n\r\n")
        XCTAssertEqual(try afterReload.readHeader(), "HTTP/1.1 502 Bad Gateway\r\n\r\n")
        afterReload.close()

        server.stop()
        XCTAssertNil(server.boundPort)
        XCTAssertGreaterThan(server.trafficMeter.totals.uploadedBytes, 0)
        XCTAssertGreaterThan(server.trafficMeter.totals.downloadedBytes, 0)
        XCTAssertGreaterThan(server.trafficMeter.samples.reduce(0) { $0 + $1.downloadedBytes }, 0)
        let connections = server.trafficMeter.recentConnections
        let direct = try XCTUnwrap(connections.first { $0.host == "127.0.0.1" && $0.downloadedBytes > 0 })
        XCTAssertEqual(direct.decision.layer, .protection)
        XCTAssertEqual(direct.decision.matchedRuleDescription, "LAN protection")
        let reject = try XCTUnwrap(connections.first { $0.decision.action == .reject })
        XCTAssertEqual(reject.host, "203.0.113.1")
        XCTAssertEqual(reject.decision.layer, .custom)
        XCTAssertTrue(reject.decision.matchedRuleDescription.contains("203.0.113.0/24"))
        // NWListener.cancel() returns before the kernel necessarily releases the port.
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            do {
                try TestSocket(port: port).close()
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ECONNREFUSED) {
                break
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ECONNRESET) {
                // Darwin can reset a handshake already in flight during cancellation.
                // Keep polling until the listener actually refuses a fresh connection.
            }
            guard ContinuousClock.now < deadline else {
                return XCTFail("Stopped proxy still accepts connections on port \(port) after 2 seconds")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testRealUpstreamCONNECTUsesIPPinAndReplacesAuthorization() async throws {
        let upstream = try LoopbackFixture { request in
            let expected = request.hasPrefix("CONNECT 203.0.113.2:443 HTTP/1.1\r\n") &&
                request.contains("Proxy-Authorization: Basic dXNlcjpmaXh0dXJl\r\n") &&
                !request.contains("bad-credential")
            return expected ? Data("HTTP/1.1 200 OK\r\n\r\nfrom upstream".utf8) : httpResponse(407)
        }
        let profile = ProxyProfile(host: "test.invalid", port: Int(upstream.port), username: "user", password: "fixture",
                                   upstreamIP: "127.0.0.1", protocolName: "http")
        let server = LocalHTTPSProxyServer(ruleEngine: RuleEngine(mode: .global), activeProfile: profile)
        let port = try await server.start()
        defer { server.stop() }
        let client = try TestSocket(port: port)
        try client.send("CONNECT 203.0.113.2:443 HTTP/1.1\r\nProxy-Authorization: bad-credential\r\n\r\n")
        XCTAssertEqual(try client.readHeader(), "HTTP/1.1 200 Connection Established\r\n\r\n")
        XCTAssertEqual(try client.readToEnd(), "from upstream")
    }

    func testTLSUpstreamCONNECTAndTrustOverride() async throws {
        let upstream = try TLSLoopbackFixture()
        var profile = ProxyProfile(host: "upstream.test", port: Int(upstream.port), sni: "upstream.test",
                                   username: "user", password: "fixture", upstreamIP: "127.0.0.1")
        let server = LocalHTTPSProxyServer(ruleEngine: RuleEngine(mode: .global), activeProfile: profile)
        let port = try await server.start()
        defer { server.stop() }

        let untrusted = try TestSocket(port: port)
        try untrusted.send("CONNECT 203.0.113.8:443 HTTP/1.1\r\n\r\n")
        XCTAssertEqual(try untrusted.readHeader(), "HTTP/1.1 502 Bad Gateway\r\n\r\n")
        untrusted.close()

        profile.insecure = true
        server.reload(ruleEngine: RuleEngine(mode: .global), activeProfile: profile)
        let trusted = try TestSocket(port: port)
        try trusted.send("CONNECT 203.0.113.8:443 HTTP/1.1\r\n\r\n")
        XCTAssertEqual(try trusted.readHeader(), "HTTP/1.1 200 Connection Established\r\n\r\n")
        XCTAssertEqual(try trusted.readToEnd(), "secure upstream")
    }

    func testDiagnosticsLatencyAndBandwidthUseSelectedUpstream() async throws {
        let upstream = try LoopbackFixture(exchange: { request, client in
            if request.hasPrefix("CONNECT ") {
                try client.send("HTTP/1.1 200 OK\r\n\r\n")
                let innerRequest = try client.readHeader()
                try client.send(innerRequest.contains("/204") ? httpResponse(204) : httpResponse(200, body: String(repeating: "A", count: 8192)))
            } else {
                try client.send(request.contains("/204") ? httpResponse(204) : httpResponse(200, body: String(repeating: "A", count: 8192)))
            }
        })
        let profile = ProxyProfile(host: "proxy.test", port: Int(upstream.port), upstreamIP: "127.0.0.1", protocolName: "http")
        let target = try XCTUnwrap(URL(string: "http://203.0.113.8/204"))
        let bandwidth = try XCTUnwrap(URL(string: "http://203.0.113.8/download"))
        let service = DiagnosticsService(bandwidthURL: bandwidth)
        let latency = await service.testNodeLatency(profile: profile, delayTestURL: target, timeout: 3)
        XCTAssertNil(latency.error)
        XCTAssertNotNil(latency.latencyMS)
        let result = try await service.runBandwidthTest(profile: profile, maxBytes: 1024, maxSeconds: 3)
        XCTAssertEqual(result.bytes, 1024)
        XCTAssertGreaterThan(result.mbps, 0)
    }

    func testSimpleNodePrefersItsSuppliedEngineAndRequires204() async throws {
        let local = try LoopbackFixture(exchange: { request, client in
            var line = request
            if request.hasPrefix("CONNECT ") {
                try client.send("HTTP/1.1 200 OK\r\n\r\n")
                line = try client.readHeader()
            }
            try client.send(httpResponse(line.contains("/204") ? 204 : 302))
        })
        let port = local.port
        let node = ProxyProfile(host: "proxy.test", port: 1, upstreamIP: "127.0.0.1", protocolName: "http",
                                outboundJSON: try jsonData(["type": "http", "detour": "Hop"]))
        let target = try XCTUnwrap(URL(string: "http://203.0.113.8/204"))
        let blocked = await DiagnosticsService().testNodeLatency(profile: node, delayTestURL: target, timeout: 2)
        XCTAssertTrue(blocked.error?.contains("内核") == true)
        let service = DiagnosticsService(nodeProxy: { _ in port })
        let success = await service.testNodeLatency(profile: node, delayTestURL: target, timeout: 2)
        XCTAssertNil(success.error)
        XCTAssertGreaterThan(success.latencyMS ?? 0, 0)
        let login = try XCTUnwrap(URL(string: "http://203.0.113.8/login"))
        let rejected = await service.testNodeLatency(profile: node, delayTestURL: login, timeout: 2)
        XCTAssertTrue(rejected.error?.contains("302") == true)
    }

    func testCurrentSiteProbeUsesLocalProxyAndRecordsTraffic() async throws {
        let upstream = try LoopbackFixture(exchange: { request, client in
            XCTAssertTrue(request.hasPrefix("CONNECT 203.0.113.8:80 "))
            try client.send("HTTP/1.1 200 Connection Established\r\n\r\n")
            let forwarded = try client.readHeader()
            try client.send(httpResponse(forwarded.hasPrefix("GET /probe ") ? 204 : 400))
        })
        let profile = ProxyProfile(host: "proxy.test", port: Int(upstream.port),
                                   upstreamIP: "127.0.0.1", protocolName: "http")
        let engine = RuleEngine(mode: .global)
        let proxy = LocalHTTPSProxyServer(ruleEngine: engine, activeProfile: profile)
        let port = try await proxy.start()
        defer { proxy.stop() }

        let url = try XCTUnwrap(URL(string: "http://203.0.113.8/probe"))
        let result = await DiagnosticsService().probeSite(target: SiteTarget(name: "Loopback", url: url),
                                                           viaLocalProxyPort: port, ruleEngine: engine)
        XCTAssertEqual(result.statusCode, 204)
        XCTAssertEqual(result.route?.action, .proxy)
        proxy.stop()
        XCTAssertGreaterThan(proxy.trafficMeter.totals.uploadedBytes, 0)
        XCTAssertEqual(proxy.trafficMeter.recentConnections.first?.host, "203.0.113.8")
    }

    func testCancellingSubscriptionStopsAllStreamsAndAllowsImmediateRetry() async throws {
        let started = expectation(description: "Four active subscription streams")
        let stopped = expectation(description: "All connections closed on cancellation")
        started.expectedFulfillmentCount = 4
        stopped.expectedFulfillmentCount = 4
        let fixture = try LoopbackFixture(exchange: { request, client in
            if request.contains("GET /retry ") {
                try client.send(httpResponse(200, body: "proxies: [{name: Demo, type: http, server: edge.example, port: 443}]\n"))
                return
            }
            try client.send("HTTP/1.1 200 OK\r\nContent-Length: 10000\r\nConnection: close\r\n\r\n{")
            started.fulfill()
            _ = try? client.readToEnd()
            stopped.fulfill()
        })
        defer { withExtendedLifetime(fixture) {} }
        let host = "http://127.0.0.1:\(fixture.port)"
        let task = Task { try await SubscriptionService().pull(host + "/open_api/sub/demo", format: .pxlocal) }
        await fulfillment(of: [started], timeout: 3)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("cancelled request returned a partial subscription")
        } catch is CancellationError {}
        let retry = try await SubscriptionService().pull(host + "/retry", format: .clash)
        XCTAssertEqual(retry.profiles.first?.name, "Demo")
        await fulfillment(of: [stopped], timeout: 3)
    }

    func testSubscriptionPullUsesAllFourFLYXVariants() async throws {
        let fixture = try LoopbackFixture { request in
            let lower = request.lowercased()
            guard lower.contains("x-flyxmesh-subscription: 1"), request.contains("token=tes%2Bt+value") else { return httpResponse(400) }
            if request.contains("format=pxlocal"), request.contains("PxLocal/1") {
                return httpResponse(200, body: #"{"name":"Flyx","nodes":[{"name":"美西 HTTPS","host":"edge.example.com","port":443}]}"#,
                                    headers: "Subscription-Userinfo: total=99\r\n")
            }
            if request.contains("format=clash"), request.contains("FlyxMesh/1 Mihomo") {
                return httpResponse(200, body: """
                proxies: [{name: 美西 HTTPS, type: http, server: edge.example.com, port: 443, tls: true}]
                proxy-groups: [{name: Clash Group, type: select, proxies: [美西 HTTPS]}]
                rules: ["MATCH,Clash Group"]
                """)
            }
            if request.contains("format=singbox"), request.contains("FlyxMesh/1 sing-box/1.14.7") {
                return httpResponse(200, body: """
                {"outbounds":[{"type":"http","tag":"美西 HTTPS","server":"edge.example.com","server_port":443,"tls":{"enabled":true}},
                {"type":"selector","tag":"Sing Group","outbounds":["美西 HTTPS"]}],"route":{"final":"Sing Group"}}
                """)
            }
            if request.contains("format=base64"), request.contains("FlyxMesh/1 Mihomo") {
                let uri = "https://edge.example.com:443#%E7%BE%8E%E8%A5%BF%20HTTPS"
                return httpResponse(200, body: Data(uri.utf8).base64EncodedString())
            }
            return httpResponse(400)
        }
        let imported = try await SubscriptionService().pull("http://127.0.0.1:\(fixture.port)/open_api/sub/id?token=tes%2Bt%20value")
        XCTAssertEqual(imported.feed.kind, "flyx")
        XCTAssertEqual(imported.feed.meta?.totalBytes, 99)
        XCTAssertEqual(Set(imported.bodies.keys), Set(SubscriptionFormat.allCases))
        XCTAssertTrue(imported.formatErrors.isEmpty)
        XCTAssertEqual(imported.profiles.count, 4)
        XCTAssertEqual(imported.feed.defaultAction, .proxy)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        try imported.saveBodies(to: store)
        for (format, body) in imported.bodies {
            XCTAssertEqual(try store.loadFeedBody(feedID: imported.feed.id, format: format), body)
        }

        var config = AppConfig(profiles: [ProxyProfile(name: "Manual HTTPS", host: "manual.example.com", port: 443)])
        imported.apply(to: &config)
        let expected: [(ProxyEngine, String)] = [(.https, "flyx"), (.mihomo, "clash"), (.singbox, "singbox"), (.xray, "xray")]
        for (engine, source) in expected {
            let nodes = config.profiles(for: engine)
            XCTAssertEqual(nodes.map(\.name), ["Manual HTTPS", "美西 HTTPS"])
            XCTAssertEqual(nodes.map(\.source), ["manual", source])
            config.active = try XCTUnwrap(imported.profiles.first { $0.name == "美西 HTTPS" }).id
            XCTAssertEqual(config.activeProfile(for: engine)?.source, source)
        }
        XCTAssertEqual(config.groups(for: .mihomo, feed: imported.feed).map(\.name), ["Clash Group"])
        XCTAssertEqual(config.groups(for: .singbox, feed: imported.feed).map(\.name), ["Sing Group"])
        XCTAssertTrue(config.groups(for: .https, feed: imported.feed).isEmpty)
    }

    func testFLYXShareVariantDistinguishesOtherProtocolsFromDamagedResponses() async throws {
        let service = SubscriptionService()
        let valid = [
            "naive+https://user:pass@edge.example:443#Other",
            "tuic://00000000-0000-4000-8000-000000000001:pass@edge.example:443?alpn=h3",
            "anytls://pass@edge.example:443/?sni=edge.example"
        ].joined(separator: "\n")
        for body in [valid, "", "naive+https://missing@edge.example:443", "<html>gateway error</html>"] {
            let encoded = Data(body.utf8).base64EncodedString()
            let fixture = try LoopbackFixture { request in
                if request.contains("format=pxlocal") { return httpResponse(200, body: #"{"version":1,"nodes":[]}"#) }
                if request.contains("format=base64") { return httpResponse(200, body: encoded) }
                return httpResponse(503)
            }
            let imported = try await service.pull("http://127.0.0.1:\(fixture.port)/open_api/sub/id")
            XCTAssertEqual(imported.formatErrors[.base64] == nil, body.isEmpty || body == valid)
            XCTAssertEqual(imported.bodies[.base64] != nil, body.isEmpty || body == valid)
            XCTAssertThrowsError(try service.importOffline(Data(encoded.utf8), format: .base64))
        }
    }

    func testPartialRefreshKeepsCachedVariantsAndReportsFailure() async throws {
        let partial = try LoopbackFixture { request in
            request.contains("format=pxlocal") ? httpResponse(200, body: #"{"version":1,"nodes":[]}"#) : httpResponse(503)
        }
        let service = SubscriptionService()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try SharedStore(directory: directory)
        var initial = try service.importOffline(Data("socks5://192.0.2.1:1080#First".utf8), format: .base64)
        let url = "http://127.0.0.1:\(partial.port)/open_api/sub/id"
        initial.feed.url = url
        initial.feed.kind = "flyx"
        var config = AppConfig(engine: .xray)
        initial.apply(to: &config)
        try initial.saveBodies(to: store)
        let previous = config
        let result = try await service.pull(url, existingFeed: config.activeFeed)
        XCTAssertEqual(result.formatErrors.count, 3)
        XCTAssertFalse(result.apply(to: &config, store: store))
        XCTAssertEqual(config.profiles, previous.profiles)
        XCTAssertEqual(config.active, previous.active)
        XCTAssertEqual(config.activeFeed?.syncedAt, previous.activeFeed?.syncedAt)
        XCTAssertNotNil(config.activeFeed?.syncError)
        XCTAssertEqual(try store.loadFeedBody(feedID: initial.feed.id, format: .base64), initial.bodies[.base64])
        XCTAssertNoThrow(try XrayConfigCompiler.compile(config: config))
        var first = AppConfig()
        XCTAssertTrue(result.apply(to: &first))
        XCTAssertNotNil(first.activeFeed?.syncError)
        let denied = try LoopbackFixture { request in
            request.contains("format=pxlocal") ? httpResponse(200, body: #"{"version":1,"nodes":[]}"#) : httpResponse(403)
        }
        do {
            _ = try await service.pull("http://127.0.0.1:\(denied.port)/open_api/sub/id", existingFeed: config.activeFeed)
            XCTFail("Expected explicit denial")
        } catch FlyxMeshError.httpStatus(403) {}
    }

    func testDiagnosticsClassificationAndTraceFallbackOnLoopback() async throws {
        let fixture = try LoopbackFixture { request in
            if request.hasPrefix("GET /challenge ") {
                return httpResponse(403, body: "Just a moment", headers: "cf-mitigated: challenge\r\n")
            }
            if request.hasPrefix("GET /trace ") {
                return httpResponse(200, body: "ip=203.0.113.6\nloc=US\n")
            }
            if request.hasPrefix("GET /204 ") { return httpResponse(204) }
            return httpResponse(503)
        }
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)"))
        let service = DiagnosticsService(ipInfoURL: base.appendingPathComponent("unavailable"), traceURL: base.appendingPathComponent("trace"))
        let result = await service.probeSite(target: SiteTarget(name: "Challenge", url: base.appendingPathComponent("challenge")))
        XCTAssertEqual(result.state, .challenge)
        XCTAssertEqual(result.statusCode, 403)
        XCTAssertEqual(result.route?.action, .direct)
        let exit = try await service.checkExitInfo()
        XCTAssertEqual(exit, ExitInfo(ip: "203.0.113.6", region: "US", countryCode: "US"))
    }

    func testRestrictedRedirectsDoNotReportSuccessOrExposeRedirectTokens() async throws {
        let fixture = try LoopbackFixture { request in
            let location: String
            switch request.components(separatedBy: " ").dropFirst().first {
            case "/region": location = "/unsupported%5Fcountry?token=PRIVATE"
            case "/login": location = "https://blocked.example.org/login"
            case "/outside": location = "https://unrelated.test/title/81280792"
            case "/inside": location = "/gb/title/81280792"
            case "/verify": return httpResponse(200, headers: "cf-mitigated: challenge; region=edge\r\n")
            case "/busy": return httpResponse(429)
            default: return httpResponse(503)
            }
            return httpResponse(302, headers: "Location: \(location)\r\n")
        }
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:\(fixture.port)"))
        let service = DiagnosticsService()
        for (id, path, expected) in [("chatgpt", "region", SiteProbeState.blocked), ("custom", "login", .ok),
                                     ("netflix", "outside", .blocked), ("netflix", "inside", .ok),
                                     ("custom", "verify", .challenge), ("custom", "busy", .blocked)] {
            let target = SiteTarget(id: id, name: id, url: base.appendingPathComponent(path))
            let result = await service.probeSite(target: target)
            XCTAssertEqual(result.state, expected, path)
            XCTAssertFalse(result.reason.contains("PRIVATE"))
        }
    }

    func testHTTPChunkFramingDoesNotForwardPipelinedRequests() throws {
        let input = "POST http://example.org/upload HTTP/1.1\r\nTransfer-Encoding: chunked\r\nConnection: Foo\r\nFoo: remove"
        let request = try ProxyRequest(Data(input.utf8))
        let header = String(decoding: request.forwardedHeader(absolute: false, authorization: nil), as: UTF8.self)
        XCTAssertTrue(header.contains("Transfer-Encoding: chunked\r\n"))
        XCTAssertFalse(header.contains("Foo"))
        var body = request.body
        XCTAssertEqual(try body.consume(Data("3\r".utf8)), Data())
        XCTAssertEqual(try body.consume(Data("\nabc\r\n0\r\nX-Trailer: something\r\n\r\nGET /next\r\n\r\n".utf8)),
                       Data("3\r\nabc\r\n0\r\n\r\n".utf8))
        XCTAssertTrue(body.isFinished)
        XCTAssertThrowsError(try ProxyRequest(Data((input + "\r\nContent-Length: 3").utf8)))
    }
}

private func httpResponse(_ code: Int, body: String = "", headers: String = "") -> Data {
    Data("HTTP/1.1 \(code) Test\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\(headers)\r\n\(body)".utf8)
}

private final class LoopbackFixture {
    let port: UInt16
    private let source: DispatchSourceRead

    convenience init(handler: @escaping @Sendable (String) -> Data) throws {
        try self.init(exchange: { request, client in try client.send(handler(request)) })
    }

    init(exchange: @escaping @Sendable (String, TestSocket) throws -> Void) throws {
        let socket = try TestSocket()
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        try socket.withAddress(&address) { pointer, length in
            guard Darwin.bind(socket.fd, pointer, length) == 0, Darwin.listen(socket.fd, 16) == 0 else { throw TestSocket.error() }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        try socket.withAddress(&address) { pointer, _ in
            guard getsockname(socket.fd, pointer, &length) == 0 else { throw TestSocket.error() }
        }
        port = UInt16(bigEndian: address.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: socket.fd, queue: DispatchQueue(label: "fixture.accept"))
        self.source = source
        source.setEventHandler {
            let fd = accept(socket.fd, nil, nil)
            guard fd >= 0 else { return }
            DispatchQueue.global().async {
                let client = TestSocket(fd: fd)
                if let request = try? client.readHeader() { try? exchange(request, client) }
                _ = Darwin.shutdown(fd, SHUT_WR)
            }
        }
        source.setCancelHandler { socket.close() }
        source.resume()
    }

    deinit { source.cancel() }
}

private final class TestSocket: @unchecked Sendable {
    private(set) var fd: Int32
    private var buffered = Data()

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.error() }
        self.fd = fd
        setupTimeouts()
    }

    init(fd: Int32) {
        self.fd = fd
        setupTimeouts()
    }

    convenience init(port: UInt16) throws {
        try self.init()
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        try withAddress(&address) { pointer, length in
            guard Darwin.connect(fd, pointer, length) == 0 else { throw Self.error() }
        }
    }

    deinit { close() }

    func close() {
        guard fd >= 0 else { return }
        _ = Darwin.close(fd)
        fd = -1
    }

    private func setupTimeouts() {
        var enabled: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
    }

    func send(_ string: String) throws { try send(Data(string.utf8)) }

    func send(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var index = 0
            while index < buffer.count {
                let sent = Darwin.send(fd, buffer.baseAddress?.advanced(by: index), buffer.count - index, 0)
                guard sent > 0 else { throw Self.error() }
                index += sent
            }
        }
    }

    func readHeader() throws -> String {
        let delimiter = Data([13, 10, 13, 10])
        while buffered.count < 64 * 1024 {
            if let boundary = buffered.range(of: delimiter) {
                let header = String(decoding: buffered[..<boundary.upperBound], as: UTF8.self)
                buffered = Data(buffered[boundary.upperBound...])
                return header
            }
            guard try receive() else { throw Self.error() }
        }
        throw Self.error()
    }

    func readToEnd() throws -> String {
        while try receive() {}
        return String(decoding: buffered, as: UTF8.self)
    }

    private func receive() throws -> Bool {
        var bytes = [UInt8](repeating: 0, count: 2048)
        let count = Darwin.recv(fd, &bytes, bytes.count, 0)
        guard count >= 0 else { throw Self.error() }
        buffered.append(contentsOf: bytes.prefix(count))
        return count > 0
    }

    func withAddress(_ address: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>, socklen_t) throws -> Void) rethrows {
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    static func error() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}

private final class TLSLoopbackFixture {
    private let listener: NWListener
    let port: UInt16

    init() throws {
        let certificateData = try XCTUnwrap(Data(base64Encoded: Self.certificateBase64, options: .ignoreUnknownCharacters))
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, certificateData as CFData))
        let keyData = try XCTUnwrap(Data(base64Encoded: Self.keyBase64, options: .ignoreUnknownCharacters))
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 2048
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(keyData as CFData, attrs as CFDictionary, &error) else {
            if let error { throw error.takeRetainedValue() }
            throw FlyxMeshError.invalid("Invalid test private key")
        }
        let identity = try XCTUnwrap(SecIdentityCreate(nil, certificate, key))
        let native = try XCTUnwrap(sec_identity_create(identity))
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, native)
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let bound = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "fixture.tls")
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: bound.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Self.readRequest(connection)
        }
        listener.start(queue: queue)
        guard bound.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            listener.cancel()
            throw FlyxMeshError.unavailable("TLS fixture did not bind")
        }
        self.port = port.rawValue
    }

    private static func readRequest(_ connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
            let bytes = buffered + (data ?? Data())
            if bytes.range(of: Data([13, 10, 13, 10])) != nil {
                let request = String(decoding: bytes, as: UTF8.self)
                let expected = request.hasPrefix("CONNECT 203.0.113.8:443 HTTP/1.1\r\n") &&
                    request.contains("Proxy-Authorization: Basic dXNlcjpmaXh0dXJl\r\n")
                let response = expected ? Data("HTTP/1.1 200 OK\r\n\r\nsecure upstream".utf8) : httpResponse(407)
                connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            } else if complete || error != nil || bytes.count >= 8192 {
                connection.cancel()
            } else {
                readRequest(connection, buffered: bytes)
            }
        }
    }

    deinit { listener.cancel() }

    // Self-signed loopback certificate and test-only RSA private key.
    private static let keyBase64 = """
    MIIEpQIBAAKCAQEA03w0KSLWj6hl2U+5vOYeAC2BPdIHK9ha4hV6a47kozsWVfDqqSqPCgdsoynb36GnmYk9ElMFIKtjBMiFXYsi
    PfkSwlVmRkjq+ecR0yehIGSrP8WQ6NG3PotUdmtXyyjbF7Ovud8FDwrv6SEjhi8zNFamn+UxWVW1zKq0J0oip5l6T6toftPONMab
    WYs5f2zC/R0EyrCbtSoIqdI+wwADU5UlYEkbRIe+HNvYMIEIZWHPCbHAFgzs9LHVbzh5Gmof8ULBRAdbKmZyHsoUFtox3uC85Xf9
    hajyvbJSWbD1t/RQeWocK3XytarYg5mFDoTp1pRUwiscbN5J6FVm3LDYAwIDAQABAoIBABe7+bKgKUpIEN4Zl3O+s6E7eiSw/IMM
    Le7vkCSgDcLP78rHVd6UWyc5/BQ3r2hioQeXIlZ7ILkw4tT3mBgOdFJWMKfEo8zBhDV1nEeBTBDxm1J13rRyTMllI56Cn4C6XhRD
    4zXN9Khihtg4Et+NTobSLrMFKsum1ddZVQyPwmHioCWM6Vy8xh71RABvGoYvIFROHRpMaccrXhHOGKwKqlfvi1k4Dparo+acVpik
    X0keFKD9NZm1Y570EVJhnDvv43AAmTpFub962KG8zw+Pyvod2RBK4IvZiHdXYyXrobkHEnL5/1KYAopdXVJRzM3X2CXplyzzCmut
    FZvlAjym/VkCgYEA/48SOCw1woVF9BFwkKa9A67jzrGzG7Lxvzdohaw5D4LGh/vsD2V9XENNUKURFJiPF95wDNvr4gU43Huqs/nB
    95FABCYjmCkqnAVxGvX8STM9lhuwFjJIHp94sQW5HL6qgcbf8IxZoY03V3gJcQ3bZg9if/PUbDWHo0YjbPNxFz8CgYEA09moKJK5
    yomesVD5358YJe8m9WnK2rGIrlgg5Eda3ZadbHZy139QvZcjWpNfzgSspXM92dR+w7W9ZFkNGs0v7IMYGg3Pksp/ZDFQUDxMm9sw
    UcTgEJSjH54BBKeCxZBR3amUOA/EUne1VWi8I3gPUseEWpUcD83SuaxfOELMMj0CgYEAztHMnuU4hLoyyLksbgRix45MEsTA/NOu
    zV9cGYItk530aay5eCRcdcSJ15Ae6Jomg9yiteVtWrd7MwRqO8kO7vn/4tuyxrvaHfZReM5GZD8xwj+aG/yJXS8WD71f+CFeADUg
    mp4bE6EjfohIq9PZERm2T3LXINOZd8uVc+D4TyUCgYEAh0Zc0kuex23JH4CNjfWQ/egQAHVlSvBCTtGHbz0BEK20KCYafvCVJfr0
    YEnqyyrA84T64bWGnIHYRdN3Qr3y9BthsIFRInKblebHWfSnFn6IBC6qxOuknfPOwqIUJwNYwyodsw6eVeqKp9cRC7UGU92C7jR4
    jr7m6BjhVJOSwCECgYEAw2SXu6gu6hah/3xFS7pujbbBUUp1vulTxBWsGKakFkmI+/x99wfkzCzop1Cob0zz/wao6cGHwEAEzE86
    TVlKH2yl8uyDYS9+WOidH0+vsp8+8MxiwHFkS4cYYvISNzGCs3AditTtknOfs3kov9KS524poP9VuH87gZk3gKZZL8s=
    """
    private static let certificateBase64 = """
    MIICrDCCAZQCCQC1miMnTSBl8TANBgkqhkiG9w0BAQsFADAYMRYwFAYDVQQDDA11cHN0cmVhbS50ZXN0MB4XDTI2MTIwNjAyMjcy
    M1oXDTM2MTIwMzAyMjcyM1owGDEWMBQGA1UEAwwNdXBzdHJlYW0udGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEB
    ANN8NCki1o+oZdlPubzmHgAtgT3SByvYWuIVemuO5KM7FlXw6qkqjwoHbKMp29+hp5mJPRJTBSCrYwTIhV2LIj35EsJVZkZI6vnn
    EdMnoSBkqz/FkOjRtz6LVHZrV8so2xezr7nfBQ8K7+khI4YvMzRWpp/lMVlVtcyqtCdKIqeZek+raH7TzjTGm1mLOX9swv0dBMqw
    m7UqCKnSPsMAA1OVJWBJG0SHvhzb2DCBCGVhzwmxwBYM7PSx1W84eRpqH/FCwUQHWypmch7KFBbaMd7gvOV3/YWo8r2yUlmw9bf0
    UHlqHCt18rWq2IOZhQ6E6daUVMIrHGzeSehVZtyw2AMCAwEAATANBgkqhkiG9w0BAQsFAAOCAQEAr9kolvyZPtIdJaqe8JOsZlk2
    ZQ3iD4Mt21DMadeU7/ReXnK/kIgESsGgZHfXr3wu1B/Vrg+DKLbtE0/DlGKZmsh498dIWfbEG8Jqr2IIGw9OVdVKvfvmWLLpJq/w
    iR/ZBoX9cIvYovrGnrZ9UyudxZ2KfaY/F3/7jPnA9cxhvoPffxN1uilED3OnC6qAJfQ+ZiVR/MxdM0No3yoxoWBqBWq1KSjivt9J
    FIh9RBHE1yQ4bpA02AGoYdwlmPKQLAvVSrOmtDTsPDnKSi/wNpgoqQ4dG0v9pTTjHVPW63+jobZFd6G56lC9Lxqdv2P+clpqYl5/
    sseWrDTgYiycJAVM+A==
    """
}
