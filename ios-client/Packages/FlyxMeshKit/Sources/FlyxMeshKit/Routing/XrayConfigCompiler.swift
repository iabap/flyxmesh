import Foundation

public enum XrayConfigCompiler {
    public static func compile(config: AppConfig, feed: SubscriptionFeed? = nil, base64: Data? = nil,
                               httpPort: Int? = nil, socksPort: Int? = nil) throws -> Data {
        let http = httpPort ?? config.settings.httpPort
        let socks = socksPort ?? config.settings.socksPort
        guard validPort(http), validPort(socks), http != socks else {
            throw FlyxMeshError.invalid("Xray requires distinct HTTP and SOCKS ports")
        }
        let feed = feed ?? config.activeFeed
        var config = config
        if let feed, let base64 {
            let missing = config.profiles.indices.filter { config.profiles[$0].feed == feed.id && config.profiles[$0].rawURI == nil }
            if !missing.isEmpty, let cached = try? parseSubscription(base64) {
                let byName = Dictionary(grouping: cached.profiles, by: \.name)
                for index in missing {
                    let profile = config.profiles[index]
                    let matches = (byName[profile.name] ?? []).filter {
                        $0.host == profile.host && $0.port == profile.port && $0.protocolName == profile.protocolName
                    }
                    if matches.count == 1 { config.profiles[index].rawURI = matches[0].rawURI }
                }
            }
        }
        let source = feed?.id ?? ""
        let nodes = config.profiles(for: .xray, overriding: feed).filter { $0.feed == source }
        let hasFeedNodes = config.profiles.contains { $0.feed == source }
        let activeSource = config.activeFeedID ?? (hasFeedNodes ? source : "")
        let active = config.activeProfile(for: .xray, feed: feed, sourceID: activeSource)
        if config.mode != .direct, active == nil {
            throw FlyxMeshError.invalid("No Xray-compatible node selected")
        }

        var outbounds: [[String: Any]] = [["protocol": "freedom", "tag": "direct"]]
        if config.mode != .direct, let active { outbounds.append(try outbound(for: active)) }
        var routes = [
            route("domain", RuleEngine.localSuffixes.map { "domain:" + $0 }, "direct"),
            route("ip", RuleEngine.privateCIDRs, "direct")
        ]
        let groups = feed.map { config.groups(for: .xray, feed: $0) } ?? []
        let customTargets = Set(groups.map(\.name) + nodes.map(\.name) + [active?.name].compactMap { $0 })
        var nodeTags: [String: String] = [:]
        func proxyTag(_ name: String) throws -> String? {
            var target = name
            var seen = Set<String>()
            while let group = groups.first(where: { $0.name == target }) {
                guard seen.insert(target).inserted else { return nil }
                if group.type == .direct { return "direct" }
                guard let member = config.selectedMember(in: group) ?? group.members.first else { return nil }
                target = member
            }
            guard let node = nodes.first(where: { $0.name == target }) else {
                switch feedAction(target) {
                case .direct: return "direct"
                case .reject: return "reject"
                case .proxy: return nil
                }
            }
            if node.id == active?.id { return "proxy" }
            if let tag = nodeTags[node.id] { return tag }
            let tag = "node-" + stableID(node.id)
            var item = try outbound(for: node)
            item["tag"] = tag
            nodeTags[node.id] = tag
            outbounds.append(item)
            return tag
        }

        let selected = config.mode == .direct ? "direct" : try config.selectedGroup.flatMap(proxyTag) ?? "proxy"
        if config.mode == .global {
            routes.append(route("network", "tcp,udp", selected))
        } else if config.mode == .rule {
            let ordered = try config.customRules.filter { $0.enabled && $0.type != .processName }.map {
                let rule = try $0.normalized()
                let target = rule.target.flatMap { customTargets.contains($0) ? $0 : nil }
                return FeedRule(type: rule.type, value: rule.value, action: rule.action, target: target)
            } + config.enabledFeedRules(in: feed)
            for input in ordered where input.type != .processName {
                let rule = try input.normalized()
                let tag = try rule.action == .proxy ? rule.target.flatMap(proxyTag) ?? selected : rule.action.rawValue
                switch rule.type {
                case .domain: routes.append(route("domain", ["full:" + rule.value], tag))
                case .domainSuffix: routes.append(route("domain", ["domain:" + rule.value], tag))
                case .domainKeyword: routes.append(route("domain", ["keyword:" + rule.value], tag))
                case .ipCIDR: routes.append(route("ip", [rule.value], tag))
                case .processName: break
                }
            }
            let final: String
            switch config.ruleFallback {
            case .direct: final = "direct"
            case .proxy: final = selected
            case .followFeed:
                final = try feed?.defaultAction == .proxy
                    ? feed?.defaultTarget.flatMap(proxyTag) ?? selected
                    : feed?.defaultAction?.rawValue ?? "direct"
            }
            if final != "direct" { routes.append(route("network", "tcp,udp", final)) }
        }
        if routes.contains(where: { $0["outboundTag"] as? String == "reject" }) {
            outbounds.append(["protocol": "blackhole", "tag": "reject"])
        }
        var settings = root(inbounds: [inbound("http", http), inbound("socks", socks)], outbounds: outbounds, routes: routes)
        settings["stats"] = [:] as [String: Any]
        settings["policy"] = ["system": ["statsInboundUplink": true, "statsInboundDownlink": true]]
        return try jsonData(settings)
    }

    /// A port of zero lets the diagnostic runtime choose its own loopback port.
    public static func singleNodeConfig(profile: ProxyProfile, httpPort: Int = 0) throws -> Data {
        guard httpPort == 0 || validPort(httpPort) else { throw FlyxMeshError.invalid("Invalid Xray HTTP port") }
        return try jsonData(root(inbounds: [inbound("http", httpPort)], outbounds: [outbound(for: profile)], routes: []))
    }

    public static func parseSubscription(_ data: Data) throws -> ParsedSubscription {
        try parseSubscription(data, flyx: false)
    }

    static func parseSubscription(_ data: Data, flyx: Bool) throws -> ParsedSubscription {
        guard data.count <= 8 << 20, let body = String(data: data, encoding: .utf8) else {
            throw FlyxMeshError.invalid("Expected a UTF-8 share URI subscription below 8 MiB")
        }
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
        let decoded = text.contains("://") ? text : ShareURIParser.decodeBase64(text).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let lines = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            .components(separatedBy: .newlines).lazy.map(\.trimmed).filter { !$0.isEmpty }
        let profiles: [ProxyProfile] = lines.compactMap { uri -> ProxyProfile? in
            guard uri.utf8.count <= 16_384 else { return nil }
            var profile = try? ShareURIParser.parse(uri)
            if profile == nil, let link = try? readLink(uri) {
                let host = canonicalHost(link.host)
                profile = try? ProxyProfile(id: stableID(uri), name: link.name, host: host, port: link.port,
                                            username: link.protocolName == "socks5" ? link.user : "",
                                            password: link.protocolName == "socks5" ? link.password : "",
                                            protocolName: link.protocolName, rawURI: uri).normalized()
                if let profile, (try? outbound(for: profile)) == nil { return nil }
            }
            profile?.source = "xray"
            return profile
        }
        // An authoritative FLYX list with only other protocols removes
        // previous share nodes. Damaged responses must retain the snapshot.
        if profiles.isEmpty {
            guard flyx, text.isEmpty || (!lines.isEmpty && lines.allSatisfy(isOtherFLYXLink)) else {
                throw FlyxMeshError.invalid("No supported share URIs found")
            }
        }
        return ParsedSubscription(profiles: profiles)
    }

    private static func isOtherFLYXLink(_ line: String) -> Bool {
        guard let url = URLComponents(string: line), let host = url.host, validHost(canonicalHost(host)),
              let port = url.port, validPort(port), let user = url.user, !user.isEmpty else { return false }
        switch url.scheme {
        case "anytls": return true
        case "tuic": return UUID(uuidString: user) != nil && url.password?.isEmpty == false
        case "naive+https": return url.password?.isEmpty == false
        default: return false
        }
    }

    static func outbound(for input: ProxyProfile) throws -> [String: Any] {
        let profile = try input.normalized()
        let link = try profile.rawURI.map(readLink)
        let data = try profile.outboundJSON.map(jsonObject) ?? [:]
        guard profile.isStandalone else { throw FlyxMeshError.invalid("此节点依赖中转，请使用原订阅的内核。") }
        let server = profile.upstreamIP.isEmpty ? profile.host : profile.upstreamIP
        var settings: [String: Any] = ["address": server, "port": profile.port]
        var proto = profile.protocolName
        let tls = data["tls"] as? [String: Any] ?? [:]
        var options = link?.options ?? [:]
        if link == nil {
            if let transport = data["transport"] as? [String: Any] {
                options["type"] = transport["type"] as? String
                options["path"] = transport["path"] as? String
                options["host"] = transport["host"] as? String ?? (transport["headers"] as? [String: String])?["Host"]
                options["servicename"] = transport["service_name"] as? String
            }
            if let reality = tls["reality"] as? [String: Any], reality["enabled"] as? Bool == true {
                options["security"] = "reality"
                options["pbk"] = reality["public_key"] as? String
                options["sid"] = reality["short_id"] as? String
            } else if tls["enabled"] as? Bool == true {
                options["security"] = "tls"
            }
            options["sni"] = tls["server_name"] as? String
            options["alpn"] = (tls["alpn"] as? [String])?.joined(separator: ",")
            options["fp"] = (tls["utls"] as? [String: Any])?["fingerprint"] as? String
        }
        if !profile.sni.isEmpty { options["sni"] = profile.sni }

        switch proto {
        case "vless", "vmess":
            guard let id = link?.user ?? data["uuid"] as? String, !id.isEmpty else { throw unsupported }
            settings["id"] = id
            if proto == "vless" {
                settings["encryption"] = value(options["encryption"], default: "none")
                settings["flow"] = options["flow"] ?? data["flow"] as? String ?? ""
            } else {
                settings["alterId"] = options["aid"].flatMap(Int.init) ?? ShareURIParser.number(data["alter_id"]) ?? 0
                settings["security"] = value(options["scy"] ?? data["security"] as? String, default: "auto")
            }
        case "trojan":
            let password = link.map { $0.password.isEmpty ? $0.user : $0.user + ":" + $0.password }
                ?? data["password"] as? String ?? profile.password
            guard !password.isEmpty else { throw unsupported }
            settings["password"] = password
            settings["flow"] = options["flow"] ?? ""
        case "ss", "shadowsocks":
            let ss: [String: Any]
            if let raw = profile.rawURI, let payload = try ShareURIParser.parse(raw).outboundJSON {
                ss = try jsonObject(payload)
            } else {
                ss = data
            }
            guard ss["plugin"] == nil, let method = ss["method"] as? String,
                  let password = ss["password"] as? String else { throw unsupported }
            proto = "shadowsocks"
            settings["method"] = method
            settings["password"] = password
        case "socks", "socks5", "http", "https":
            let socks = ["socks", "socks5"].contains(proto)
            proto = socks ? "socks" : "http"
            if !profile.username.isEmpty {
                settings["user"] = profile.username
                settings["pass"] = profile.password
            }
        default: throw unsupported
        }

        let stream = try streamSettings(options, host: profile.host, tlsDefault: ["https", "trojan"].contains(profile.protocolName))
        let security = stream["security"] as? String ?? ""
        if ["", "none"].contains(security), !isPrivateServer(profile.host),
           proto == "trojan" || proto == "vless" && settings["encryption"] as? String == "none" {
            throw FlyxMeshError.invalid("Public Xray VLESS and Trojan nodes require TLS, REALITY, or VLESS encryption")
        }
        return ["tag": "proxy", "protocol": proto, "settings": settings, "streamSettings": stream]
    }

    private struct Link {
        let protocolName: String
        let host: String
        let port: Int
        let name: String
        let user: String
        let password: String
        let options: [String: String]
    }

    private static func readLink(_ raw: String) throws -> Link {
        if raw.lowercased().hasPrefix("vmess://"), !raw.contains("@") {
            let payload = raw.dropFirst("vmess://".count).split(separator: "#", maxSplits: 1)
            guard let encoded = payload.first, let body = ShareURIParser.decodeBase64(String(encoded)),
                  let data = try? jsonObject(body), let host = data["add"] as? String,
                  let port = ShareURIParser.number(data["port"]), let user = data["id"] as? String else { throw unsupported }
            let keys = ["type": "net", "security": "tls", "sni": "sni", "fp": "fp", "alpn": "alpn", "path": "path",
                        "host": "host", "servicename": "path", "headertype": "type", "aid": "aid", "scy": "scy",
                        "pcs": "pcs", "vcn": "vcn"]
            let options = keys.compactMapValues { key -> String? in
                (data[key] as? String) ?? (data[key] as? NSNumber)?.stringValue
            }
            let name = payload.count == 2 ? String(payload[1]).removingPercentEncoding : data["ps"] as? String
            return Link(protocolName: "vmess", host: host, port: port, name: name ?? "", user: user, password: "", options: options)
        }
        if raw.lowercased().hasPrefix("ss://"), let profile = try? ShareURIParser.parse(raw) {
            return Link(protocolName: "ss", host: profile.host, port: profile.port, name: profile.name, user: "", password: "", options: [:])
        }
        guard let url = URLComponents(string: raw), !ShareURIParser.isSubscription(url),
              let scheme = url.scheme?.lowercased(), let host = url.host,
              ["vless", "vmess", "trojan", "socks", "socks5", "http", "https"].contains(scheme) else { throw unsupported }
        let kind = scheme == "socks" ? "socks5" : scheme
        let defaultPort = kind == "socks5" ? 1080 : kind == "http" ? 80 : 443
        let options = (url.queryItems ?? []).reduce(into: [String: String]()) { result, item in
            let name = item.name.lowercased()
            if result[name] == nil { result[name] = item.value }
        }
        return Link(protocolName: kind, host: host, port: url.port ?? defaultPort, name: url.fragment ?? "",
                    user: url.user ?? "", password: url.password ?? "", options: options)
    }

    private static func streamSettings(_ options: [String: String], host: String, tlsDefault: Bool) throws -> [String: Any] {
        let network = value(options["type"], default: "tcp").lowercased()
        let security = value(options["security"], default: tlsDefault ? "tls" : "").lowercased()
        let path = value(options["path"], default: "/")
        let serverName = value(options["sni"], default: value(options["peer"], default: host))
        var stream: [String: Any] = ["network": network, "security": security]
        switch network {
        case "tcp", "raw":
            if options["headertype"] == "http" {
                stream["tcpSettings"] = ["header": ["type": "http", "request":
                    ["path": [path], "headers": ["Host": value(options["host"], default: host).components(separatedBy: ",")]]]]
            }
        case "ws", "httpupgrade":
            stream[network + "Settings"] = ["path": path, "host": options["host"] ?? ""]
        case "grpc":
            stream["grpcSettings"] = ["serviceName": options["servicename"] ?? "", "authority": options["authority"] ?? "",
                                      "multiMode": options["mode"] == "multi"]
        case "xhttp", "splithttp":
            var settings: [String: Any] = ["path": path, "host": options["host"] ?? "", "mode": value(options["mode"], default: "auto")]
            if let extra = options["extra"], !extra.isEmpty {
                let permitted = ["xPaddingBytes", "noGRPCHeader", "noSSEHeader", "scMaxEachPostBytes", "scMinPostsIntervalMs",
                                 "scMaxBufferedPosts", "scStreamUpServerSecs", "xmux"]
                for (key, item) in try jsonObject(Data(extra.utf8)) where permitted.contains(key) { settings[key] = item }
            }
            stream["xhttpSettings"] = settings
        default: throw unsupported
        }
        switch security {
        case "", "none": break
        case "tls":
            var tls: [String: Any] = ["serverName": serverName, "fingerprint": options["fp"] ?? "",
                                      "pinnedPeerCertSha256": options["pcs"] ?? "", "verifyPeerCertByName": options["vcn"] ?? ""]
            if let alpn = options["alpn"], !alpn.isEmpty { tls["alpn"] = alpn.components(separatedBy: ",") }
            stream["tlsSettings"] = tls
        case "reality":
            let key = value(options["pbk"], default: options["publickey"] ?? "")
            guard !key.isEmpty else { throw unsupported }
            stream["realitySettings"] = ["serverName": serverName, "fingerprint": value(options["fp"], default: "chrome"),
                                          "publicKey": key, "shortId": options["sid"] ?? "", "spiderX": options["spx"] ?? "",
                                          "mldsa65Verify": options["pqv"] ?? ""]
        default: throw unsupported
        }
        return stream
    }

    private static func isPrivateServer(_ host: String) -> Bool {
        if let address = IPAddress(host) {
            return ["10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
                    "::1/128", "fc00::/7", "fe80::/10"].compactMap(IPPrefix.init).contains { $0.contains(address.unmapped) }
        }
        if !host.contains("."), let first = host.utf8.first, (97...122).contains(first) { return true }
        return ["lan", "localdomain", "example", "invalid", "localhost", "test", "local", "home.arpa", "internal"]
            .contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func value(_ input: String?, default fallback: String) -> String {
        guard let input, !input.trimmed.isEmpty else { return fallback }
        return input
    }

    private static var unsupported: FlyxMeshError { .invalid("Invalid or unsupported Xray node settings") }

    private static func inbound(_ proto: String, _ port: Int) -> [String: Any] {
        ["tag": proto, "protocol": proto, "listen": "127.0.0.1", "port": port,
         "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true]]
    }

    private static func route(_ condition: String, _ value: Any, _ target: String) -> [String: Any] {
        ["type": "field", condition: value, "outboundTag": target]
    }

    private static func root(inbounds: [[String: Any]], outbounds: [[String: Any]], routes: [[String: Any]]) -> [String: Any] {
        ["log": ["loglevel": "warning", "access": "none"], "inbounds": inbounds, "outbounds": outbounds,
         "routing": ["domainStrategy": "AsIs", "rules": routes]]
    }
}
