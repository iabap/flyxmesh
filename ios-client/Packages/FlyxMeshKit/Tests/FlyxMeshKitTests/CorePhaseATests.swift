import Foundation
import XCTest
import Yams
@testable import FlyxMeshKit

final class CorePhaseATests: XCTestCase {
    private let uuid = "0b6e4c38-8f0e-4a3e-9d2d-7a1c2b3c4d5e"
    private let rules = [
        CustomRule(type: .domainSuffix, value: "custom.example.org", action: .proxy),
        CustomRule(type: .domain, value: "exact.example.org", action: .reject),
        CustomRule(type: .domainKeyword, value: "skip", action: .direct, enabled: false),
        CustomRule(type: .ipCIDR, value: "2001:db8::1/32", action: .reject)
    ]

    func testMihomoPreservesProxiesRulesAndSanitizesProviders() throws {
        let source = """
        dns: {enable: true, nameserver: [127.0.0.1]}
        tun: {enable: true}
        external-controller-unix: /tmp/untrusted.sock
        mixed-port: 6000
        defaults: &endpoint {server: edge.example.org, port: 443}
        proxies:
          - {<<: *endpoint, name: Snell, type: snell, psk: "00123", version: 4, obfs-opts: {mode: http, host: example.org}}
          - {<<: *endpoint, name: AnyTLS, type: anytls, password: fixture, sni: h.example.org}
          - {<<: *endpoint, name: VLESS, type: vless, uuid: \(uuid), tls: true, flow: xtls-rprx-vision}
        proxy-groups:
          - {name: PROXY, type: select, proxies: [Snell, AnyTLS, VLESS]}
        proxy-providers:
          remote: {type: http, url: "https://example.org/proxies", path: ../../unsafe, interval: 300}
        rule-providers:
          inline: {type: inline, behavior: domain, path: /etc/hosts, payload: ["+.example.org"]}
        rules: ["RULE-SET,inline,PROXY", "MATCH,PROXY"]
        """
        let parsed = try ClashYAMLParser.parse(source)
        XCTAssertEqual(parsed.profiles.map(\.protocolName), ["snell", "anytls", "vless"])
        let keyword = CustomRule(type: .domainKeyword, value: "keyword", action: .direct)
        let config = AppConfig(engine: .mihomo, settings: ProxySettings(httpPort: 5001), active: parsed.profiles[1].id,
                               groupSelections: ["PROXY": "AnyTLS"], profiles: parsed.profiles, customRules: rules + [keyword],
                               ruleFallback: .direct)
        let runtime = try MihomoConfigCompiler.compile(config: config, clashYAML: Data(source.utf8), controllerPort: 5002, secret: "123abc")
        let text = String(decoding: runtime, as: UTF8.self)
        let yaml = try XCTUnwrap(compose(yaml: text))
        XCTAssertEqual(yaml["mixed-port"]?.int, 5001)
        XCTAssertEqual(yaml["bind-address"]?.string, "127.0.0.1")
        XCTAssertEqual(yaml["allow-lan"]?.bool, false)
        XCTAssertEqual(yaml["mode"]?.string, "rule")
        XCTAssertEqual(yaml["external-controller"]?.string, "127.0.0.1:5002")
        XCTAssertEqual(yaml["secret"]?.string, "123abc")
        XCTAssertEqual(yaml["dns"]?["enable"]?.bool, false)
        XCTAssertEqual(yaml["tun"]?["enable"]?.bool, false)
        XCTAssertEqual(yaml["profile"]?["store-selected"]?.bool, false)
        XCTAssertNil(yaml["external-controller-unix"])
        XCTAssertEqual(yaml["proxies"]?.array().map { $0["type"]?.string }, ["snell", "anytls", "vless"])
        XCTAssertEqual(yaml["proxies"]?.array().first?["obfs-opts"]?["mode"]?.string, "http")
        XCTAssertEqual(yaml["proxies"]?.array().last?["uuid"]?.string, uuid)
        XCTAssertEqual(yaml["proxy-groups"]?.array().first?["proxies"]?.array().first?.string, "AnyTLS")
        XCTAssertEqual(yaml["proxy-providers"]?["remote"]?["path"]?.string, "proxy-providers/" + stableID("remote"))
        XCTAssertNil(yaml["rule-providers"]?["inline"]?["path"])
        XCTAssertEqual(yaml["rule-providers"]?["inline"]?["payload"]?.array().first?.string, "+.example.org")
        let rows = try XCTUnwrap(yaml["rules"]?.array().compactMap(\.string))
        XCTAssertEqual(rows.first, "DOMAIN-SUFFIX,localhost,DIRECT")
        XCTAssertTrue(rows.contains("IP-CIDR,10.0.0.0/8,DIRECT,no-resolve"))
        XCTAssertEqual(Array(rows.suffix(6)), ["DOMAIN-SUFFIX,custom.example.org,PROXY", "DOMAIN,exact.example.org,REJECT",
                                             "IP-CIDR6,2001:db8::/32,REJECT,no-resolve", "DOMAIN-KEYWORD,keyword,DIRECT",
                                             "RULE-SET,inline,PROXY", "MATCH,DIRECT"])
        let single = try MihomoConfigCompiler.singleProxyYAML(profile: parsed.profiles[0], clashYAML: Data(source.utf8))
        let isolated = try XCTUnwrap(compose(yaml: single))
        XCTAssertEqual(isolated["proxies"]?.array().count, 1)
        XCTAssertEqual(isolated["proxies"]?.array().first?["psk"]?.string, "00123")
        XCTAssertNil(isolated["proxy-providers"])
        XCTAssertNil(isolated["mixed-port"])
    }

    func testMihomoRejectsLocalAndNonHTTPProviders() throws {
        for section in ["proxy-providers", "rule-providers"] {
            for value in ["{type: file, path: /etc/hosts}", "{type: http, url: 'file:///etc/hosts'}",
                          "{<<: {type: file}, path: /etc/hosts}"] {
                let source = Data("\(section): {unsafe: \(value)}".utf8)
                XCTAssertThrowsError(try MihomoConfigCompiler.compile(config: AppConfig(engine: .mihomo), clashYAML: source))
            }
        }
    }

    func testMihomoSynthesizesManualHTTPSAndGlobalSelection() throws {
        let node = ProxyProfile(name: "Manual", host: "proxy.example.org", port: 443, username: "user", password: "password",
                                upstreamIP: "203.0.113.4", insecure: true)
        let compiled = try MihomoConfigCompiler.compile(config: AppConfig(engine: .mihomo, mode: .global, profiles: [node]))
        let yaml = try XCTUnwrap(compose(yaml: String(decoding: compiled, as: UTF8.self)))
        let proxy = try XCTUnwrap(yaml["proxies"]?.array().first)
        XCTAssertEqual(proxy["type"]?.string, "http")
        XCTAssertEqual(proxy["tls"]?.bool, true)
        XCTAssertEqual(proxy["skip-cert-verify"]?.bool, true)
        XCTAssertEqual(proxy["server"]?.string, "203.0.113.4")
        XCTAssertEqual(proxy["sni"]?.string, "proxy.example.org")
        XCTAssertEqual(yaml["mode"]?.string, "global")
        XCTAssertEqual(yaml["proxy-groups"]?.array().first?["name"]?.string, "GLOBAL")
        XCTAssertEqual(yaml["proxy-groups"]?.array().first?["proxies"]?.array().first?.string, "Manual")
    }

    func testXrayShareURIProtocolsAndRealitySettings() throws {
        let vmess = Data("""
        {"add":"vm.example.org","port":443,"id":"\(uuid)","ps":"VMess","tls":"tls","net":"grpc","path":"edge","aid":"0"}
        """.utf8).base64EncodedString()
        let auth = Data("aes-128-gcm:example:password".utf8).base64EncodedString()
        let addresses = [
            "vless://\(uuid)@reality.example.org:443?security=reality&pbk=fixture&sid=0123&sni=tls.example.org&flow=xtls-rprx-vision&type=xhttp&path=/connect#Reality",
            "vmess://\(vmess)",
            "trojan://pass:word@tr.example.org:443?security=tls&type=ws&path=/ws&host=ws.example.org#Trojan",
            "ss://\(auth)@ss.example.org:443#SS",
            "socks5://login:pass@socks.example.org:1080#SOCKS5"
        ]
        let data = Data(Data(addresses.joined(separator: "\n").utf8).base64EncodedString().utf8)
        let parsed = try XrayConfigCompiler.parseSubscription(data)
        XCTAssertEqual(parsed.profiles.map(\.name), ["Reality", "VMess", "Trojan", "SS", "SOCKS5"])
        XCTAssertTrue(parsed.profiles.allSatisfy { $0.source == "xray" })
        let outbounds = try parsed.profiles.map { node in
            let isolated = try jsonObject(XrayConfigCompiler.singleNodeConfig(profile: node))
            return try XCTUnwrap((isolated["outbounds"] as? [[String: Any]])?.first)
        }
        XCTAssertEqual(outbounds.compactMap { $0["protocol"] as? String }, ["vless", "vmess", "trojan", "shadowsocks", "socks"])
        let settings = try XCTUnwrap(outbounds[0]["settings"] as? [String: Any])
        XCTAssertEqual(settings["id"] as? String, uuid)
        XCTAssertEqual(settings["flow"] as? String, "xtls-rprx-vision")
        let stream = try XCTUnwrap(outbounds[0]["streamSettings"] as? [String: Any])
        XCTAssertEqual(stream["network"] as? String, "xhttp")
        XCTAssertEqual((stream["realitySettings"] as? [String: String])?["publicKey"], "fixture")
        XCTAssertEqual((stream["realitySettings"] as? [String: String])?["serverName"], "tls.example.org")
        XCTAssertEqual((stream["xhttpSettings"] as? [String: String])?["path"], "/connect")
        let vmessStream = try XCTUnwrap(outbounds[1]["streamSettings"] as? [String: Any])
        XCTAssertEqual((vmessStream["grpcSettings"] as? [String: Any])?["serviceName"] as? String, "edge")
        XCTAssertEqual((outbounds[2]["settings"] as? [String: Any])?["password"] as? String, "pass:word")
        XCTAssertEqual((outbounds[3]["settings"] as? [String: Any])?["method"] as? String, "aes-128-gcm")
        XCTAssertEqual((outbounds[3]["settings"] as? [String: Any])?["password"] as? String, "example:password")
        XCTAssertEqual((outbounds[4]["settings"] as? [String: Any])?["user"] as? String, "login")
    }

    func testXrayRoutesPrivateTrafficThenCustomRulesFeedAndFallback() throws {
        let profile = ProxyProfile(name: "Manual", host: "proxy.example.org", port: 443)
        let feed = SubscriptionFeed(name: "Feed", rules: [.init(type: .domainKeyword, value: "feed", action: .direct)],
                                    defaultAction: .reject)
        var config = AppConfig(engine: .xray, profiles: [profile], customRules: rules)
        func compile() throws -> (routes: [[String: Any]], outbounds: [[String: Any]]) {
            let json = try jsonObject(XrayConfigCompiler.compile(config: config, feed: feed, httpPort: 6001, socksPort: 6002))
            let inbounds = try XCTUnwrap(json["inbounds"] as? [[String: Any]])
            let policy = try XCTUnwrap(json["policy"] as? [String: [String: Bool]])
            XCTAssertNotNil(json["stats"] as? [String: Any])
            XCTAssertEqual(policy["system"], ["statsInboundUplink": true, "statsInboundDownlink": true])
            XCTAssertEqual(inbounds.compactMap { $0["tag"] as? String }, ["http", "socks"])
            XCTAssertEqual(inbounds.compactMap { $0["port"] as? Int }, [6001, 6002])
            XCTAssertEqual(inbounds.compactMap { $0["listen"] as? String }, ["127.0.0.1", "127.0.0.1"])
            let routing = try XCTUnwrap(json["routing"] as? [String: Any])
            return (try XCTUnwrap(routing["rules"] as? [[String: Any]]), try XCTUnwrap(json["outbounds"] as? [[String: Any]]))
        }
        let rule = try compile()
        XCTAssertEqual(rule.routes.compactMap { $0["outboundTag"] as? String }, ["direct", "direct", "proxy", "reject", "reject", "direct", "reject"])
        XCTAssertEqual(rule.routes[0]["domain"] as? [String], ["domain:localhost", "domain:local"])
        XCTAssertTrue((rule.routes[1]["ip"] as? [String])?.contains("192.168.0.0/16") == true)
        XCTAssertEqual(rule.routes[2]["domain"] as? [String], ["domain:custom.example.org"])
        XCTAssertEqual(rule.routes[3]["domain"] as? [String], ["full:exact.example.org"])
        XCTAssertEqual(rule.routes[4]["ip"] as? [String], ["2001:db8::/32"])
        XCTAssertEqual(rule.routes[5]["domain"] as? [String], ["keyword:feed"])
        XCTAssertEqual(rule.outbounds.compactMap { $0["protocol"] as? String }, ["freedom", "http", "blackhole"])

        config.ruleFallback = .proxy
        XCTAssertEqual(try compile().routes.last?["outboundTag"] as? String, "proxy")
        config.mode = .global
        XCTAssertEqual(try compile().routes.compactMap { $0["outboundTag"] as? String }, ["direct", "direct", "proxy"])
        config.mode = .direct
        config.profiles = []
        XCTAssertEqual(try compile().routes.compactMap { $0["outboundTag"] as? String }, ["direct", "direct"])
        XCTAssertEqual(try compile().outbounds.compactMap { $0["protocol"] as? String }, ["freedom"])
    }

    func testBackupPreservesAllFourEngines() throws {
        for engine in ProxyEngine.allCases {
            let backup = ConfigBackup(config: AppConfig(engine: engine, mode: .global, xrayGroups: ["Main": "Tokyo"]))
            let data = try backup.encoded()
            let wire = try XCTUnwrap(try jsonObject(data)["data"] as? [String: Any])
            XCTAssertEqual(wire["engine"] as? String, engine.rawValue)
            var restored = AppConfig()
            try ConfigBackup.decode(data).restore(into: &restored)
            XCTAssertEqual(restored.engine, engine)
            XCTAssertEqual(restored.mode, .global)
            XCTAssertEqual(restored.xrayGroups, ["Main": "Tokyo"])
            XCTAssertEqual(ConfigBackup(config: restored).data.engine, engine.rawValue)
        }
    }

    func testShortLibboxPathCountsBytesAndUsesTemporaryDirectory() throws {
        let short = URL(fileURLWithPath: "/private/var/containers/core", isDirectory: true)
        XCTAssertEqual(try LibboxBridge.commandSocketBasePath(directory: short), "/var/containers/core")
        let long = URL(fileURLWithPath: "/private/var/" + String(repeating: "美", count: 31), isDirectory: true)
        let temporary = URL(fileURLWithPath: "/private/var/tmp", isDirectory: true)
        let selected = try LibboxBridge.commandSocketBasePath(directory: long, temporaryDirectory: temporary)
        XCTAssertEqual(selected, "/var/tmp")
        XCTAssertLessThan((selected as NSString).appendingPathComponent("command.sock").utf8.count, 100)
        let exact = URL(fileURLWithPath: "/" + String(repeating: "a", count: 85), isDirectory: true)
        XCTAssertEqual(try LibboxBridge.commandSocketBasePath(directory: exact, temporaryDirectory: temporary), exact.path)
        let oneMore = exact.appendingPathExtension("a")
        XCTAssertEqual(try LibboxBridge.commandSocketBasePath(directory: oneMore, temporaryDirectory: temporary), selected)
    }

    func testLiveDelayUsesTheCompiledTagForEachNodeID() throws {
        let first = ProxyProfile(id: "one", name: "美西 / HTTPS", host: "one.example.org", port: 443)
        let second = ProxyProfile(id: "two", name: first.name, host: "two.example.org", port: 443)
        let config = AppConfig(active: second.id, profiles: [first, second])
        let mihomo = try MihomoConfigCompiler.compileWithProxyTags(config: config)
        let yaml = try XCTUnwrap(compose(yaml: String(decoding: mihomo.configuration, as: UTF8.self)))
        let mihomoNames = try XCTUnwrap(yaml["proxies"]?.array().compactMap { $0["name"]?.string })
        XCTAssertEqual(mihomo.proxyTags[first.id], mihomoNames[0])
        XCTAssertEqual(mihomo.proxyTags[second.id], mihomoNames[1])
        XCTAssertNotEqual(mihomo.proxyTags[first.id], mihomo.proxyTags[second.id])

        let singbox = try SingboxConfigCompiler.compileWithProxyTags(config: config)
        let root = try jsonObject(singbox.configuration)
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        XCTAssertEqual(singbox.proxyTags[first.id], outbounds[0]["tag"] as? String)
        XCTAssertEqual(singbox.proxyTags[second.id], outbounds[1]["tag"] as? String)
        XCTAssertNotEqual(singbox.proxyTags[first.id], singbox.proxyTags[second.id])
    }

    func testDelayIPCRoundTripAndValidation() throws {
        let request = TunnelIPC.Request(command: .testDelay, nodeName: "AnyTLS",
                                        testURL: "https://example.org/generate_204", timeoutMS: 3_000)
        XCTAssertEqual(try TunnelIPC.Request.decode(request.encoded()), request)
        let response = TunnelIPC.Response(id: request.id, delayMS: 42)
        XCTAssertEqual(try TunnelIPC.Response.decode(response.encoded()), response)
        XCTAssertThrowsError(try TunnelIPC.Request(command: .testDelay, testURL: "https://example.org", timeoutMS: 3_000).encoded())
        XCTAssertThrowsError(try TunnelIPC.Request(command: .testDelay, nodeID: "id", testURL: "file:///tmp/test",
                                                   timeoutMS: 3_000).encoded())
        XCTAssertThrowsError(try TunnelIPC.Request(command: .testDelay, nodeID: "id", testURL: "https://example.org",
                                                   timeoutMS: 0).encoded())
    }
}
