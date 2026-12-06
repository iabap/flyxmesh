import Foundation

public enum ClashYAMLParser {
    public static func parse(_ data: Data) throws -> ParsedSubscription {
        guard data.count <= 8 << 20, let text = String(data: data, encoding: .utf8) else {
            throw FlyxMeshError.invalid("Expected a UTF-8 Clash subscription below 8 MiB")
        }
        return try parse(text)
    }

    public static func parse(_ text: String) throws -> ParsedSubscription {
        guard text.utf8.count <= 8 << 20 else { throw FlyxMeshError.invalid("Clash subscription exceeds 8 MiB") }
        var yaml = try ClashYAMLReader(text)
        let root = try yaml.read()
        let proxies = root["proxies"] as? [[String: Any]] ?? []
        let groups = try (root["proxy-groups"] as? [[String: Any]] ?? []).map(parseGroup)
        guard !proxies.isEmpty || !groups.isEmpty else {
            throw FlyxMeshError.invalid("Clash subscription has no proxies or policy groups")
        }
        let profiles = try proxies.compactMap(parseProxy)
        if !proxies.isEmpty, profiles.isEmpty {
            throw FlyxMeshError.invalid("Clash subscription contains no supported proxy protocols")
        }
        let names = profiles.map(\.name) + groups.map(\.name)
        guard Set(names).count == names.count else { throw FlyxMeshError.invalid("Duplicate Clash proxy or policy group name") }
        let (rules, final) = parseFeedRules(root["rules"] as? [Any] ?? [])
        return ParsedSubscription(name: root["name"] as? String ?? "", profiles: profiles, groups: groups,
                                  rules: rules, defaultAction: final.map(feedAction), defaultTarget: final)
    }

    private static func parseGroup(_ group: [String: Any]) throws -> PolicyGroup {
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
        return PolicyGroup(name: name, type: kind, current: group["current"] as? String ?? group["default"] as? String,
                           members: group["proxies"] as? [String] ?? [], testURL: group["url"] as? String,
                           interval: ShareURIParser.number(group["interval"]), tolerance: ShareURIParser.number(group["tolerance"]))
    }

    private static func parseProxy(_ proxy: [String: Any]) throws -> ProxyProfile? {
        guard let type = proxy["type"] as? String else { throw FlyxMeshError.invalid("Clash proxy requires a type") }
        guard ["http", "https", "socks5", "socks", "vless", "vmess", "trojan", "ss", "shadowsocks", "hysteria2", "hy2"]
            .contains(type) else { return nil }
        guard let host = proxy["server"] as? String, let port = ShareURIParser.number(proxy["port"]) else {
            throw FlyxMeshError.invalid("Clash proxy requires a server and port")
        }
        let sni = (proxy["servername"] ?? proxy["sni"]) as? String ?? ""
        let insecure = ShareURIParser.isTrue(proxy["skip-cert-verify"])
        let usesTLS = ["https", "trojan", "hysteria2", "hy2"].contains(type) || ShareURIParser.isTrue(proxy["tls"])
        let username = proxy["username"] as? String ?? ""
        let password = proxy["password"] as? String ?? ""
        var out: [String: Any] = [:]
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
        if ["ss", "trojan", "hysteria2"].contains(protocolName), password.isEmpty {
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

/// Reads the block mappings, sequences and flow collections used by Clash exports.
/// Other top-level sections are ignored, including provider and script definitions.
private struct ClashYAMLReader {
    private struct Line {
        let indent: Int
        let text: String
    }

    private static let keys = Set(["name", "proxies", "proxy-groups", "rules"])
    private var lines: [Line] = []
    private var index = 0

    init(_ input: String) throws {
        var flowLines: [String] = []
        var flowIndent = 0
        var flowDepth = 0
        var collectsSection = false
        let normalized = input.replacingOccurrences(of: "\r\n", with: "\n")
        for raw in normalized.components(separatedBy: .newlines) {
            let raw = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            let clean = YAMLFlow.withoutComment(raw)
            let text = clean.trimmed
            guard !text.isEmpty, text != "---", text != "..." else { continue }
            let indent = clean.prefix { $0 == " " }.count
            if flowDepth > 0 {
                flowDepth += YAMLFlow.collectionDepth(text)
                flowLines.append(text)
                if flowDepth <= 0 {
                    guard flowDepth == 0 else { throw FlyxMeshError.invalid("Invalid Clash flow collection") }
                    append(indent: flowIndent, text: flowLines.joined(separator: " "))
                    flowLines.removeAll(keepingCapacity: true)
                }
                continue
            }
            if indent == 0, !Self.isListItem(text) {
                collectsSection = YAMLFlow.pair(text).map { Self.keys.contains(YAMLFlow.scalar($0.0) as? String ?? "") } ?? false
            }
            guard collectsSection else { continue }
            if clean.dropFirst(indent).first == "\t" {
                throw FlyxMeshError.invalid("Tabs cannot indent Clash YAML")
            }
            flowDepth = YAMLFlow.collectionDepth(text)
            if flowDepth > 0 {
                flowIndent = indent
                flowLines.append(text)
            } else {
                append(indent: indent, text: text)
            }
        }
        guard flowLines.isEmpty else { throw FlyxMeshError.invalid("Unterminated Clash flow collection") }
    }

    mutating func read() throws -> [String: Any] {
        guard let first = lines.first, let mapping = try node(indent: first.indent, depth: 0) as? [String: Any],
              index == lines.count else {
            throw FlyxMeshError.invalid("Invalid Clash YAML")
        }
        return mapping
    }

    private static func isListItem(_ text: String) -> Bool { text == "-" || text.hasPrefix("- ") }

    private mutating func append(indent: Int, text: String) {
        if Self.isListItem(text), YAMLFlow.pair(String(text.dropFirst()).trimmed) != nil {
            let afterDash = text.dropFirst()
            let spaces = afterDash.prefix(while: { $0 == " " }).count
            lines.append(Line(indent: indent, text: "-"))
            lines.append(Line(indent: indent + 1 + spaces, text: String(afterDash).trimmed))
        } else {
            lines.append(Line(indent: indent, text: text))
        }
    }

    private mutating func node(indent: Int, depth: Int) throws -> Any {
        guard depth < 32 else { throw FlyxMeshError.invalid("Clash YAML is nested too deeply") }
        if Self.isListItem(lines[index].text) {
            var result: [Any] = []
            while index < lines.count, lines[index].indent == indent, Self.isListItem(lines[index].text) {
                let text = String(lines[index].text.dropFirst()).trimmed
                index += 1
                if text.isEmpty, index < lines.count, lines[index].indent > indent {
                    let nestedIndent = lines[index].indent
                    result.append(try node(indent: nestedIndent, depth: depth + 1))
                } else {
                    result.append(try YAMLFlow.value(text, depth: depth))
                }
            }
            return result
        }
        var mapping: [String: Any] = [:]
        while index < lines.count, lines[index].indent == indent, !Self.isListItem(lines[index].text) {
            guard let (rawKey, text) = YAMLFlow.pair(lines[index].text),
                  let key = YAMLFlow.scalar(rawKey) as? String else {
                throw FlyxMeshError.invalid("Invalid Clash YAML mapping")
            }
            index += 1
            if text.isEmpty, index < lines.count,
               lines[index].indent > indent || lines[index].indent == indent && Self.isListItem(lines[index].text) {
                let nestedIndent = lines[index].indent
                mapping[key] = try node(indent: nestedIndent, depth: depth + 1)
            } else {
                mapping[key] = try YAMLFlow.value(text, depth: depth)
            }
        }
        return mapping
    }
}

private enum YAMLFlow {
    static func withoutComment(_ line: String) -> String {
        let end = scan(line) { chars, i, _ in
            chars[i] == "#" && (i == 0 || chars[i - 1].isWhitespace)
        }.index
        return end.map { String(Array(line).prefix($0)) } ?? line
    }

    static func collectionDepth(_ text: String) -> Int {
        scan(text) { _, _, _ in false }.depth
    }

    static func pair(_ text: String, flow: Bool = false) -> (String, String)? {
        guard let index = scan(text, { chars, i, depth in
            depth == 0 && chars[i] == ":" && (i + 1 == chars.count || chars[i + 1].isWhitespace ||
                flow && (chars[i + 1] == "{" || chars[i + 1] == "[" || chars[i + 1] == "'" || chars[i + 1] == "\"" ||
                         i > 0 && (chars[i - 1] == "'" || chars[i - 1] == "\"")))
        }).index else { return nil }
        let chars = Array(text)
        return (String(chars[..<index]).trimmed, String(chars[(index + 1)...]).trimmed)
    }

    static func value(_ text: String, depth: Int) throws -> Any {
        guard depth < 32 else { throw FlyxMeshError.invalid("Clash flow collection is nested too deeply") }
        guard let start = text.first, start == "{" || start == "[" else { return scalar(text) }
        guard text.last == (start == "{" ? "}" : "]") else { throw FlyxMeshError.invalid("Invalid Clash flow collection") }
        let contents = String(text.dropFirst().dropLast()).trimmed
        var fields: [String] = []
        // Collect all delimiters in one scan, including nested or quoted values.
        let chars = Array(contents)
        var startIndex = 0
        _ = scan(contents) { _, i, level in
            if level == 0, chars[i] == "," {
                fields.append(String(chars[startIndex..<i]).trimmed)
                startIndex = i + 1
            }
            return false
        }
        let remaining = String(chars[startIndex...]).trimmed
        if !remaining.isEmpty { fields.append(remaining) }
        if start == "[" { return try fields.map { try value($0, depth: depth + 1) } }
        var object: [String: Any] = [:]
        for field in fields {
            guard let (key, text) = pair(field, flow: true), let name = scalar(key) as? String else {
                throw FlyxMeshError.invalid("Invalid Clash flow mapping")
            }
            object[name] = try value(text, depth: depth + 1)
        }
        return object
    }

    static func scalar(_ input: String) -> Any {
        let text = input.trimmed
        if text.count >= 2, text.first == "'", text.last == "'" {
            return text.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
        }
        if text.count >= 2, text.first == "\"", text.last == "\"" {
            if let value = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed) as? String {
                return value
            }
            return String(text.dropFirst().dropLast())
        }
        if text.lowercased() == "true" { return true }
        if text.lowercased() == "false" { return false }
        if text == "~" || text.lowercased() == "null" { return NSNull() }
        // Keep unquoted scalars as strings so numeric proxy names and passwords survive.
        return text
    }

    private static func scan(_ text: String, _ visit: ([Character], Int, Int) -> Bool) -> (index: Int?, depth: Int) {
        let chars = Array(text)
        var quote: Character?
        var depth = 0
        var skip = false
        for (i, char) in chars.enumerated() {
            if skip {
                skip = false
                continue
            }
            if let current = quote {
                if current == "\"", char == "\\" {
                    skip = true
                } else if current == char {
                    if current == "'", i + 1 < chars.count, chars[i + 1] == "'" { skip = true }
                    else { quote = nil }
                }
                continue
            }
            if visit(chars, i, depth) { return (i, depth) }
            let startsToken = i == 0 || chars[i - 1].isWhitespace || "[{,:".contains(chars[i - 1])
            if startsToken && (char == "'" || char == "\"") {
                quote = char
            } else if char == "[" || char == "{" {
                depth += 1
            } else if char == "]" || char == "}" {
                depth -= 1
            }
        }
        return (nil, depth)
    }
}
