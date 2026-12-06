import Foundation
import XCTest
@testable import FlyxMeshKit

final class ParserTests: XCTestCase {
    func testFLYXMetadataPrecedenceAndNodeFields() throws {
        let result = try FLYXSubscriptionParser.parse(Data("""
        {
          "version":1, "name":"Flyx", "nodes":[{"name":"Helsinki","host":"NODE.Example.com.","port":443,
            "sni":"TLS.example.com","upstream_ip":"2001:db8::5","username":"client","password":"fixture",
            "line_type":"relay","insecure":true}],
          "subscription":{"upload_bytes":10,"notices":["first"]}, "notices":["second"],
          "rules":["DOMAIN-SUFFIX,*.Example.org,PROXY",{"type":"ip","value":"203.0.113.8","action":"reject"},"MATCH,DIRECT"]
        }
        """.utf8), headers: [
            "subscription-userinfo": "upload=99; Download=21; total=73; expire=-1; expire=10000; upload=no",
            "Profile-Update-Interval": "6.5"
        ])
        XCTAssertEqual(result.name, "Flyx")
        XCTAssertEqual(result.profiles.first?.host, "node.example.com")
        XCTAssertEqual(result.profiles.first?.sni, "tls.example.com")
        XCTAssertEqual(result.profiles.first?.upstreamIP, "2001:db8::5")
        XCTAssertEqual(result.profiles.first?.lineType, "relay")
        XCTAssertEqual(result.profiles.first?.insecure, true)
        XCTAssertEqual(result.meta, SubscriptionMeta(uploadBytes: 10, downloadBytes: 21, totalBytes: 73, expireTime: 10000,
                                                      updateIntervalHours: 6.5, notices: ["first", "second"]))
        XCTAssertEqual(result.rules.map(\.value), ["example.org", "203.0.113.8/32"])
        XCTAssertEqual(result.defaultAction, .direct)
        XCTAssertThrowsError(try FLYXSubscriptionParser.parse(Data(#"{"version":2,"nodes":[]}"#.utf8)))
        XCTAssertEqual(try FLYXSubscriptionParser.parse(Data(#"{"profiles":[]}"#.utf8)).profiles, [])
    }

    func testSingboxValidationAndCompilerPreserveCoreRules() throws {
        let raw = Data("""
        {
          "outbounds":[{"type":"selector","tag":"Nodes","outbounds":["Tokyo","Oslo"]},
                       {"type":"http","tag":"Tokyo","server":"example.com","server_port":443,
                         "tls":{"enabled":true,"server_name":"edge.example.com"}},
                       {"type":"socks","tag":"Oslo","server":"example.net","server_port":1080},
                       {"type":"direct","tag":"native-direct"}],
          "route":{"final":"Nodes","rules":[{"domain":["private.example.net"],"outbound":"native-direct"},
                   {"domain":["compound.example.net"],"port":443,"outbound":"Nodes"}],
                   "rule_set":[{"tag":"remote","type":"remote","format":"source","url":"https://example.org/rules.json"},
                               {"tag":"inline","type":"inline","rules":[{"domain_suffix":["example.org"]}]}]},
          "inbounds":[{"type":"tun","tag":"ignore"}],
          "experimental":{"cache_file":{"enabled":true,"path":"ignore"}}
        }
        """.utf8)
        let parsed = try SingboxParser.parse(raw)
        XCTAssertEqual(parsed.profiles.map(\.protocolName), ["https", "socks5"])
        XCTAssertEqual(parsed.groups.first?.members, ["Tokyo", "Oslo"])
        XCTAssertEqual(parsed.rules.map(\.action), [.direct])
        XCTAssertEqual(parsed.defaultAction, .proxy)

        let custom = CustomRule(type: .domainSuffix, value: "*.example.net", action: .reject)
        let config = AppConfig(engine: .singbox, mode: .rule, active: parsed.profiles[1].id, selectedGroup: "Nodes",
                               profiles: parsed.profiles, customRules: [custom], ruleFallback: .direct)
        let result = try SingboxConfigCompiler.compile(config: config, singboxJSON: raw, controllerPort: 5000, secret: "fixture")
        try SingboxParser.validate(result)
        let root = try jsonObject(result)
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        XCTAssertEqual(outbounds[0]["default"] as? String, "Oslo")
        let inbounds = try XCTUnwrap(root["inbounds"] as? [[String: Any]])
        XCTAssertEqual(inbounds.count, 1)
        XCTAssertEqual(inbounds[0]["type"] as? String, "tun")
        XCTAssertEqual((inbounds[0]["address"] as? [String])?.first, "172.19.0.1/30")
        let experimental = try XCTUnwrap(root["experimental"] as? [String: Any])
        let controller = try XCTUnwrap(experimental["clash_api"] as? [String: String])
        XCTAssertEqual(controller["external_controller"], "127.0.0.1:5000")
        XCTAssertEqual(controller["secret"], "fixture")
        XCTAssertNil(experimental["cache_file"])
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        XCTAssertEqual(route["final"] as? String, "flyxmesh-direct")
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let lanIndex = try XCTUnwrap(rules.firstIndex { $0["ip_is_private"] as? Bool == true })
        let customIndex = try XCTUnwrap(rules.firstIndex { $0["action"] as? String == "reject" })
        let feedIndex = try XCTUnwrap(rules.firstIndex { $0["outbound"] as? String == "native-direct" })
        XCTAssertLessThan(lanIndex, customIndex)
        XCTAssertLessThan(customIndex, feedIndex)
        XCTAssertTrue(rules.contains { $0["port"] as? Int == 443 })
    }

    func testCompilerRejectsPolicyGroupCycles() throws {
        let feed = SubscriptionFeed(name: "fixture", groups: [
            PolicyGroup(name: "First", type: .selector, members: ["Second"]),
            PolicyGroup(name: "Second", type: .selector, members: ["First"])
        ])
        XCTAssertThrowsError(try SingboxConfigCompiler.compile(config: AppConfig(), feed: feed))
    }

    func testSingboxRejectsFileReferencesAndMalformedTags() throws {
        let suspicious = [
            #"{"outbounds":[{"tag":"d","type":"direct","tls":{"key_path":"/tmp/secret"}}]}"#,
            #"{"outbounds":[{"tag":"d","type":"direct","tls":{"certificate_provider":"test"}}]}"#,
            #"{"outbounds":[{"tag":"d","type":"direct"}],"route":{"rule_set":[{"tag":"disk","type":"local","path":"test"}]}}"#,
            #"{"outbounds":[{"tag":"d","type":"direct"}],"route":{"rule_set":[{"tag":"disk","type":"remote","url":"file:///tmp/a"}]}}"#,
            #"{"outbounds":[{"tag":"d","type":"direct"}],"dns":{"servers":[{"type":"hosts","path":"/etc/hosts"}]}}"#,
            #"{"outbounds":[{"tag":"same","type":"direct"},{"tag":"same","type":"direct"}]}"#
        ]
        for json in suspicious {
            XCTAssertThrowsError(try SingboxParser.validate(Data(json.utf8)))
        }
        try SingboxParser.validate(Data(#"{"outbounds":[{"tag":"ws","type":"vless","transport":{"type":"ws","path":"/ws"}}]}"#.utf8))
    }

    func testClashBlockFlowMapsAndNestedTransport() throws {
        let subscription = try ClashYAMLParser.parse("""
        # mixed block and flow yaml
        name: 'Flyx #1'
        dns:
          irrelevant: |-
            ignored contents
        proxies:
        - {name: "Oslo, #1", type: http, server: oslo.example.org, port: 443, tls: true, username: "123",
           password: 'it''s #a secret', sni: oslo-tls.example.org} # trailing
        - name: Tokyo
          type: vless
          server: tokyo.example.org
          port: '443'
          uuid: 0b6e4c38-8f0e-4a3e-9d2d-7a1c2b3c4d5e
          network: ws
          tls: true
          ws-opts:
            path: "/socket?ed=123"
            headers: {Host: ws.example.org}
        proxy-groups:
          - {name: Main, type: select, proxies: ["Oslo, #1", Tokyo, DIRECT]}
          - name: Fast
            type: url-test
            proxies:
              - Tokyo
            interval: 300
            url: "https://www.gstatic.com/generate_204"
        rules:
        - DOMAIN-SUFFIX,example.org,Main
        - 'IP-CIDR6,2001:db8::/32,DIRECT,no-resolve'
        - MATCH,Main
        """)
        XCTAssertEqual(subscription.name, "Flyx #1")
        XCTAssertEqual(subscription.profiles.map(\.name), ["Oslo, #1", "Tokyo"])
        XCTAssertEqual(subscription.profiles.first?.password, "it's #a secret")
        XCTAssertEqual(subscription.groups[0].members, ["Oslo, #1", "Tokyo", "DIRECT"])
        XCTAssertEqual(subscription.groups[1].type, .urltest)
        XCTAssertEqual(subscription.rules.map(\.action), [.proxy, .direct])
        XCTAssertEqual(subscription.defaultTarget, "Main")
        let tokyo = try XCTUnwrap(subscription.profiles.last)
        let socket = try jsonObject(SingboxConfigCompiler.outboundJSON(for: tokyo))
        let transport = try XCTUnwrap(socket["transport"] as? [String: Any])
        XCTAssertEqual(transport["path"] as? String, "/socket")
        XCTAssertEqual(transport["max_early_data"] as? Int, 123)

        let imported = try SubscriptionService().importOffline(Data("""
        proxies: [{name: Test, type: socks5, server: example.org, port: 1080}]
        proxy-groups: [{name: Main, type: select, proxies: [Test, DIRECT]}]
        rules: ["DOMAIN,example.org,Main", "MATCH,DIRECT"]
        """.utf8))
        var config = AppConfig()
        imported.apply(to: &config)
        config.activeFeedID = imported.feed.id
        config.selectedGroup = "Main"
        let compiled = try SingboxConfigCompiler.compile(config: config)
        let root = try jsonObject(compiled)
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        XCTAssertEqual(outbounds.first { $0["tag"] as? String == "Main" }?["outbounds"] as? [String], ["Test", "flyxmesh-direct"])
    }

    func testShareURIsAndSynthesizedOutbounds() throws {
        let uuid = "0b6e4c38-8f0e-4a3e-9d2d-7a1c2b3c4d5e"
        let vmess = Data("""
        {"add":"vmess.example.org","port":"443","id":"\(uuid)","ps":"VMess","tls":"tls",
         "sni":"vmess-tls.example.org","net":"grpc","path":"service"}
        """.utf8).base64EncodedString()
        let sip002 = Data("aes-128-gcm:abc:def".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let legacy = Data("aes-256-gcm:legacy@ss2.example.org:8888".utf8).base64EncodedString()
        let entries = [
            "https://alice:pw@https.example.org:443?sni=edge.example.org&insecure=1#TLS%20Proxy",
            "http://http.example.org#HTTP",
            "socks5://socks.example.org:1080#SOCKS",
            "vless://\(uuid)@vless.example.org:443?security=tls&type=ws&host=ws.example.org&path=%2Fedge#VLESS",
            "vmess://\(vmess)",
            "trojan://trojan%40pw@trojan.example.org?sni=front.example.org#Trojan",
            "ss://\(sip002)@ss.example.org:7777/?plugin=v2ray-plugin%3Btls%3Bhost%3Dss.example.org#SS",
            "ss://\(legacy)#Legacy",
            "hy2://hy2pass@hy2.example.org?sni=hy2.example.org&obfs=salamander&obfs-password=fixture#HY2",
            "hysteria2://pass@another.example.org:4443#Hysteria"
        ]
        let text = Data(entries.joined(separator: "\n").utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let parsed = try ShareURIParser.parseSubscription(text)
        XCTAssertEqual(parsed.profiles.map(\.rawURI), entries.map(Optional.some))
        XCTAssertEqual(parsed.profiles.map(\.name), ["TLS Proxy", "HTTP", "SOCKS", "VLESS", "VMess", "Trojan", "SS", "Legacy", "HY2", "Hysteria"])
        let out = try parsed.profiles.map { try jsonObject(SingboxConfigCompiler.outboundJSON(for: $0)) }
        XCTAssertEqual(out.compactMap { $0["type"] as? String },
                       ["http", "http", "socks", "vless", "vmess", "trojan", "shadowsocks", "shadowsocks", "hysteria2", "hysteria2"])
        XCTAssertEqual(out[5]["password"] as? String, "trojan@pw")
        XCTAssertEqual(out[6]["password"] as? String, "abc:def")
        XCTAssertEqual(out[6]["plugin"] as? String, "v2ray-plugin")
        XCTAssertEqual((out[0]["tls"] as? [String: Any])?["insecure"] as? Bool, true)
        XCTAssertEqual((out[4]["transport"] as? [String: Any])?["service_name"] as? String, "service")
        XCTAssertEqual(SiteTarget.presets.count, 9)
        try SingboxParser.validate(SingboxConfigCompiler.compile(config: AppConfig(profiles: parsed.profiles)))
    }

    func testClashDynamicPolicyGroupsIncludeAllFilterAndExclude() throws {
        let yaml = """
        proxies:
          - {name: "日常-香港 0.5倍率", type: anytls, server: hk.example.com, port: 12001, password: pw}
          - {name: "日常-狮城 0.5倍率", type: anytls, server: sg.example.com, port: 12002, password: pw}
          - {name: "AI-美国 1.0倍率", type: vless, server: us.example.com, port: 443, uuid: 11111111-1111-1111-1111-111111111111, tls: true}
          - {name: "测试-HTTP", type: http, server: http.example.com, port: 8080}
        proxy-groups:
          - name: 代理
            type: select
            include-all: true
            exclude-type: http
          - name: AI 机场
            type: select
            include-all-proxies: true
            filter: "(?i)ai|美国"
          - name: 日常分流
            type: select
            proxies:
              - DIRECT
            include-all: true
            filter: "日常"
            exclude-filter: "狮城"
        rules:
          - MATCH,代理
        """
        let parsed = try ClashYAMLParser.parse(yaml)
        let byName = Dictionary(uniqueKeysWithValues: parsed.groups.map { ($0.name, $0.members) })
        XCTAssertEqual(byName["代理"], ["日常-香港 0.5倍率", "日常-狮城 0.5倍率", "AI-美国 1.0倍率"])
        XCTAssertEqual(byName["AI 机场"], ["AI-美国 1.0倍率"])
        XCTAssertEqual(byName["日常分流"], ["DIRECT", "日常-香港 0.5倍率"])

        let feed = SubscriptionFeed(id: "clashfeed", name: "日常 + AI 分流", kind: "clash",
                                    groups: parsed.groups, clashGroups: parsed.groups)
        var config = AppConfig(engine: .mihomo, mode: .rule, activeFeedID: feed.id,
                               selectedGroup: "代理", groupSelections: ["代理": "日常-狮城 0.5倍率"],
                               profiles: parsed.profiles, feeds: [feed])
        config.profiles = config.profiles.map { var p = $0; p.feed = feed.id; return p }
        let compiled = try MihomoConfigCompiler.compile(config: config, clashYAML: Data(yaml.utf8),
                                                        feed: feed, controllerPort: 9091, secret: "test")
        let reparsed = try ClashYAMLParser.parse(compiled)
        XCTAssertEqual(reparsed.groups.first(where: { $0.name == "代理" })?.members.first, "日常-狮城 0.5倍率")
    }
}
