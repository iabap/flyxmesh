import Foundation
import Yams

public enum ClashYAMLParser {
    public static func parse(_ data: Data) throws -> ParsedSubscription {
        guard data.count <= 8 << 20, let text = String(data: data, encoding: .utf8) else {
            throw FlyxMeshError.invalid("Expected a UTF-8 Clash subscription below 8 MiB")
        }
        return try parse(text)
    }

    public static func parse(_ text: String) throws -> ParsedSubscription {
        guard text.utf8.count <= 8 << 20 else { throw FlyxMeshError.invalid("Clash subscription exceeds 8 MiB") }
        let root = try configuration(text)
        let proxies = root["proxies"]?.array() ?? []
        var proxyDescriptors: [(name: String, rawType: String, protocolName: String)] = []
        let profiles = try proxies.map { proxy -> ProxyProfile in
            let fields = project(proxy) as? [String: Any] ?? [:]
            let rawType = (fields["type"] as? String ?? "").lowercased()
            let profile: ProxyProfile
            if let converted = try? parseProxy(fields) {
                profile = converted
            } else {
                guard let kind = fields["type"] as? String, let name = fields["name"] as? String,
                      let host = fields["server"] as? String, let port = ShareURIParser.number(fields["port"]) else {
                    throw FlyxMeshError.invalid("Clash proxy requires a name, protocol, server and port")
                }
                profile = try ProxyProfile(id: stableID(try serialize(node: proxy)), name: name, host: host, port: port,
                                           source: "clash", protocolName: kind).normalized()
            }
            proxyDescriptors.append((profile.name, rawType, profile.protocolName.lowercased()))
            return profile
        }
        let groups = try (root["proxy-groups"]?.array() ?? []).map {
            try parseGroup(project($0) as? [String: Any] ?? [:], proxies: proxyDescriptors)
        }
        let names = profiles.map(\.name) + groups.map(\.name)
        guard Set(names).count == names.count else { throw FlyxMeshError.invalid("Duplicate Clash proxy or policy group name") }
        let (rules, final) = parseFeedRules(root["rules"]?.array().compactMap(\.string) ?? [])
        return ParsedSubscription(name: root["name"]?.string ?? "", profiles: profiles, groups: groups,
                                  rules: rules, defaultAction: final.map(feedAction), defaultTarget: final)
    }

    static let runtimeKeys = ["proxies", "proxy-groups", "proxy-providers", "rules", "rule-providers", "sub-rules",
                              "hosts", "ipv6", "unified-delay", "tcp-concurrent", "geodata-mode", "geodata-loader",
                              "geosite-matcher", "find-process-mode", "global-client-fingerprint", "sniffer"]

    static func configuration(_ text: String) throws -> Node {
        guard text.utf8.count <= 8 << 20, let input = try? compose(yaml: text), input.mapping != nil,
              runtimeKeys.prefix(5).contains(where: { input[$0] != nil }) else {
            throw FlyxMeshError.invalid("Expected a Clash configuration with proxies, groups, providers or rules")
        }
        var budget = 250_000
        var root: Node = [:]
        for key in ["name"] + runtimeKeys {
            if let node = input[key] { root[key] = try expanded(node, depth: 0, budget: &budget) }
        }
        return root
    }

    // Resolve merges before editing provider fields and bound the expansion of YAML aliases.
    private static func expanded(_ node: Node, depth: Int, budget: inout Int) throws -> Node {
        budget -= 1
        guard depth < 64, budget >= 0 else { throw FlyxMeshError.invalid("Clash YAML is too complex") }
        switch node {
        case .mapping(let mapping):
            var fields: [Node: Node] = [:]
            for (key, value) in mapping where key.tag == Tag(.merge) {
                let sources = value.sequence.map(Array.init) ?? [value]
                for source in sources.reversed() {
                    let merged = try expanded(source, depth: depth + 1, budget: &budget)
                    guard let members = merged.mapping else { throw FlyxMeshError.invalid("Invalid Clash YAML merge") }
                    for (key, value) in members { fields[key] = value }
                }
            }
            var keys = Set<Node>()
            for (key, value) in mapping where key.tag != Tag(.merge) {
                guard key.scalar != nil, keys.insert(key).inserted else {
                    throw FlyxMeshError.invalid("Invalid or duplicate Clash YAML key")
                }
                fields[key] = try expanded(value, depth: depth + 1, budget: &budget)
            }
            return .mapping(.init(fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }))
        case .sequence(let values):
            return .sequence(.init(try values.map { try expanded($0, depth: depth + 1, budget: &budget) }))
        case .scalar(let scalar):
            return .scalar(.init(scalar.string, scalar.tag, scalar.style))
        case .alias:
            throw FlyxMeshError.invalid("Unresolved Clash YAML alias")
        }
    }

    static func groupFields(_ node: Node) -> [String: Any] {
        project(node) as? [String: Any] ?? [:]
    }

    private static func project(_ node: Node) -> Any {
        switch node {
        case .mapping(let mapping):
            return mapping.reduce(into: [String: Any]()) { result, field in
                if let key = field.key.scalar?.string { result[key] = project(field.value) }
            }
        case .sequence(let sequence): return sequence.map(project)
        case .scalar(let scalar):
            if node.tag == Tag(.bool), let value = node.bool { return value }
            return scalar.string
        case .alias: return NSNull()
        }
    }

    private static func parseGroup(_ group: [String: Any],
                                   proxies: [(name: String, rawType: String, protocolName: String)]) throws -> PolicyGroup {
        guard let name = group["name"] as? String, !name.isEmpty else {
            throw FlyxMeshError.invalid("Clash policy group requires a name")
        }
        let kind: PolicyGroup.Kind
        switch group["type"] as? String {
        case "url-test", "urltest": kind = .urltest
        case "fallback": kind = .fallback
        case "direct": kind = .direct
        default: kind = .selector
        }
        let members = resolveGroupMembers(group, proxies: proxies)
        return PolicyGroup(name: name, type: kind, current: group["current"] as? String ?? group["default"] as? String,
                           members: members, testURL: group["url"] as? String,
                           interval: ShareURIParser.number(group["interval"]), tolerance: ShareURIParser.number(group["tolerance"]))
    }

    /// Expands static `proxies` plus Mihomo's `include-all` / `include-all-proxies` with `filter`,
    /// `exclude-filter`, and `exclude-type` so policy groups match what Mihomo resolves at runtime.
    static func resolveGroupMembers(_ group: [String: Any],
                                    proxies: [(name: String, rawType: String, protocolName: String)]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for name in group["proxies"] as? [String] ?? [] {
            if seen.insert(name).inserted { result.append(name) }
        }
        let includeAll = ShareURIParser.isTrue(group["include-all"]) || ShareURIParser.isTrue(group["include-all-proxies"])
        guard includeAll, !proxies.isEmpty else { return result }

        let includePatterns = filterRegexes(group["filter"] as? String)
        let excludePatterns = filterRegexes(group["exclude-filter"] as? String)
        let excludedTypes = Set((group["exclude-type"] as? String ?? "")
            .split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty })

        for proxy in proxies {
            if !excludedTypes.isEmpty, excludedTypes.contains(proxy.rawType) || excludedTypes.contains(proxy.protocolName) {
                continue
            }
            if !includePatterns.isEmpty, !matchesAny(proxy.name, regexes: includePatterns) {
                continue
            }
            if !excludePatterns.isEmpty, matchesAny(proxy.name, regexes: excludePatterns) {
                continue
            }
            if seen.insert(proxy.name).inserted {
                result.append(proxy.name)
            }
        }
        return result
    }

    private static func filterRegexes(_ raw: String?) -> [NSRegularExpression] {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        // Mihomo supports `(?i)` inline flags and backtick-separated filter expressions.
        let parts = raw.contains("`")
            ? raw.split(separator: "`").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            : [raw]
        return parts.compactMap { pattern in
            try? NSRegularExpression(pattern: pattern, options: [])
        }
    }

    private static func matchesAny(_ text: String, regexes: [NSRegularExpression]) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regexes.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    private static func parseProxy(_ proxy: [String: Any]) throws -> ProxyProfile? {
        guard let type = proxy["type"] as? String else { throw FlyxMeshError.invalid("Clash proxy requires a type") }
        guard ["http", "https", "socks5", "socks", "vless", "vmess", "trojan", "ss", "shadowsocks", "hysteria2", "hy2", "anytls"]
            .contains(type) else { return nil }
        guard let host = proxy["server"] as? String, let port = ShareURIParser.number(proxy["port"]) else {
            throw FlyxMeshError.invalid("Clash proxy requires a server and port")
        }
        let sni = (proxy["servername"] ?? proxy["sni"]) as? String ?? ""
        let insecure = ShareURIParser.isTrue(proxy["skip-cert-verify"])
        let usesTLS = ["https", "trojan", "hysteria2", "hy2", "anytls"].contains(type) || ShareURIParser.isTrue(proxy["tls"])
        let username = proxy["username"] as? String ?? ""
        let password = proxy["password"] as? String ?? ""
        var out: [String: Any] = [:]
        out["detour"] = proxy["dialer-proxy"] as? String
        let protocolName: String
        switch type {
        case "http", "https":
            out["type"] = "http"
            protocolName = usesTLS ? "https" : "http"
        case "socks5", "socks":
            out["type"] = "socks"
            out["version"] = "5"
            protocolName = "socks5"
        case "ss", "shadowsocks":
            out["type"] = "shadowsocks"
            out["method"] = proxy["cipher"]
            if let plugin = proxy["plugin"] as? String {
                out["plugin"] = plugin
                if let options = proxy["plugin-opts"] as? [String: Any] {
                    out["plugin_opts"] = options.keys.sorted().compactMap { key in
                        if let value = options[key] as? Bool { return value ? key : nil }
                        return options[key].map { "\(key)=\($0)" }
                    }.joined(separator: ";")
                }
            }
            protocolName = "ss"
        case "hy2", "hysteria2":
            out["type"] = "hysteria2"
            if let obfs = proxy["obfs"] as? String {
                out["obfs"] = ["type": obfs, "password": proxy["obfs-password"] as? String ?? ""]
            }
            if let ports = proxy["ports"] as? String {
                out["server_ports"] = ports.split(separator: ",").map { $0.replacingOccurrences(of: "-", with: ":") }
            }
            protocolName = "hysteria2"
        default:
            out["type"] = type
            protocolName = type
            if type == "vless" || type == "vmess" {
                guard let uuid = proxy["uuid"] as? String, UUID(uuidString: uuid) != nil else {
                    throw FlyxMeshError.invalid("Clash VMess and VLESS proxies require a UUID")
                }
                out["uuid"] = uuid
                if type == "vless" {
                    out["flow"] = proxy["flow"]
                    out["packet_encoding"] = proxy["packet-encoding"]
                } else {
                    out["security"] = proxy["cipher"] as? String ?? "auto"
                    out["alter_id"] = ShareURIParser.number(proxy["alterId"]) ?? 0
                }
            }
        }
        if !username.isEmpty { out["username"] = username }
        if !password.isEmpty { out["password"] = password }
        if ["ss", "trojan", "hysteria2", "anytls"].contains(protocolName), password.isEmpty {
            throw FlyxMeshError.invalid("Clash proxy requires a password")
        }
        let reality = proxy["reality-opts"] as? [String: Any]
        if usesTLS || reality != nil {
            var tls = ShareURIParser.tlsOptions(sni: sni, insecure: insecure, alpn: (proxy["alpn"] as? [String])?.joined(separator: ","),
                                                fingerprint: proxy["client-fingerprint"] as? String)
            if let reality {
                guard let key = reality["public-key"] as? String, !key.isEmpty else {
                    throw FlyxMeshError.invalid("Clash REALITY proxy requires a public key")
                }
                tls["reality"] = ["enabled": true, "public_key": key, "short_id": reality["short-id"] as? String ?? ""] as [String: Any]
                if tls["utls"] == nil { tls["utls"] = ["enabled": true, "fingerprint": "chrome"] as [String: Any] }
            }
            out["tls"] = tls
        }
        if let network = proxy["network"] as? String {
            let pathOptions = ((proxy[network + "-opts"] ?? proxy["http-opts"]) as? [String: Any]) ?? [:]
            let headers = pathOptions["headers"] as? [String: Any]
            let rawHost = pathOptions["host"] ?? headers?.first { $0.key.lowercased() == "host" }?.value
            let path = pathOptions["path"] as? String ?? (pathOptions["path"] as? [String])?.first
            let headerHost = rawHost as? String ?? (rawHost as? [String])?.joined(separator: ",")
            out["transport"] = try ShareURIParser.transportOptions(network, path: path, host: headerHost,
                                                                   service: pathOptions["grpc-service-name"] as? String)
        }
        return try ShareURIParser.makeProfile(name: proxy["name"] as? String, host: host, port: port, protocolName: protocolName,
                                              sni: sni, insecure: insecure, username: username, password: password,
                                              outbound: out, source: "clash")
    }
}
