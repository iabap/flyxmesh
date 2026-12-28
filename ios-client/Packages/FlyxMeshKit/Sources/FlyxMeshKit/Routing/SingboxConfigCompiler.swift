import Foundation

public enum SingboxConfigCompiler {
    public static func compile(config: AppConfig, singboxJSON: Data? = nil, feed: SubscriptionFeed? = nil,
                               controllerPort: Int = 9090, secret: String = UUID().uuidString) throws -> Data {
        try compileWithProxyTags(config: config, singboxJSON: singboxJSON, feed: feed,
                                 controllerPort: controllerPort, secret: secret).configuration
    }

    public static func compileWithProxyTags(config: AppConfig, singboxJSON: Data? = nil, feed: SubscriptionFeed? = nil,
                                            controllerPort: Int = 9090,
                                            secret: String = UUID().uuidString)
        throws -> (configuration: Data, proxyTags: [String: String]) {
        let compiled = try compileWithControlTargets(config: config, singboxJSON: singboxJSON, feed: feed,
                                                      controllerPort: controllerPort, secret: secret)
        return (compiled.configuration, compiled.proxyTags)
    }

    public static func compileWithControlTargets(config: AppConfig, singboxJSON: Data? = nil, feed: SubscriptionFeed? = nil,
                               controllerPort: Int = 9090, secret: String = UUID().uuidString)
        throws -> (configuration: Data, proxyTags: [String: String], groupTargets: [String: GroupControlTarget]) {
        guard validPort(controllerPort), !secret.trimmed.isEmpty else {
            throw FlyxMeshError.invalid("The loopback Clash API requires a valid port and secret")
        }
        let feed = feed ?? config.activeFeed
        if let feed, singboxJSON == nil { try config.validateRelayFilters(in: feed) }
        let groups = feed.map { config.groups(for: .singbox, feed: $0) } ?? []
        let compatible = config.profiles(for: .singbox, overriding: feed).filter { $0.feed == (feed?.id ?? "") }
        var root = try singboxJSON.map(SingboxParser.configuration) ?? [:]
        var route = root["route"] as? [String: Any] ?? [:]
        var outbounds = root["outbounds"] as? [[String: Any]] ?? []
        var endpoints = root["endpoints"] as? [[String: Any]] ?? []
        let policyTypes = ["selector", "urltest", "fallback", "direct", "block", "dns"]
        let groupNames = Set(outbounds.filter { policyTypes.contains($0["type"] as? String ?? "") }
            .compactMap { $0["tag"] as? String }).union(feed?.groupNames ?? [])
        let matcher = NodeExclusionMatcher(feed?.excludeKeywords ?? [])
        let excluded = Set((outbounds + endpoints).compactMap { $0["tag"] as? String }.filter {
            matcher.excludes($0, protecting: groupNames)
        })
        var relays = RelayFilter(excluded: excluded)
        for entry in outbounds {
            if let name = entry["tag"] as? String, let members = entry["outbounds"] as? [String] {
                relays.addGroup(name, members: members)
            }
        }
        try relays.validate((outbounds + endpoints).map { ($0["tag"] as? String, $0["detour"] as? String) })
        outbounds.removeAll { ($0["tag"] as? String).map(excluded.contains) == true }
        endpoints.removeAll { ($0["tag"] as? String).map(excluded.contains) == true }
        if root["endpoints"] != nil { root["endpoints"] = endpoints }
        var tags = Set((outbounds + endpoints).compactMap { $0["tag"] as? String })
        var profileTags: [String: String] = [:]
        var aliases: [String: String] = [:]
        var proxyTags: [String] = []

        if singboxJSON == nil {
            // Reserve group tags first so references resolve even when two share links have the same name.
            for group in groups {
                guard !group.name.isEmpty, tags.insert(group.name).inserted else {
                    throw FlyxMeshError.invalid("Duplicate or empty sing-box policy group name")
                }
            }
            for profile in compatible {
                let tag = uniqueTag(profile.name.isEmpty ? profile.id : profile.name, used: &tags)
                outbounds.append(try outbound(for: profile, tag: tag))
                profileTags[profile.id] = tag
                if aliases[profile.name] == nil { aliases[profile.name] = tag }
                proxyTags.append(tag)
            }
        } else {
            for profile in compatible {
                if tags.contains(profile.name) { profileTags[profile.id] = profile.name }
            }
            proxyTags = outbounds.filter { !["direct", "block", "dns"].contains($0["type"] as? String ?? "") }
                .compactMap { $0["tag"] as? String }
        }

        let direct = uniqueTag("flyxmesh-direct", used: &tags)
        outbounds.append(["type": "direct", "tag": direct])
        let selectedProfile = config.activeProfile(for: .singbox, feed: feed, sourceID: feed?.id ?? "").flatMap { profileTags[$0.id] }
        let reject = uniqueTag("flyxmesh-reject", used: &tags)
        var needsRejectGroupMember = false
        func resolveTag(_ target: String) -> String? {
            if target == "DIRECT", !tags.contains(target) { return direct }
            if ["COMPATIBLE", "PASS", "PASS-RULE"].contains(target), !tags.contains(target) { return direct }
            if ["REJECT", "REJECT-DROP"].contains(target), !outbounds.contains(where: { $0["tag"] as? String == target }) {
                needsRejectGroupMember = true
                return reject
            }
            if let alias = aliases[target] { return alias }
            return tags.contains(target) ? target : nil
        }

        var groupTargets: [String: GroupControlTarget] = [:]
        var automaticOutbounds: [[String: Any]] = []
        func controlledGroup(_ original: [String: Any], name: String, kind: String, members: [String],
                             mappings: [String: String], defaultMember: String?) -> [String: Any] {
            let pinned = config.groupSelections[name].flatMap { mappings[$0] }
            if kind == "urltest" {
                // The Clash API can switch selectors. Keep the same route tag and preserve
                // the original automatic policy behind a member of that selector.
                let automatic = uniqueTag("flyxmesh-auto-" + stableID(name), used: &tags)
                var urltest = original
                urltest["tag"] = automatic
                automaticOutbounds.append(urltest)
                groupTargets[name] = GroupControlTarget(members: mappings, automaticMember: automatic, automaticGroup: automatic)
                var selector: [String: Any] = ["type": "selector", "tag": name,
                                               "outbounds": [automatic] + members, "default": pinned ?? automatic]
                selector["interrupt_exist_connections"] = original["interrupt_exist_connections"]
                return selector
            }
            let automatic = kind == "fallback" ? defaultMember ?? members.first : nil
            groupTargets[name] = GroupControlTarget(members: mappings, automaticMember: automatic)
            var selector = original
            selector["type"] = "selector"
            if let preferred = pinned ?? defaultMember ?? automatic, members.contains(preferred) {
                selector["default"] = preferred
            }
            return selector
        }

        if singboxJSON == nil {
            for group in groups {
                if group.type == .direct {
                    outbounds.append(["type": "direct", "tag": group.name])
                    continue
                }
                var mappings: [String: String] = [:]
                let members = group.members.compactMap { member in
                    let tag = resolveTag(member)
                    mappings[member] = tag
                    return tag
                }
                guard !members.isEmpty else {
                    throw FlyxMeshError.invalid("No supported members in policy group \(group.name)")
                }
                var outbound: [String: Any] = ["type": group.type.rawValue, "tag": group.name, "outbounds": members]
                if group.type == .urltest {
                    outbound["url"] = group.testURL
                    outbound["interval"] = group.interval.flatMap { $0 > 0 ? "\($0)s" : nil }
                    outbound["tolerance"] = group.tolerance
                }
                outbounds.append(controlledGroup(outbound, name: group.name, kind: group.type.rawValue, members: members,
                                                 mappings: mappings, defaultMember: group.current.flatMap { mappings[$0] }))
            }
        } else {
            for index in outbounds.indices {
                let outbound = outbounds[index]
                guard let type = outbound["type"] as? String, ["selector", "urltest", "fallback"].contains(type),
                      let tag = outbound["tag"] as? String, let originalMembers = outbound["outbounds"] as? [String] else { continue }
                let remaining = originalMembers.filter { !excluded.contains($0) }
                let members = remaining.isEmpty && !originalMembers.isEmpty ? [direct] : remaining
                let preferred = (config.selectedGroup != nil || groups.isEmpty ? selectedProfile : nil)
                    ?? outbound["default"] as? String
                var mappings = members.reduce(into: [String: String]()) { $0[$1] = $1 }
                if members == [direct] { mappings["DIRECT"] = direct }
                var filtered = outbound
                filtered["outbounds"] = members
                if let saved = filtered["default"] as? String, !members.contains(saved) {
                    filtered.removeValue(forKey: "default")
                }
                outbounds[index] = controlledGroup(filtered, name: tag, kind: type, members: members,
                                                  mappings: mappings, defaultMember: preferred)
            }
        }
        outbounds.append(contentsOf: automaticOutbounds)

        // The core needs an outbound tag for a REJECT entry inside a selector.
        if needsRejectGroupMember { outbounds.append(["type": "block", "tag": reject]) }
        try validateGroups(outbounds, tags: Set((outbounds + endpoints).compactMap { $0["tag"] as? String }))
        let originalProxy = proxyTags.first ?? direct
        let requestedGroup = config.selectedGroup.flatMap { requested in
            outbounds.contains { $0["tag"] as? String == requested && ["selector", "urltest", "direct"].contains($0["type"] as? String ?? "") }
                ? requested : nil
        }
        let requestedFinal = (route["final"] as? String).flatMap { $0.isEmpty ? nil : $0 } ??
            (root["outbounds"] as? [[String: Any]])?.first?["tag"] as? String
        let originalFinal = requestedFinal.flatMap { excluded.contains($0) ? nil : $0 }
        let policy = config.primaryPolicyGroup(in: groups, feed: feed)?.name
        let global = requestedGroup ?? policy ?? selectedProfile ?? originalFinal ?? originalProxy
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
            let exit = rule.target.map { aliases[$0] ?? $0 }.flatMap { tags.contains($0) ? $0 : nil } ?? global
            rules.append(routeRule(type: rule.type, value: rule.value, action: rule.action, proxy: exit, direct: direct))
        }

        var final = originalFinal ?? (requestedFinal == nil ? direct : global)
        if singboxJSON != nil {
            var original = route["rules"] as? [[String: Any]] ?? []
            if config.ruleFallback != .followFeed, let catchAll = original.firstIndex(where: isUnconditionalRoute) {
                original = Array(original.prefix(upTo: catchAll))
            }
            let disabled = config.disabledFeedRuleSignatures(in: feed)
            rules.append(contentsOf: original.compactMap { entry in
                guard var entry = strippingDisabledMatches(entry, disabled: disabled) else { return nil }
                if let outbound = entry["outbound"] as? String, excluded.contains(outbound) { entry["outbound"] = global }
                return entry
            })
            if config.ruleFallback == .followFeed, config.selectedGroup != nil, originalFinal == originalProxy {
                final = global
            }
        } else {
            for raw in config.enabledFeedRules(in: feed) where raw.type != .processName {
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
        return (result, profileTags, groupTargets)
    }

    public static func outboundJSON(for profile: ProxyProfile) throws -> Data {
        try jsonData(outbound(for: profile, tag: profile.name))
    }

    /// Materialize just the selected relay chain. An unresolved member or a
    /// cycle must fail closed instead of sending a probe to the exit directly.
    public static func diagnosticOutbounds(for profile: ProxyProfile, catalog: ActiveNodeCatalog,
                                           liveMembers: [String: String] = [:]) throws -> Data {
        let config = catalog.config
        guard config.engine == .singbox, catalog.node(id: profile.id) == profile else {
            throw FlyxMeshError.invalid("节点已变化，请重新检测。")
        }
        if !profile.isStandalone, let feed = config.activeFeed { try config.validateRelayFilters(in: feed) }
        var outbounds: [[String: Any]] = []
        var seen = Set<String>()
        var current = profile
        while true {
            guard seen.insert(current.id).inserted, outbounds.count < 32 else {
                throw FlyxMeshError.invalid("中转链路循环或过长。")
            }
            let tag = outbounds.isEmpty ? "proxy" : "hop-\(outbounds.count)"
            var row = try outbound(for: current, tag: tag)
            guard let reference = row["detour"] ?? row["dialer-proxy"] else {
                outbounds.append(row)
                break
            }
            guard var name = reference as? String, !name.trimmed.isEmpty else {
                throw FlyxMeshError.invalid("节点的中转设置无效。")
            }
            var groups = Set<String>()
            while let group = catalog.groupsByName[name] {
                if group.type == .direct { name = "DIRECT"; break }
                guard groups.insert(name).inserted else { throw FlyxMeshError.invalid("中转策略组存在循环。") }
                guard let member = config.selectedMember(in: group, liveMembers: liveMembers) else {
                    throw FlyxMeshError.invalid("请先为中转策略组选择可用节点。")
                }
                name = member
            }
            let next = "hop-\(outbounds.count + 1)"
            row["dialer-proxy"] = nil
            row["detour"] = next
            outbounds.append(row)
            if let relay = catalog.member(named: name) {
                current = relay
            } else if ["DIRECT", "COMPATIBLE", "PASS"].contains(name), outbounds.count < 32 {
                outbounds.append(["tag": next, "type": "direct"])
                break
            } else {
                throw FlyxMeshError.invalid("找不到可用的中转节点，请检查订阅和节点过滤设置。")
            }
        }
        return try JSONSerialization.data(withJSONObject: outbounds)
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

    private static func strippingDisabledMatches(_ entry: [String: Any], disabled: Set<String>) -> [String: Any]? {
        guard !disabled.isEmpty else { return entry }
        var filtered = entry
        if entry["invert"] as? Bool == true {
            var positive = entry
            positive.removeValue(forKey: "invert")
            guard let remaining = strippingDisabledMatches(positive, disabled: disabled),
                  NSDictionary(dictionary: remaining).isEqual(to: positive) else { return nil }
            return entry
        }
        if entry["type"] as? String == "logical", let children = entry["rules"] as? [[String: Any]] {
            let kept = children.compactMap { strippingDisabledMatches($0, disabled: disabled) }
            guard !kept.isEmpty, kept.count == children.count || entry["mode"] as? String == "or" else { return nil }
            filtered["rules"] = kept
        }
        let domainTypes: [RuleType] = [.domain, .domainSuffix, .domainKeyword]
        var removedDomainField = false
        for type in RuleType.allCases {
            let key = type.rawValue
            let values = entry[key] as? [String] ?? (entry[key] as? String).map { [$0] } ?? []
            let remaining = values.filter { !disabled.contains(FeedRule.signature(type: type, value: $0)) }
            guard remaining.count != values.count else { continue }
            if remaining.isEmpty {
                guard domainTypes.contains(type) else { return nil }
                filtered.removeValue(forKey: key)
                removedDomainField = true
            } else {
                filtered[key] = remaining
            }
        }
        if removedDomainField && !domainTypes.contains(where: { filtered[$0.rawValue] != nil }) { return nil }
        return filtered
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
