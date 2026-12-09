import Foundation

public enum SingboxParser {
    public static func parse(_ data: Data) throws -> ParsedSubscription {
        let root = try configuration(data)
        let outbounds = root["outbounds"] as? [[String: Any]] ?? []
        let endpoints = root["endpoints"] as? [[String: Any]] ?? []
        let route = root["route"] as? [String: Any] ?? [:]
        var profiles: [ProxyProfile] = []
        var groups: [PolicyGroup] = []
        var actions: [String: RuleAction] = [:]
        for outbound in outbounds + endpoints {
            guard let tag = outbound["tag"] as? String, let type = outbound["type"] as? String else { continue }
            switch type {
            case "selector", "urltest", "fallback", "direct":
                if type == "direct" { actions[tag] = .direct }
                if let kind = PolicyGroup.Kind(rawValue: type) {
                    groups.append(PolicyGroup(name: tag, type: kind, current: outbound["default"] as? String,
                                              members: outbound["outbounds"] as? [String] ?? [], testURL: outbound["url"] as? String,
                                              tolerance: outbound["tolerance"] as? Int))
                }
            case "block":
                actions[tag] = .reject
            case "dns":
                break
            default:
                if let host = outbound["server"] as? String, let port = outbound["server_port"] as? Int {
                    let tls = outbound["tls"] as? [String: Any] ?? [:]
                    let protocolName = type == "http" && tls["enabled"] as? Bool == true ? "https" : type == "socks" ? "socks5" : type
                    var profile = ProxyProfile(id: stableID(tag), name: tag, host: host, port: port,
                                               sni: tls["server_name"] as? String ?? "",
                                               username: outbound["username"] as? String ?? "",
                                               password: outbound["password"] as? String ?? "",
                                               insecure: tls["insecure"] as? Bool ?? false, source: "singbox",
                                               protocolName: protocolName, outboundJSON: try jsonData(outbound))
                    if !["https", "http", "socks5"].contains(protocolName) { profile.username = "" }
                    profiles.append(try profile.normalized())
                }
            }
        }
        let final = (route["final"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? outbounds.first?["tag"] as? String
        let actionForTag: (String) -> RuleAction = { actions[$0] ?? feedAction($0) }
        let (rules, ruleFinal) = extractedRules(route["rules"] as? [[String: Any]] ?? [], actionForTag: actionForTag)
        let target = ruleFinal ?? final
        let source = try jsonObject(data)
        return ParsedSubscription(name: source["name"] as? String ?? "", profiles: profiles, groups: groups, rules: rules,
                                  defaultAction: target.map(actionForTag), defaultTarget: target)
    }

    public static func validate(_ data: Data) throws {
        _ = try configuration(data)
    }

    static func configuration(_ data: Data) throws -> [String: Any] {
        guard data.count <= 8 << 20 else { throw FlyxMeshError.invalid("sing-box subscription exceeds 8 MiB") }
        let input = try jsonObject(data)
        guard let outbounds = input["outbounds"] as? [[String: Any]], !outbounds.isEmpty else {
            throw FlyxMeshError.invalid("sing-box configuration requires outbounds")
        }
        let root = input.filter { ["outbounds", "endpoints", "route", "dns", "ntp"].contains($0.key) }
        let endpoints = root["endpoints"] as? [[String: Any]]
        let route = root["route"] as? [String: Any]
        guard root["endpoints"] == nil || endpoints != nil,
              root["route"] == nil || route != nil,
              route?["rules"] == nil || route?["rules"] is [[String: Any]],
              route?["rule_set"] == nil || route?["rule_set"] is [[String: Any]] else {
            throw FlyxMeshError.invalid("Invalid sing-box endpoints, routing rules, or rule sets")
        }
        try validateFileReferences(root)
        var tags = Set<String>()
        for outbound in outbounds + (endpoints ?? []) {
            guard let type = outbound["type"] as? String, !type.isEmpty,
                  let tag = outbound["tag"] as? String, !tag.isEmpty, tags.insert(tag).inserted else {
                throw FlyxMeshError.invalid("sing-box outbounds and endpoints require unique nonempty tags and types")
            }
            if let port = outbound["server_port"], (port as? Int).map(validPort) != true {
                throw FlyxMeshError.invalid("Invalid sing-box outbound port")
            }
        }
        return root
    }

    static func validateFileReferences(_ value: Any) throws {
        if let object = value as? [String: Any] {
            for (key, child) in object {
                if key.hasSuffix("_path") || key == "certificate_provider" ||
                    key == "path" && ["hosts", "local"].contains(object["type"] as? String ?? "") {
                    throw FlyxMeshError.invalid("sing-box configuration contains a local file reference")
                }
                if key == "rule_set", let sets = child as? [[String: Any]] {
                    for set in sets {
                        switch set["type"] as? String {
                        case "inline": break
                        case "remote": _ = try subscriptionURL(set["url"] as? String ?? "")
                        default: throw FlyxMeshError.invalid("sing-box configuration contains a local rule set")
                        }
                    }
                }
                try validateFileReferences(child)
            }
        } else if let items = value as? [Any] {
            for item in items { try validateFileReferences(item) }
        }
    }

    private static func extractedRules(_ entries: [[String: Any]], actionForTag: (String) -> RuleAction) -> ([FeedRule], String?) {
        let metadata = Set(["outbound", "action"])
        let domainFields = Set(["domain", "domain_suffix", "domain_keyword"])
        var rules: [FeedRule] = []
        for entry in entries {
            let outbound = entry["outbound"] as? String
            let action = entry["action"] as? String ?? "route"
            guard action == "reject" || action == "route" && outbound != nil else { continue }
            let target = action == "reject" ? "REJECT" : outbound ?? ""
            let fields = Set(entry.keys).subtracting(metadata)
            if fields.isEmpty { return (rules, target) }
            // Multi-field rules that also constrain an IP, protocol or port remain intact in the core config.
            guard fields == ["ip_cidr"] || fields == ["process_name"] || fields.isSubset(of: domainFields) else { continue }
            for key in fields.sorted() {
                guard let type = RuleType(rawValue: key) else { continue }
                let values = entry[key] as? [String] ?? (entry[key] as? String).map { [$0] } ?? []
                for value in values {
                    if let rule = try? FeedRule(type: type, value: value, action: actionForTag(target), target: target).normalized() {
                        rules.append(rule)
                    }
                }
            }
        }
        return (rules, nil)
    }
}

