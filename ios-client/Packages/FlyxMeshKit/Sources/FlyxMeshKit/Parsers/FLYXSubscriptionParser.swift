import Foundation

public struct ParsedSubscription: Equatable, Sendable {
    public var name: String
    public var profiles: [ProxyProfile]
    public var meta: SubscriptionMeta?
    public var groups: [PolicyGroup]
    public var rules: [FeedRule]
    public var defaultAction: RuleAction?
    public var defaultTarget: String?

    public init(name: String = "", profiles: [ProxyProfile] = [], meta: SubscriptionMeta? = nil,
                groups: [PolicyGroup] = [], rules: [FeedRule] = [], defaultAction: RuleAction? = nil,
                defaultTarget: String? = nil) {
        self.name = name
        self.profiles = profiles
        self.meta = meta
        self.groups = groups
        self.rules = rules
        self.defaultAction = defaultAction
        self.defaultTarget = defaultTarget
    }
}

public enum FLYXSubscriptionParser {
    public static func parse(_ data: Data, headers: [String: String] = [:]) throws -> ParsedSubscription {
        guard data.count <= 2 << 20 else { throw FlyxMeshError.invalid("FLYX subscription exceeds 2 MiB") }
        let root = try jsonObject(data)
        if let version = root["version"], (version as? Int) != 1 {
            throw FlyxMeshError.invalid("Unsupported FLYX subscription version")
        }
        guard let nodes = (root["nodes"] ?? root["profiles"]) as? [[String: Any]] else {
            throw FlyxMeshError.invalid("FLYX subscription is missing its nodes")
        }
        let profiles = try nodes.map { node in
            var node = node
            if node["host"] == nil { node["host"] = node["server"] }
            var profile = try JSONDecoder().decode(ProxyProfile.self, from: jsonData(node)).normalized()
            profile.source = "flyx"
            if profile.id.isEmpty {
                profile.id = stableID([profile.host, String(profile.port), profile.sni, profile.username].joined(separator: "\0"))
            }
            return profile
        }
        var meta: SubscriptionMeta?
        if let object = root["subscription"] as? [String: Any] {
            meta = try JSONDecoder().decode(SubscriptionMeta.self, from: jsonData(object))
        }
        if let notices = root["notices"] as? [String], !notices.isEmpty {
            var value = meta ?? SubscriptionMeta()
            value.notices = (value.notices ?? []) + notices
            meta = value
        }
        let rawRules = root["rules"]
        let (rules, final) = parseFeedRules(rawRules as? [Any] ?? (rawRules as? String)?.components(separatedBy: .newlines) ?? [])
        let target = final ?? root["rule_fallback"] as? String ?? root["default_action"] as? String
        return ParsedSubscription(name: root["name"] as? String ?? "", profiles: profiles,
                                  meta: withHeaders(meta, headers: headers), rules: rules,
                                  defaultAction: target.flatMap { $0.isEmpty ? nil : feedAction($0) },
                                  defaultTarget: target)
    }

    public static func withHeaders(_ meta: SubscriptionMeta?, headers: [String: String]) -> SubscriptionMeta? {
        var result = meta ?? SubscriptionMeta()
        let quotaFields: [String: WritableKeyPath<SubscriptionMeta, Int64?>] = [
            "upload": \.uploadBytes, "download": \.downloadBytes, "total": \.totalBytes, "expire": \.expireTime
        ]
        for (key, value) in headers where key.caseInsensitiveCompare("Subscription-Userinfo") == .orderedSame {
            for entry in value.split(whereSeparator: { $0 == ";" || $0 == "," }) {
                let parts = entry.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, let field = quotaFields[String(parts[0]).trimmed.lowercased()],
                      result[keyPath: field] == nil, let quota = Int64(String(parts[1]).trimmed), quota >= 0 else { continue }
                result[keyPath: field] = quota
            }
        }
        if (result.updateIntervalHours ?? 0) <= 0,
           let raw = headers.first(where: { $0.key.caseInsensitiveCompare("Profile-Update-Interval") == .orderedSame })?.value,
           let hours = Double(raw.trimmed), hours > 0, hours.isFinite {
            result.updateIntervalHours = hours
        }
        if quotaFields.values.allSatisfy({ result[keyPath: $0] == nil }),
           (result.updateIntervalHours ?? 0) == 0, (result.notices ?? []).isEmpty { return nil }
        return result
    }
}

func feedAction(_ target: String) -> RuleAction {
    switch target.trimmed.lowercased() {
    case "reject", "reject-drop", "block", "拒绝": return .reject
    case "direct", "直连": return .direct
    default: return .proxy
    }
}

func parseFeedRules(_ entries: [Any], actionForTarget: (String) -> RuleAction = feedAction) -> ([FeedRule], String?) {
    var rules: [FeedRule] = []
    var final: String?
    for entry in entries {
        let kind: String
        let value: String
        let target: String
        if let text = entry as? String {
            let parts = text.split(separator: ",", omittingEmptySubsequences: false).map { String($0).trimmed }
            guard parts.count >= 2 else { continue }
            kind = parts[0]
            if ["MATCH", "FINAL"].contains(kind.uppercased()) {
                final = parts[1]
                break
            }
            guard parts.count >= 3 else { continue }
            value = parts[1]
            target = parts[2]
        } else if let object = entry as? [String: Any],
                  let match = object["type"] as? String, let action = (object["target"] ?? object["action"]) as? String {
            if object["enabled"] as? Bool == false { continue }
            kind = match
            target = action
            if ["MATCH", "FINAL"].contains(kind.uppercased()) {
                final = target
                break
            }
            value = object["value"] as? String ?? ""
        } else {
            continue
        }
        guard let type = RuleType(input: kind), !target.isEmpty,
              let rule = try? FeedRule(type: type, value: value, action: actionForTarget(target), target: target).normalized() else { continue }
        rules.append(rule)
    }
    return (rules, final)
}

func subscriptionURL(_ input: String) throws -> URLComponents {
    let value = input.trimmed
    let authority = value.components(separatedBy: "://").dropFirst().first?.prefix { !"/?#".contains($0) }
    guard !value.contains("\\"), !value.unicodeScalars.contains(where: {
        $0.properties.isWhitespace || $0.properties.generalCategory == .control
    }),
          let authority, !authority.hasSuffix(":"),
          var url = URLComponents(string: value),
          let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
          let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
          url.port.map(validPort) ?? true, url.url != nil else {
        throw FlyxMeshError.invalid("Expected an HTTP(S) subscription URL without user credentials")
    }
    url.scheme = scheme
    url.fragment = nil
    return url
}

func isFLYXURL(_ url: URLComponents) -> Bool {
    url.queryItems?.first(where: { $0.name == "format" })?.value?.lowercased() == "pxlocal" ||
        url.path.contains("/open_api/sub/") || url.path.contains("/open_api/static-proxy-sub/")
}

func flyxURL(_ components: URLComponents, format: String) -> URLComponents {
    var result = components
    // The server uses Go's application/x-www-form-urlencoded query rules.
    // URLComponents.queryItems can rewrite an encoded plus as a bare plus.
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    func decode(_ part: Substring) -> String? {
        part.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }
    func encode(_ part: String) -> String {
        (part.addingPercentEncoding(withAllowedCharacters: allowed) ?? "").replacingOccurrences(of: "%20", with: "+")
    }
    var query: [(name: String, value: String)] = []
    for item in (components.percentEncodedQuery ?? "").split(separator: "&") {
        let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let key = parts.first.flatMap(decode), key != "format",
              let value = decode(parts.count == 2 ? parts[1] : "") else { continue }
        query.append((key, value))
    }
    query.append(("format", format))
    result.percentEncodedQuery = query.enumerated().sorted {
        let left = $0.element.name.utf8, right = $1.element.name.utf8
        return left.elementsEqual(right) ? $0.offset < $1.offset : left.lexicographicallyPrecedes(right)
    }.map { "\(encode($0.element.name))=\(encode($0.element.value))" }.joined(separator: "&")
    return result
}
