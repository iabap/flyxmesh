import Foundation

public enum SingboxConfigCompiler {
    public static func compile(config: AppConfig, singboxJSON: Data? = nil, feed: SubscriptionFeed? = nil,
                               controllerPort: Int = 9090, secret: String = UUID().uuidString) throws -> Data {
        try compileWithProxyTags(config: config, singboxJSON: singboxJSON, feed: feed,
                                 controllerPort: controllerPort, secret: secret).configuration
    }

    public static func compileWithProxyTags(config: AppConfig, singboxJSON: Data? = nil, feed: SubscriptionFeed? = nil,
                               controllerPort: Int = 9090, secret: String = UUID().uuidString)
        throws -> (configuration: Data, proxyTags: [String: String]) {
        guard validPort(controllerPort), !secret.trimmed.isEmpty else {
            throw FlyxMeshError.invalid("The loopback Clash API requires a valid port and secret")
        }
        let feed = feed ?? config.activeFeed
        let groups = feed.map { config.groups(for: .singbox, feed: $0) } ?? []
        let compatible = config.profiles(for: .singbox)
        var root = try singboxJSON.map(SingboxParser.configuration) ?? [:]
        var route = root["route"] as? [String: Any] ?? [:]
        var outbounds = root["outbounds"] as? [[String: Any]] ?? []
        let endpoints = root["endpoints"] as? [[String: Any]] ?? []
        var tags = Set((outbounds + endpoints).compactMap { $0["tag"] as? String })
        var profileTags: [String: String] = [:]
        var aliases: [String: String] = [:]
        var proxyTags: [String] = []

        if singboxJSON == nil {
            let profiles = feed.map { selected in compatible.filter { $0.feed == selected.id || $0.feed.isEmpty } } ?? compatible
            // Reserve group tags first so references resolve even when two share links have the same name.
            for group in groups {
                guard !group.name.isEmpty, tags.insert(group.name).inserted else {
                    throw FlyxMeshError.invalid("Duplicate or empty sing-box policy group name")
                }
            }
            for profile in profiles {
                let tag = uniqueTag(profile.name.isEmpty ? profile.id : profile.name, used: &tags)
                outbounds.append(try outbound(for: profile, tag: tag))
                profileTags[profile.id] = tag
                if aliases[profile.name] == nil { aliases[profile.name] = tag }
                proxyTags.append(tag)
            }
        } else {
            for profile in compatible {
                if tags.contains(profile.name), profile.source == "singbox" || !profile.feed.isEmpty, feed == nil || profile.feed == feed?.id {
                    profileTags[profile.id] = profile.name
                } else if profile.feed.isEmpty {
                    let tag = uniqueTag(profile.name, used: &tags)
                    outbounds.append(try outbound(for: profile, tag: tag))
                    profileTags[profile.id] = tag
                }
            }
            proxyTags = outbounds.filter { !["direct", "block", "dns"].contains($0["type"] as? String ?? "") }
                .compactMap { $0["tag"] as? String }
        }

        let direct = uniqueTag("flyxmesh-direct", used: &tags)
        outbounds.append(["type": "direct", "tag": direct])
        let selectedProfile = config.activeProfile(for: .singbox).flatMap { profileTags[$0.id] }
        let reject = uniqueTag("flyxmesh-reject", used: &tags)
        var needsRejectGroupMember = false
        func resolveTag(_ target: String) -> String? {
            if target == "DIRECT", !tags.contains(target) { return direct }
            if ["REJECT", "REJECT-DROP"].contains(target), !outbounds.contains(where: { $0["tag"] as? String == target }) {
                needsRejectGroupMember = true
                return reject
            }
            if let alias = aliases[target] { return alias }
            return tags.contains(target) ? target : nil
        }

        if singboxJSON == nil {
            for group in groups {
                if group.type == .direct {
                    outbounds.append(["type": "direct", "tag": group.name])
                    continue
                }
                let members = group.members.compactMap(resolveTag)
                guard !members.isEmpty else {
                    throw FlyxMeshError.invalid("No supported members in policy group \(group.name)")
                }
                var out: [String: Any] = ["type": group.type == .urltest ? "urltest" : "selector",
                                          "tag": group.name, "outbounds": members]
                if group.type == .urltest {
                    out["url"] = group.testURL
                    out["interval"] = group.interval.flatMap { $0 > 0 ? "\($0)s" : nil }
                    out["tolerance"] = group.tolerance
                } else {
                    let preferred = config.groupSelections[group.name] ?? group.current
                    if let selected = preferred.flatMap(resolveTag), members.contains(selected) {
                        out["default"] = selected
                    } else if let selectedProfile, members.contains(selectedProfile) {
                        out["default"] = selectedProfile
                    }
                }
                outbounds.append(out)
            }
        } else {
            for index in outbounds.indices where outbounds[index]["type"] as? String == "selector" {
                guard let tag = outbounds[index]["tag"] as? String, let members = outbounds[index]["outbounds"] as? [String] else { continue }
                let preferred = config.groupSelections[tag] ?? selectedProfile
                if let preferred, members.contains(preferred) { outbounds[index]["default"] = preferred }
            }
        }

        // The core needs an outbound tag for a REJECT entry inside a selector.
        if needsRejectGroupMember { outbounds.append(["type": "block", "tag": reject]) }
        try validateGroups(outbounds, tags: Set((outbounds + endpoints).compactMap { $0["tag"] as? String }))
        let originalProxy = proxyTags.first ?? direct
        let requestedGroup = config.selectedGroup.flatMap { requested in
            outbounds.contains { $0["tag"] as? String == requested && ["selector", "urltest", "direct"].contains($0["type"] as? String ?? "") }
                ? requested : nil
        }
        let originalFinal = (route["final"] as? String).flatMap { $0.isEmpty ? nil : $0 } ??
            (root["outbounds"] as? [[String: Any]])?.first?["tag"] as? String
        let global = requestedGroup ?? selectedProfile ?? (tags.contains("节点选择") ? "节点选择" : nil) ??
            originalFinal ?? originalProxy
        guard tags.contains(global) else { throw FlyxMeshError.invalid("Unknown sing-box final or selected outbound") }

        var rules: [[String: Any]] = [
            ["action": "sniff"],
            ["protocol": "dns", "action": "hijack-dns"],
            ["ip_is_private": true, "action": "route", "outbound": direct],
            ["ip_cidr": RuleEngine.privateCIDRs, "action": "route", "outbound": direct],
            ["domain": RuleEngine.localSuffixes, "domain_suffix": RuleEngine.localSuffixes.map { "." + $0 },
             "action": "route", "outbound": direct],
            ["clash_mode": "direct", "action": "route", "outbound": direct],
            ["clash_mode": "global", "action": "route", "outbound": global]
        ]
        for raw in config.customRules where raw.enabled && raw.type != .processName {
            let rule = try raw.normalized()
            rules.append(routeRule(type: rule.type, value: rule.value, action: rule.action, proxy: global, direct: direct))
        }

        var final = originalFinal ?? direct
        if singboxJSON != nil {
            var original = route["rules"] as? [[String: Any]] ?? []
            if config.ruleFallback != .followFeed, let catchAll = original.firstIndex(where: isUnconditionalRoute) {
                original = Array(original.prefix(upTo: catchAll))
            }
            rules.append(contentsOf: original)
            if config.ruleFallback == .followFeed, config.selectedGroup != nil, originalFinal == originalProxy {
                final = global
            }
        } else {
            for raw in feed?.rules ?? [] where raw.type != .processName {
                let rule = try raw.normalized()
                let selected = rule.action == .proxy ? rule.target.flatMap(resolveTag) ?? global : global
                rules.append(routeRule(type: rule.type, value: rule.value, action: rule.action, proxy: selected, direct: direct))
            }
            switch feed?.defaultAction {
            case .proxy: final = feed?.defaultTarget.flatMap(resolveTag) ?? global
            case .reject where config.ruleFallback == .followFeed: rules.append(["action": "reject"])
            case .direct, .reject, nil: final = direct
            }
        }
        switch config.ruleFallback {
        case .proxy: final = global
        case .direct: final = direct
        case .followFeed: break
        }
        guard tags.contains(final) else { throw FlyxMeshError.invalid("Unknown sing-box route final") }

        route["rules"] = rules
        route["final"] = final
        route.removeValue(forKey: "find_process")
        route.removeValue(forKey: "auto_detect_interface")
        route.removeValue(forKey: "default_interface")
        if root["dns"] == nil {
            root["dns"] = ["servers": [["type": "local", "tag": "flyxmesh-dns"]], "final": "flyxmesh-dns"] as [String: Any]
            route["default_domain_resolver"] = "flyxmesh-dns"
        }
        root["route"] = route
        root["outbounds"] = outbounds
        root["log"] = ["level": "warn"]
        root["inbounds"] = [[
            "type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
            "auto_route": true, "strict_route": false, "stack": "mixed"
        ] as [String: Any]]
        root["experimental"] = ["clash_api": [
            "external_controller": "127.0.0.1:\(controllerPort)", "secret": secret, "default_mode": config.mode.rawValue
        ]]
        try SingboxParser.validateFileReferences(root)
        let result = try jsonData(root)
        try SingboxParser.validate(result)
        return (result, profileTags)
    }

    public static func outboundJSON(for profile: ProxyProfile) throws -> Data {
        try jsonData(outbound(for: profile, tag: profile.name))
    }

    private static func outbound(for input: ProxyProfile, tag: String) throws -> [String: Any] {
        let profile = try input.normalized()
        let parsed: [String: Any]?
        if let data = profile.outboundJSON {
            parsed = try jsonObject(data)
        } else if let raw = profile.rawURI {
            parsed = try ShareURIParser.parse(raw).outboundJSON.map(jsonObject)
        } else {
            parsed = nil
        }
        var outbound: [String: Any]
        let protocolName = profile.protocolName
        if let parsed {
            outbound = parsed
        } else {
            switch protocolName {
            case "https", "http":
                outbound = ["type": "http"]
            case "socks", "socks5":
                outbound = ["type": "socks", "version": "5"]
            default:
                throw FlyxMeshError.invalid("A \(protocolName) profile needs its share URI or outbound settings")
            }
        }
        outbound["tag"] = tag
        let address = profile.upstreamIP.isEmpty ? profile.host : profile.upstreamIP
        outbound["server"] = address
        outbound["server_port"] = profile.port
        if ["https", "http", "socks", "socks5"].contains(protocolName) {
            outbound["username"] = profile.username.isEmpty ? nil : profile.username
            outbound["password"] = profile.password.isEmpty ? nil : profile.password
        }
        if protocolName == "https" || outbound["tls"] != nil || !profile.sni.isEmpty {
            var tls = outbound["tls"] as? [String: Any] ?? ["enabled": true]
            if !profile.sni.isEmpty || !profile.upstreamIP.isEmpty { tls["server_name"] = profile.sni.isEmpty ? profile.host : profile.sni }
            if protocolName == "https" { tls["enabled"] = true }
            if profile.insecure { tls["insecure"] = true }
            else { tls.removeValue(forKey: "insecure") }
            outbound["tls"] = tls
        }
        try SingboxParser.validateFileReferences(outbound)
        return outbound
    }

    private static func validateGroups(_ outbounds: [[String: Any]], tags: Set<String>) throws {
        var groups: [String: [String]] = [:]
        for outbound in outbounds where ["selector", "urltest"].contains(outbound["type"] as? String ?? "") {
            guard let tag = outbound["tag"] as? String, let members = outbound["outbounds"] as? [String], !members.isEmpty,
                  members.allSatisfy(tags.contains) else {
                throw FlyxMeshError.invalid("sing-box policy group has no members or references an unknown outbound")
            }
            if let preferred = outbound["default"] as? String, !preferred.isEmpty, !members.contains(preferred) {
                throw FlyxMeshError.invalid("sing-box policy group's default is not a member")
            }
            groups[tag] = members
        }

        // Topologically order selectors and URL tests so self-references and cycles fail before startup.
        var counts: [String: Int] = [:]
        var parents: [String: [String]] = [:]
        var ready: [String] = []
        for (tag, members) in groups {
            let dependencies = Set(members.filter { groups[$0] != nil })
            counts[tag] = dependencies.count
            if dependencies.isEmpty { ready.append(tag) }
            for dependency in dependencies { parents[dependency, default: []].append(tag) }
        }
        var resolved = 0
        while let tag = ready.popLast() {
            resolved += 1
            for parent in parents[tag] ?? [] {
                counts[parent, default: 0] -= 1
                if counts[parent] == 0 { ready.append(parent) }
            }
        }
        guard resolved == groups.count else { throw FlyxMeshError.invalid("sing-box policy groups contain a cycle") }
    }

    private static func isUnconditionalRoute(_ entry: [String: Any]) -> Bool {
        let action = entry["action"] as? String ?? "route"
        return ["route", "reject"].contains(action) && Set(entry.keys).isSubset(of: ["action", "outbound"])
    }

    private static func routeRule(type: RuleType, value: String, action: RuleAction, proxy: String, direct: String) -> [String: Any] {
        var result: [String: Any] = [type.rawValue: [value]]
        if action == .reject {
            result["action"] = "reject"
        } else {
            result["action"] = "route"
            result["outbound"] = action == .proxy ? proxy : direct
        }
        return result
    }

    private static func uniqueTag(_ candidate: String, used: inout Set<String>) -> String {
        let base = candidate.isEmpty ? "node" : candidate
        var tag = base
        var index = 2
        while !used.insert(tag).inserted {
            tag = "\(base)-\(index)"
            index += 1
        }
        return tag
    }
}
