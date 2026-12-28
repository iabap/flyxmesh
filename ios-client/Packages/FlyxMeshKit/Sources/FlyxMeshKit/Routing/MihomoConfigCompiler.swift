import Foundation
import Yams

public enum MihomoConfigCompiler {
    public static func compile(config: AppConfig, clashYAML: Data? = nil, feed: SubscriptionFeed? = nil,
                               httpPort: Int? = nil, controllerPort: Int = 9090,
                               secret: String = UUID().uuidString) throws -> Data {
        try compileWithProxyTags(config: config, clashYAML: clashYAML, feed: feed, httpPort: httpPort,
                                 controllerPort: controllerPort, secret: secret).configuration
    }

    public static func compileWithProxyTags(config: AppConfig, clashYAML: Data? = nil, feed: SubscriptionFeed? = nil,
                                            httpPort: Int? = nil, controllerPort: Int = 9090,
                                            secret: String = UUID().uuidString)
        throws -> (configuration: Data, proxyTags: [String: String]) {
        let compiled = try compileWithControlTargets(config: config, clashYAML: clashYAML, feed: feed, httpPort: httpPort,
                                                      controllerPort: controllerPort, secret: secret)
        return (compiled.configuration, compiled.proxyTags)
    }

    public static func compileWithControlTargets(config: AppConfig, clashYAML: Data? = nil, feed: SubscriptionFeed? = nil,
                               httpPort: Int? = nil, controllerPort: Int = 9090,
                               secret: String = UUID().uuidString)
        throws -> (configuration: Data, proxyTags: [String: String], groupTargets: [String: GroupControlTarget]) {
        let port = httpPort ?? config.settings.httpPort
        guard validPort(port), validPort(controllerPort), port != controllerPort, !secret.trimmed.isEmpty else {
            throw FlyxMeshError.invalid("Mihomo requires distinct loopback ports and a controller secret")
        }
        let feed = feed ?? config.activeFeed
        if let feed, clashYAML == nil { try config.validateRelayFilters(in: feed) }
        var root = try clashYAML.map(read) ?? [:]
        var proxies = root["proxies"]?.array() ?? []
        var groups = root["proxy-groups"]?.array() ?? []
        let groupNames = Set(groups.compactMap { $0["name"]?.string }).union(feed?.groupNames ?? [])
        let matcher = NodeExclusionMatcher(feed?.excludeKeywords ?? [])
        let excluded = Set(proxies.compactMap { $0["name"]?.string }.filter {
            matcher.excludes($0, protecting: groupNames)
        })
        proxies.removeAll { $0["name"]?.string.map(excluded.contains) == true }
        var relays = RelayFilter(excluded: excluded)
        var used = Set((proxies + groups).compactMap { $0["name"]?.string } + ["DIRECT", "REJECT", "REJECT-DROP", "GLOBAL", "COMPATIBLE", "PASS", "PASS-RULE"])
        var aliases: [String: String] = [:]
        var profileTags: [String: String] = [:]
        let compatible = config.profiles(for: .mihomo, overriding: feed).filter { $0.feed == (feed?.id ?? "") }
        if clashYAML != nil {
            let indexByName = Dictionary(proxies.indices.compactMap { i in
                proxies[i]["name"]?.string.map { ($0, i) }
            }, uniquingKeysWith: { first, _ in first })
            for profile in compatible where profile.source == "clash" {
                guard let index = indexByName[profile.name] else { continue }
                if !profile.upstreamIP.isEmpty { proxies[index] = try pinnedProxy(proxies[index], profile: profile) }
                profileTags[profile.id] = profile.name
            }
        }
        for profile in compatible where clashYAML == nil {
            let proxy = try synthesized(profile, name: uniqueName(profile.name, used: &used))
            let tag = proxy["name"]?.string ?? profile.name
            proxies.append(proxy)
            profileTags[profile.id] = tag
            if aliases[profile.name] == nil { aliases[profile.name] = tag }
        }
        if clashYAML == nil, let feed {
            for group in config.groups(for: .mihomo, feed: feed) {
                guard used.insert(group.name).inserted else { continue }
                var members = group.members.map { aliases[$0] ?? $0 }
                if group.type == .direct { members = ["DIRECT"] }
                let kind = group.type == .urltest ? "url-test" : group.type == .fallback ? "fallback" : "select"
                var row: Node = ["name": Node(group.name), "type": Node(kind), "proxies": sequence(members)]
                if let url = group.testURL { row["url"] = Node(url) }
                if let interval = group.interval { row["interval"] = try interval.represented() }
                if let tolerance = group.tolerance { row["tolerance"] = try tolerance.represented() }
                groups.append(row)
            }
        }

        let active = config.activeProfile(for: .mihomo, feed: feed, sourceID: feed?.id ?? "")
        let selected = active.flatMap { profileTags[$0.id] }
        let descriptorProxies = clashYAML == nil ? proxies : root["proxies"]?.array() ?? []
        let proxyDescriptors: [(name: String, rawType: String, protocolName: String)] = descriptorProxies.compactMap { node in
            guard let name = node["name"]?.string else { return nil }
            let rawType = (node["type"]?.string ?? "").lowercased()
            let proto = rawType == "shadowsocks" ? "ss" : rawType == "hy2" ? "hysteria2" : rawType
            return (name, rawType, proto)
        }
        var groupTargets: [String: GroupControlTarget] = [:]
        let policyGroups = feed.map { config.groups(for: .mihomo, feed: $0) } ?? []
        for index in groups.indices {
            guard let name = groups[index]["name"]?.string, let kind = groups[index]["type"]?.string else { continue }
            let groupMap = ClashYAMLParser.groupFields(groups[index])
            var staticMembers = groups[index]["proxies"]?.array().compactMap(\.string) ?? []
            let originalResolved = ClashYAMLParser.resolveGroupMembers(groupMap, proxies: proxyDescriptors)
            staticMembers.removeAll(where: excluded.contains)
            var resolved = Set(originalResolved.filter { !excluded.contains($0) })
            let usesProviders = !(groups[index]["use"]?.array() ?? []).isEmpty || root["proxy-providers"] != nil
                && (ShareURIParser.isTrue(groupMap["include-all"]) || ShareURIParser.isTrue(groupMap["include-all-providers"]))
            relays.addGroup(name, members: originalResolved, usesProviders: usesProviders)
            if !originalResolved.isEmpty, resolved.isEmpty, !usesProviders {
                staticMembers = ["DIRECT"]
                resolved.insert("DIRECT")
            }
            if originalResolved.contains(where: excluded.contains), groups[index]["proxies"] != nil || staticMembers == ["DIRECT"] {
                groups[index]["proxies"] = sequence(staticMembers)
            }
            guard ["select", "url-test", "fallback"].contains(kind) else { continue }
            let group = policyGroups.first { $0.name == name }
            var mappings: [String: String] = [:]
            for member in group?.members ?? Array(resolved) {
                let tag = aliases[member] ?? member
                if resolved.contains(tag) { mappings[member] = tag }
            }
            let preferred = config.groupSelections[name].flatMap { mappings[$0] }
                ?? group?.current.flatMap { mappings[$0] }
                ?? (config.selectedGroup != nil || policyGroups.isEmpty ? selected : nil)
            let isPinned = kind != "select" && config.groupSelections[name].flatMap { mappings[$0] } != nil
            groupTargets[name] = GroupControlTarget(members: mappings, canResetAutomatically: kind != "select" && !isPinned)
            if (kind == "select" || isPinned), let preferred, resolved.contains(preferred) {
                if isPinned { groups[index]["type"] = Node("select") }
                staticMembers.removeAll { $0 == preferred }
                staticMembers.insert(preferred, at: 0)
                groups[index]["proxies"] = sequence(staticMembers)
            }
        }
        let names = groups.compactMap { $0["name"]?.string }
        try relays.validate(proxies.map { ($0["name"]?.string, $0["dialer-proxy"]?.string) })
        let originalRules = root["rules"]?.array().compactMap(\.string) ?? []
        let final = originalRules.compactMap(finalTarget).first
        let policy = config.primaryPolicyGroup(in: policyGroups, feed: feed)?.name
            ?? ["代理", "节点选择", "PROXY", "Proxy"].first(where: names.contains)
            ?? final.flatMap { names.contains($0) ? $0 : nil }
            ?? names.first(where: { feedAction($0) == .proxy })
        let explicit = config.selectedGroup.flatMap { names.contains($0) ? $0 : nil }
        let target = explicit ?? policy ?? selected
            ?? proxies.first?["name"]?.string ?? "DIRECT"
        let customTargets = Set(names + proxies.compactMap { $0["name"]?.string })

        if config.mode == .global {
            let global = explicit ?? policy.flatMap { $0 == "GLOBAL" ? nil : $0 } ?? selected
                ?? proxies.first?["name"]?.string ?? "DIRECT"
            if global != "GLOBAL" {
                let existing = groups.firstIndex { $0["name"]?.string == "GLOBAL" }
                let members = groups.first(where: { $0["name"]?.string == "GLOBAL" })?["proxies"]?.array().compactMap(\.string) ?? []
                let selector: Node = ["name": "GLOBAL", "type": "select", "proxies": sequence([global] + members.filter { $0 != global })]
                if let existing { groups[existing] = selector }
                else { groups.append(selector) }
            }
        }

        if !proxies.isEmpty || root["proxies"] != nil { root["proxies"] = .sequence(.init(proxies)) }
        if !groups.isEmpty || root["proxy-groups"] != nil { root["proxy-groups"] = .sequence(.init(groups)) }
        try sanitizeProviders(in: &root)
        root.mapping?["name"] = nil
        root["mixed-port"] = try port.represented()
        root["bind-address"] = "127.0.0.1"
        root["allow-lan"] = try false.represented()
        root["mode"] = Node(config.mode.rawValue)
        root["log-level"] = "warning"
        root["external-controller"] = Node("127.0.0.1:\(controllerPort)")
        root["secret"] = Node(secret, Tag(.str), .doubleQuoted)
        root["dns"] = ["enable": try false.represented()]
        root["tun"] = ["enable": try false.represented()]
        root["profile"] = ["store-selected": try false.represented()]

        var rules = RuleEngine.localSuffixes.map { "DOMAIN-SUFFIX,\($0),DIRECT" }
        rules += RuleEngine.privateCIDRs.map { ruleLine(.ipCIDR, $0, "DIRECT") }
        for input in config.customRules where input.enabled && input.type != .processName {
            let rule = try input.normalized()
            let exit = rule.target.map { aliases[$0] ?? $0 }.flatMap { customTargets.contains($0) ? $0 : nil } ?? target
            rules.append(ruleLine(rule.type, rule.value, rule.action == .proxy ? exit : rule.action.rawValue.uppercased()))
        }
        if clashYAML == nil {
            for input in config.enabledFeedRules(in: feed) where input.type != .processName {
                let rule = try input.normalized()
                let action = rule.action == .proxy ? rule.target.map { aliases[$0] ?? $0 }.flatMap { used.contains($0) ? $0 : nil }
                    ?? target : rule.action.rawValue.uppercased()
                rules.append(ruleLine(rule.type, rule.value, action))
            }
        } else {
            let disabled = config.disabledFeedRuleSignatures(in: feed)
            rules += originalRules.prefix { finalTarget($0) == nil }.compactMap { raw in
                if !disabled.isEmpty {
                    let fields = raw.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
                    if fields.count == 3, let type = RuleType(input: String(fields[0])),
                       disabled.contains(FeedRule.signature(type: type, value: String(fields[1]))) { return nil }
                }
                return replacingExcludedTarget(in: raw, excluded: excluded, fallback: target)
            }
        }
        let fallback: String
        switch config.ruleFallback {
        case .direct: fallback = "DIRECT"
        case .proxy: fallback = target
        case .followFeed:
            if let final { fallback = excluded.contains(final) ? target : final }
            else if let action = feed?.defaultAction {
                fallback = action == .proxy ? feed?.defaultTarget.map { aliases[$0] ?? $0 }
                    .flatMap { used.contains($0) ? $0 : nil } ?? target : action.rawValue.uppercased()
            } else { fallback = "DIRECT" }
        }
        rules.append("MATCH," + fallback)
        root["rules"] = sequence(rules)
        return (Data(try serialize(node: root).utf8), profileTags, groupTargets)
    }

    public static func singleProxyYAML(profile: ProxyProfile, clashYAML: Data? = nil) throws -> String {
        try DiagnosticSource(clashYAML: clashYAML).yaml(for: profile)
    }

    /// Keep Yams nodes inside the diagnostic actor. Repeated single-node tests
    /// should not decode and scan a multi-megabyte subscription for each row.
    public struct DiagnosticSource {
        private let byName: [String: Node]
        private let hasDocument: Bool

        public init(clashYAML: Data?) throws {
            hasDocument = clashYAML != nil
            let proxies = try clashYAML.map(read)?["proxies"]?.array() ?? []
            byName = Dictionary(proxies.compactMap { row in
                row["name"]?.string.map { ($0, row) }
            }, uniquingKeysWith: { first, _ in first })
        }

        public func yaml(for profile: ProxyProfile) throws -> String {
            let proxy: Node
            if hasDocument, profile.source == "clash" {
                guard let original = byName[profile.name],
                      original["server"]?.string.map(canonicalHost) == canonicalHost(profile.host),
                      original["port"]?.int == profile.port else {
                    throw FlyxMeshError.invalid("订阅中的节点已变化，请更新后重试。")
                }
                proxy = profile.upstreamIP.isEmpty ? original : try pinnedProxy(original, profile: profile)
            } else {
                proxy = try synthesized(profile, name: profile.name)
            }
            guard profile.isStandalone, proxy["dialer-proxy"] == nil else {
                throw FlyxMeshError.invalid("此节点依赖中转，请连接对应订阅后测速。")
            }
            return try serialize(node: ["proxies": [proxy]])
        }
    }

    private static func pinnedProxy(_ original: Node, profile input: ProxyProfile) throws -> Node {
        let profile = try input.normalized()
        var proxy = original
        proxy["server"] = Node(profile.upstreamIP)
        let sni = profile.sni.isEmpty ? profile.host : profile.sni
        let key = ["vless", "vmess"].contains(profile.protocolName) ? "servername" : "sni"
        if proxy[key] == nil { proxy[key] = Node(sni) }
        return proxy
    }

    private static func read(_ data: Data) throws -> Node {
        guard data.count <= 8 << 20, let yaml = String(data: data, encoding: .utf8) else {
            throw FlyxMeshError.invalid("Expected a UTF-8 Clash configuration below 8 MiB")
        }
        return try ClashYAMLParser.configuration(yaml)
    }

    private static func sanitizeProviders(in root: inout Node) throws {
        for section in ["proxy-providers", "rule-providers"] {
            guard let node = root[section] else { continue }
            guard let providers = node.mapping else { throw FlyxMeshError.invalid("Invalid Mihomo provider mapping") }
            var cleaned = providers
            for (key, var provider) in providers {
                guard let name = key.string, provider.mapping != nil else { throw FlyxMeshError.invalid("Invalid Mihomo provider") }
                switch provider["type"]?.string {
                case "http":
                    guard let url = provider["url"]?.string, let address = URLComponents(string: url),
                          ["http", "https"].contains(address.scheme?.lowercased() ?? ""), address.host?.isEmpty == false else {
                        throw FlyxMeshError.invalid("Mihomo HTTP providers require an HTTP(S) URL")
                    }
                    provider["path"] = Node(section + "/" + stableID(name))
                case "inline":
                    provider.mapping?["path"] = nil
                default:
                    throw FlyxMeshError.invalid("Mihomo subscriptions cannot reference local file providers")
                }
                cleaned[key] = provider
            }
            root[section] = .mapping(cleaned)
        }
    }

    private static func synthesized(_ input: ProxyProfile, name: String) throws -> Node {
        let profile = try input.normalized()
        let outbound = try jsonObject(SingboxConfigCompiler.outboundJSON(for: profile))
        let kind = profile.protocolName
        let type = kind == "https" ? "http" : kind == "socks" ? "socks5" : kind == "shadowsocks" ? "ss" : kind
        guard ["http", "socks5", "vless", "vmess", "trojan", "ss", "hysteria2", "anytls", "snell", "tuic"].contains(type) else {
            throw FlyxMeshError.invalid("Unsupported synthesized Mihomo proxy type")
        }
        var proxy: [String: Any] = ["name": name, "type": type, "server": outbound["server"] ?? profile.host, "port": profile.port]
        proxy["dialer-proxy"] = outbound["detour"]
        for key in ["username", "password", "uuid", "flow", "psk", "version"] { proxy[key] = outbound[key] }
        proxy["version"] = type == "snell" ? ShareURIParser.number(outbound["version"]) : nil
        if type == "ss" || type == "vmess" { proxy["cipher"] = outbound[type == "ss" ? "method" : "security"] }
        if type == "vmess" { proxy["alterId"] = ShareURIParser.number(outbound["alter_id"]) ?? 0 }
        if type == "ss" {
            proxy["plugin"] = outbound["plugin"]
            if let options = outbound["plugin_opts"] as? String {
                proxy["plugin-opts"] = options.split(separator: ";").reduce(into: [String: Any]()) { fields, item in
                    let pair = item.split(separator: "=", maxSplits: 1)
                    if let key = pair.first { fields[String(key)] = pair.count > 1 ? String(pair[1]) : true }
                }
            }
        }
        if let tls = outbound["tls"] as? [String: Any], tls["enabled"] as? Bool == true {
            proxy["tls"] = true
            if profile.insecure { proxy["skip-cert-verify"] = true }
            proxy[type == "vless" || type == "vmess" ? "servername" : "sni"] = tls["server_name"]
            proxy["alpn"] = tls["alpn"]
            proxy["client-fingerprint"] = (tls["utls"] as? [String: Any])?["fingerprint"]
            if let reality = tls["reality"] as? [String: Any], reality["enabled"] as? Bool == true {
                proxy["reality-opts"] = ["public-key": reality["public_key"] ?? "", "short-id": reality["short_id"] ?? ""]
            }
        }
        if let transport = outbound["transport"] as? [String: Any], let network = transport["type"] as? String {
            var options: [String: Any] = [:]
            switch network {
            case "ws", "http", "httpupgrade":
                proxy["network"] = network == "httpupgrade" ? "ws" : network
                if network == "http", let path = transport["path"] { options["path"] = [path] }
                else { options["path"] = transport["path"] }
                options["headers"] = transport["headers"]
                if let host = transport["host"] { options["headers"] = ["Host": host] }
                options["max-early-data"] = transport["max_early_data"]
                options["early-data-header-name"] = transport["early_data_header_name"]
                if network == "httpupgrade" { options["v2ray-http-upgrade"] = true }
                proxy[network == "httpupgrade" ? "ws-opts" : network + "-opts"] = options
            case "grpc":
                proxy["network"] = network
                proxy["grpc-opts"] = ["grpc-service-name": transport["service_name"] ?? ""]
            default: throw FlyxMeshError.invalid("Unsupported synthesized Mihomo transport")
            }
        }
        if let obfs = outbound["obfs"] as? [String: Any] {
            proxy["obfs"] = obfs["type"]
            proxy["obfs-password"] = obfs["password"]
        }
        proxy["congestion-controller"] = outbound["congestion_control"]
        proxy["udp-relay-mode"] = outbound["udp_relay_mode"]
        return try proxy.represented()
    }

    private static func uniqueName(_ name: String, used: inout Set<String>) -> String {
        let base = name.trimmed.isEmpty ? "Proxy" : name
        var candidate = base
        var index = 2
        while !used.insert(candidate).inserted {
            candidate = "\(base) (\(index))"
            index += 1
        }
        return candidate
    }

    private static func sequence(_ values: [String]) -> Node {
        .sequence(.init(values.map { Node($0, Tag(.str), .doubleQuoted) }))
    }

    private static func finalTarget(_ rule: String) -> String? {
        let fields = rule.split(separator: ",", maxSplits: 1).map { String($0).trimmed }
        guard fields.count == 2, ["MATCH", "FINAL"].contains(fields[0].uppercased()) else { return nil }
        return fields[1]
    }

    private static func replacingExcludedTarget(in rule: String, excluded: Set<String>, fallback: String) -> String {
        guard !excluded.isEmpty, let firstComma = rule.firstIndex(of: ",") else { return rule }
        let match = rule[rule.index(after: firstComma)...]
        var depth = 0
        let separator = match.firstIndex { character in
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            return character == "," && depth == 0
        }
        guard let separator else { return rule }
        let start = rule.index(after: separator)
        let end = rule[start...].firstIndex(of: ",") ?? rule.endIndex
        guard excluded.contains(String(rule[start..<end]).trimmed) else { return rule }
        var updated = rule
        updated.replaceSubrange(start..<end, with: fallback)
        return updated
    }

    private static func ruleLine(_ type: RuleType, _ value: String, _ target: String) -> String {
        let kind = type == .ipCIDR && value.contains(":") ? "IP-CIDR6" : type.label
        return "\(kind),\(value),\(target)" + (type == .ipCIDR ? ",no-resolve" : "")
    }
}
