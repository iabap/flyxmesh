import Foundation

/// Preview and save the same rule. Only the first effective match is promoted.
public struct QuickRulePlan: Sendable {
    public let type: RuleType
    public let value: String
    public let existing: CustomRule?
    public let overriddenCount: Int
    private let rules: [CustomRule]
    private let index: Int?

    public init(host: String, includeSubdomains: Bool, rules: [CustomRule]) throws {
        let canonical = canonicalHost(host.trimmed)
        guard validHost(canonical) else { throw FlyxMeshError.invalid("无法为此地址创建规则。") }
        let type: RuleType = IPAddress(canonical) != nil ? .ipCIDR : (includeSubdomains ? .domainSuffix : .domain)
        let value = try normalizedRuleValue(canonical, type: type)
        let matches = rules.indices.filter { i in
            let rule = rules[i]
            return rule.type == type && (rule.value == value || (try? rule.normalized().value) == value)
        }
        let index = matches.first { rules[$0].enabled } ?? matches.first
        self.rules = rules
        self.index = index
        self.type = type
        self.value = value
        existing = index.map { rules[$0] }
        overriddenCount = type == .domainSuffix ? rules.filter {
            $0.enabled && ($0.type == .domain || $0.type == .domainSuffix) &&
                (($0.type == .domain && $0.value == value) || $0.value.hasSuffix("." + value))
        }.count : 0
    }

    public func unchanged(_ action: RuleAction) -> Bool {
        index == 0 && existing?.enabled == true && existing?.action == action
    }

    public func applying(to current: [CustomRule], action: RuleAction) throws -> [CustomRule] {
        guard current == rules else { throw FlyxMeshError.invalid("规则列表已更新，请重新确认。") }
        guard !unchanged(action) else { return current }
        var next = current
        if let index { next.remove(at: index) }
        let id = existing?.id ?? ""
        let rule = CustomRule(id: id.isEmpty ? UUID().uuidString : id, type: type, value: value,
                              action: action, target: existing?.action == .proxy ? existing?.target : nil)
        next.insert(rule, at: 0)
        return next
    }
}
