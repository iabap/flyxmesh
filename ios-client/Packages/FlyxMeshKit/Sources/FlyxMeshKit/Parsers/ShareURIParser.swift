import Foundation

public enum ShareURIParser {
    static let subscriptionAddress = FlyxMeshError.invalid("内容中含有订阅地址，请到「订阅」页添加，或移除地址后重新预览。")
    private static let signedFields: Set<String> = ["token", "access_token", "access-token", "signature", "sig",
                                                    "key", "api_key", "apikey", "api-key", "x-amz-signature"]

    static func isSubscription(_ url: URLComponents) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return !["", "/"].contains(url.path) || url.queryItems?.contains { signedFields.contains($0.name.lowercased()) } == true
    }

    static func isSubscription(_ line: String) -> Bool {
        let prefix = line.prefix(8).lowercased()
        guard prefix.hasPrefix("http://") || prefix == "https://", let url = URLComponents(string: line) else { return false }
        return isSubscription(url)
    }

    public static func parseSubscription(_ data: Data) throws -> ParsedSubscription {
        guard data.count <= 8 << 20, let text = String(data: data, encoding: .utf8) else {
            throw FlyxMeshError.invalid("Expected a UTF-8 share URI subscription below 8 MiB")
        }
        return try parseSubscription(text)
    }

    public static func parseSubscription(_ input: String) throws -> ParsedSubscription {
        let profiles = lines(input).compactMap { try? parse($0) }
        guard !profiles.isEmpty else { throw FlyxMeshError.invalid("No supported share URIs found") }
        return ParsedSubscription(profiles: profiles)
    }

    static func lines(_ input: String) -> [String] {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        let decoded = text.contains("://") ? text : decodeBase64(text).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return decoded.split(whereSeparator: \.isNewline).compactMap {
            let line = String($0).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
            return line.isEmpty || line.hasPrefix("#") ? nil : line
        }
    }

    public static func parse(_ input: String) throws -> ProxyProfile {
        let uri = input.trimmed
        guard uri.utf8.count <= 16_384 else { throw FlyxMeshError.invalid("分享链接过长。") }
        guard let separator = uri.range(of: "://") else { throw FlyxMeshError.invalid("Missing share URI scheme") }
        let scheme = uri[..<separator.lowerBound].lowercased()
        let payload = String(uri[separator.upperBound...])
        if scheme == "vmess" { return try parseVMess(payload, raw: uri) }
        if scheme == "ss" { return try parseShadowsocks(payload, raw: uri) }
        guard ["http", "https", "socks5", "vless", "trojan", "hysteria2", "hy2"].contains(scheme),
              let url = URLComponents(string: uri), let host = url.host, !host.isEmpty else {
            throw FlyxMeshError.invalid("Invalid or unsupported share URI")
        }

        guard !isSubscription(url) else { throw subscriptionAddress }
        let protocolName = scheme == "hy2" ? "hysteria2" : scheme
        let type = ["http", "https"].contains(scheme) ? "http" : scheme == "socks5" ? "socks" : protocolName
        let defaultPort = scheme == "socks5" ? 1080 : scheme == "http" ? 80 : 443
        let port = url.port ?? defaultPort
        let options = queryOptions(url)
        let sni = options["sni"] ?? options["peer"] ?? options["servername"] ?? ""
        let insecure = isTrue(options["insecure"] ?? options["allowinsecure"] ?? options["skip-cert-verify"])
        let security = options["security"]?.lowercased() ?? ""
        let tlsEnabled = ["https", "trojan", "hysteria2", "hy2"].contains(scheme) || ["tls", "reality"].contains(security)
        var outbound: [String: Any] = ["type": type]
        let username = url.user ?? ""
        let password = url.password ?? ""
        switch scheme {
        case "http", "https", "socks5":
            if !username.isEmpty {
                outbound["username"] = username
                outbound["password"] = password
            }
            if scheme == "socks5" { outbound["version"] = "5" }
        case "vless":
            guard UUID(uuidString: username) != nil else { throw FlyxMeshError.invalid("VLESS requires a UUID") }
            outbound["uuid"] = username
            if let flow = options["flow"], !flow.isEmpty { outbound["flow"] = flow }
            if let encoding = options["packetencoding"], !encoding.isEmpty { outbound["packet_encoding"] = encoding }
        default:
            let authentication = url.password.map { "\(username):\($0)" } ?? username
            guard !authentication.isEmpty else { throw FlyxMeshError.invalid("Share URI is missing its password") }
            outbound["password"] = authentication
            if type == "hysteria2", let obfs = options["obfs"], !obfs.isEmpty {
                outbound["obfs"] = ["type": obfs, "password": options["obfs-password"] ?? ""]
            }
            if type == "hysteria2", let ports = options["mport"], !ports.isEmpty {
                outbound["server_ports"] = ports.split(separator: ",").map { $0.replacingOccurrences(of: "-", with: ":") }
            }
        }
        if tlsEnabled {
            var tls = tlsOptions(sni: sni, insecure: insecure, alpn: options["alpn"], fingerprint: options["fp"])
            if security == "reality" {
                guard let key = options["pbk"], !key.isEmpty else { throw FlyxMeshError.invalid("REALITY requires a public key") }
                tls["reality"] = ["enabled": true, "public_key": key, "short_id": options["sid"] ?? ""] as [String: Any]
                if tls["utls"] == nil { tls["utls"] = ["enabled": true, "fingerprint": "chrome"] as [String: Any] }
            }
            outbound["tls"] = tls
        }
        if ["vless", "trojan"].contains(type),
           let transport = try transportOptions(options["type"] ?? options["network"], path: options["path"], host: options["host"],
                                                service: options["servicename"], headerType: options["headertype"]) {
            outbound["transport"] = transport
        }
        let httpCredentials = ["http", "https", "socks5"].contains(scheme)
        return try makeProfile(name: url.fragment, host: host, port: port, protocolName: protocolName, sni: sni,
                               insecure: insecure, username: httpCredentials ? username : "",
                               password: outbound["password"] as? String ?? "", outbound: outbound, raw: uri)
    }

    private static func parseVMess(_ payload: String, raw: String) throws -> ProxyProfile {
        let components = payload.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let encoded = components.first, let body = decodeBase64(String(encoded)),
              let json = try? jsonObject(body), let host = json["add"] as? String,
              let port = number(json["port"]), let user = json["id"] as? String, UUID(uuidString: user) != nil else {
            throw FlyxMeshError.invalid("Invalid VMess share URI")
        }
        let sni = json["sni"] as? String ?? ""
        let insecure = isTrue(json["allowInsecure"])
        var out: [String: Any] = ["type": "vmess", "uuid": user, "security": json["scy"] as? String ?? "auto",
                                  "alter_id": number(json["aid"]) ?? 0]
        if (json["tls"] as? String)?.lowercased() == "tls" {
            out["tls"] = tlsOptions(sni: sni, insecure: insecure, alpn: json["alpn"] as? String,
                                    fingerprint: json["fp"] as? String)
        }
        if let transport = try transportOptions(json["net"] as? String, path: json["path"] as? String,
                                                host: json["host"] as? String, service: json["path"] as? String,
                                                headerType: json["type"] as? String) {
            out["transport"] = transport
        }
        let name = components.count == 2 ? String(components[1]).removingPercentEncoding : json["ps"] as? String
        return try makeProfile(name: name, host: host, port: port, protocolName: "vmess", sni: sni,
                               insecure: insecure, outbound: out, raw: raw)
    }

    private static func parseShadowsocks(_ payload: String, raw: String) throws -> ProxyProfile {
        let parts = payload.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let name = parts.count == 2 ? String(parts[1]).removingPercentEncoding : nil
        let head = parts.first.map(String.init) ?? ""
        let query = head.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var authority = String(query[0])
        if !authority.contains("@"), let data = decodeBase64(authority), let decoded = String(data: data, encoding: .utf8) {
            authority = decoded
        }
        guard let at = authority.lastIndex(of: "@") else { throw FlyxMeshError.invalid("Invalid Shadowsocks share URI") }
        let auth = String(authority[..<at]).removingPercentEncoding ?? ""
        let server = String(authority[authority.index(after: at)...])
        let plain = auth.contains(":") ? auth : decodeBase64(auth).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let credentials = plain.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard credentials.count == 2, !credentials[0].isEmpty, !credentials[1].isEmpty,
              let address = URLComponents(string: "ss://" + server), let host = address.host, let port = address.port else {
            throw FlyxMeshError.invalid("Invalid Shadowsocks credentials or server")
        }
        let password = String(credentials[1])
        var outbound: [String: Any] = ["type": "shadowsocks", "method": String(credentials[0]), "password": password]
        if query.count == 2, let url = URLComponents(string: "ss://node?" + query[1]),
           let plugin = queryOptions(url)["plugin"] {
            let values = plugin.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
            if let type = values.first, !type.isEmpty {
                outbound["plugin"] = String(type)
                if values.count == 2 { outbound["plugin_opts"] = String(values[1]) }
            }
        }
        return try makeProfile(name: name, host: host, port: port, protocolName: "ss", password: password,
                               outbound: outbound, raw: raw)
    }

    static func makeProfile(name: String?, host: String, port: Int, protocolName: String, sni: String = "",
                            insecure: Bool = false, username: String = "", password: String = "",
                            outbound: [String: Any], raw: String? = nil, source: String = "share") throws -> ProxyProfile {
        var out = outbound
        let suppliedName = name?.trimmed ?? ""
        let name = suppliedName.isEmpty ? canonicalHost(host) : suppliedName
        out["tag"] = name
        out["server"] = canonicalHost(host)
        out["server_port"] = port
        let encoded = try jsonData(out)
        let id = stableID(raw ?? String(decoding: encoded, as: UTF8.self))
        return try ProxyProfile(id: id, name: name, host: host, port: port, sni: sni, username: username,
                                password: password, insecure: insecure, source: source, protocolName: protocolName,
                                rawURI: raw, outboundJSON: encoded).normalized()
    }

    static func decodeBase64(_ input: String) -> Data? {
        var text = input.filter { !$0.isWhitespace }.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.count % 4) % 4)
        return Data(base64Encoded: text)
    }

    private static func queryOptions(_ url: URLComponents) -> [String: String] {
        (url.queryItems ?? []).reduce(into: [:]) { result, item in
            if result[item.name.lowercased()] == nil { result[item.name.lowercased()] = item.value }
        }
    }

    static func tlsOptions(sni: String, insecure: Bool, alpn: String? = nil, fingerprint: String? = nil) -> [String: Any] {
        var tls: [String: Any] = ["enabled": true]
        if !sni.isEmpty { tls["server_name"] = sni }
        if insecure { tls["insecure"] = true }
        if let alpn, !alpn.isEmpty { tls["alpn"] = alpn.split(separator: ",").map { String($0).trimmed } }
        if let fingerprint, !fingerprint.isEmpty, fingerprint != "none" {
            tls["utls"] = ["enabled": true, "fingerprint": fingerprint] as [String: Any]
        }
        return tls
    }

    static func transportOptions(_ network: String?, path: String?, host: String?, service: String?,
                                 headerType: String? = nil) throws -> [String: Any]? {
        switch network?.lowercased() ?? "" {
        case "", "tcp", "raw", "none":
            if headerType?.lowercased() != "http" { return nil }
            fallthrough
        case "http", "h2":
            var transport: [String: Any] = ["type": "http"]
            if let host, !host.isEmpty { transport["host"] = host.split(separator: ",").map(String.init) }
            if let path, !path.isEmpty { transport["path"] = path }
            return transport
        case "ws", "websocket":
            var transport: [String: Any] = ["type": "ws", "path": path ?? "/"]
            if let host, !host.isEmpty { transport["headers"] = ["Host": host] }
            if let path, let query = URLComponents(string: path), let ed = query.queryItems?.first(where: { $0.name == "ed" }),
               let value = ed.value.flatMap(Int.init), value > 0 {
                transport["path"] = query.percentEncodedPath
                transport["max_early_data"] = value
                transport["early_data_header_name"] = "Sec-WebSocket-Protocol"
            }
            return transport
        case "grpc": return ["type": "grpc", "service_name": service ?? path ?? ""]
        case "httpupgrade":
            var transport: [String: Any] = ["type": "httpupgrade", "path": path ?? "/"]
            if let host, !host.isEmpty { transport["host"] = host }
            return transport
        case "quic": return ["type": "quic"]
        default: throw FlyxMeshError.invalid("Unsupported share URI transport")
        }
    }

    static func number(_ value: Any?) -> Int? {
        (value as? Int) ?? (value as? String).flatMap(Int.init)
    }

    static func isTrue(_ value: Any?) -> Bool {
        if let value = value as? Bool { return value }
        if let value = value as? Int { return value == 1 }
        return ["1", "true", "yes"].contains((value as? String)?.lowercased() ?? "")
    }
}
