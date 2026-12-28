import Foundation

/// Tests the order of saved host / address rules. No resolver, proxy or remote rule set is involved.
public struct RuleCheck: Sendable {
    public struct Hit: Identifiable, Sendable {
        public let index: Int
        public let rule: CustomRule
        public var id: String { rule.id }
    }

    public let host: String
    public let matches: [Hit]
    public let local: Bool
    public var firstEnabled: Hit? { matches.first { $0.rule.enabled } }

    public init(_ input: String, rules: [CustomRule]) throws {
        let raw = input.trimmed
        let invalid = FlyxMeshError.invalid("请输入单个域名、IP 或不含账号密码的 HTTP(S) 网址。")
        let value: String
        if raw.contains("://") {
            guard let name = try? subscriptionURL(raw).host else { throw invalid }
            value = name
        } else {
            value = raw
        }
        let name = canonicalHost(value)
        let literal = IPAddress(name)
        if value.contains("[") || value.contains("]") {
            guard value.lowercased() == "[\(name)]", literal?.bytes.count == 16 else { throw invalid }
        }
        guard validHost(name), literal != nil || !name.allSatisfy({ $0.isNumber || $0 == "." }) else {
            throw invalid
        }
        let addresses = literal.map { [$0] } ?? []
        host = name
        local = RuleEngine.isLocal(name) || addresses.contains(where: RuleEngine.isPrivate)
        matches = rules.enumerated().compactMap { index, entry in
            guard let rule = try? entry.normalized(),
                  RuleEngine.matches(rule.type, rule.value, name, literal, addresses) else { return nil }
            return Hit(index: index, rule: rule)
        }
    }
}
