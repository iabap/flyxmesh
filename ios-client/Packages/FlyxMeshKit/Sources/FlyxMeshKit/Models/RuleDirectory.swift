import Foundation

/// Compute equal-match warnings once per edit. Indices refer to the current, unfiltered list.
public struct RulePlacement: Sendable {
    public let index: Int?
    private var first: [String: Int] = [:]

    public init(rules: [CustomRule], editingID: String?) {
        index = editingID == nil ? rules.count : rules.firstIndex { $0.id == editingID }
        for (i, rule) in rules.enumerated() where rule.enabled && i != index {
            let key = FeedRule.signature(type: rule.type, value: rule.value)
            if first[key] == nil { first[key] = i }
        }
    }

    public func equivalent(type: RuleType, value: String) -> Int? {
        guard let canonical = try? normalizedRuleValue(value, type: type) else { return nil }
        return first["\(type.label),\(canonical)"]
    }

    public static func applying(_ rule: CustomRule, to rules: [CustomRule], editing: Bool, pin: Bool) throws -> [CustomRule] {
        let saved = try rule.normalized()
        let index = rules.firstIndex { $0.id == saved.id }
        guard editing == (index != nil) else {
            throw FlyxMeshError.invalid("规则列表已变更，请重新选择。")
        }
        var result = rules
        if let index { result.remove(at: index) }
        result.insert(saved, at: pin ? 0 : index ?? result.endIndex)
        return result
    }
}

/// A read-only index. Positions always refer to the full, unsorted rule list.
/// Only identical match types and normalized values are marked as overrides.
public struct RuleDirectory: Sendable {
    public enum Filter: String, CaseIterable, Sendable {
        case all = "全部"
        case proxy = "代理"
        case direct = "直连"
        case reject = "拒绝"
        case disabled = "已停用"
        case overridden = "已覆写"
    }

    public struct Row: Identifiable, Sendable {
        public let id: String
        public let index: Int
        public let rule: FeedRule
        public let enabled: Bool
        public let overriddenBy: Int?
        public let editableOverride: CustomRule?
        fileprivate let action: Filter
        fileprivate let searchText: String
    }

    public struct Selection: Sendable {
        public let rows: [Row]
        public let counts: [Filter: Int]
    }

    public let rows: [Row]

    public init(custom: [CustomRule], subscription: [FeedRule]? = nil, disabled: Set<String> = []) {
        var firstEnabled: [String: Int] = [:]
        var firstCustom: [String: Int] = [:]
        var entries: [Row] = []
        entries.reserveCapacity(subscription?.count ?? custom.count)
        for (index, rule) in custom.enumerated() {
            let key = FeedRule.signature(type: rule.type, value: rule.value)
            if subscription == nil {
                let entry = FeedRule(type: rule.type, value: rule.value, action: rule.action, target: rule.target)
                entries.append(Self.row(id: rule.id, index: index, rule: entry, enabled: rule.enabled,
                                        overriddenBy: rule.enabled ? firstEnabled[key] : nil))
            }
            if firstCustom[key] == nil { firstCustom[key] = index }
            if rule.enabled, firstEnabled[key] == nil { firstEnabled[key] = index }
        }
        if let subscription {
            for (index, rule) in subscription.enumerated() {
                let key = rule.signature
                let match = firstEnabled[key] ?? firstCustom[key]
                entries.append(Self.row(id: "feed.\(index)", index: index, rule: rule,
                                        enabled: !disabled.contains(key), overriddenBy: firstEnabled[key],
                                        editableOverride: match.map { custom[$0] }))
            }
        }
        rows = entries
    }

    private static func row(id: String, index: Int, rule: FeedRule, enabled: Bool, overriddenBy: Int?,
                            editableOverride: CustomRule? = nil) -> Row {
        let type: String = switch rule.type {
        case .domain: "完整域名"
        case .domainSuffix: "域名后缀"
        case .domainKeyword: "域名关键词"
        case .ipCIDR: "IP 网段"
        case .processName: "进程名"
        }
        let action: Filter = switch rule.action {
        case .proxy: .proxy
        case .direct: .direct
        case .reject: .reject
        }
        let text = [rule.type.label, type, rule.value, rule.action.rawValue, action.rawValue, rule.target ?? ""]
            .joined(separator: " ").lowercased()
        return Row(id: id, index: index, rule: rule, enabled: enabled, overriddenBy: overriddenBy,
                   editableOverride: editableOverride, action: action, searchText: text)
    }

    public func select(query: String = "", filter: Filter = .all, exact: RouteDecision? = nil) -> Selection {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        var counts: [Filter: Int] = [:]
        var result: [Row] = []
        for row in rows {
            if let exact {
                guard row.rule.type == exact.ruleType, row.rule.value == exact.ruleValue else { continue }
            } else if !words.allSatisfy({ row.searchText.contains($0) }) {
                continue
            }
            counts[.all, default: 0] += 1
            counts[row.action, default: 0] += 1
            if !row.enabled { counts[.disabled, default: 0] += 1 }
            if row.overriddenBy != nil { counts[.overridden, default: 0] += 1 }
            if filter == .all || filter == row.action || (filter == .disabled && !row.enabled) ||
                (filter == .overridden && row.overriddenBy != nil) {
                result.append(row)
            }
        }
        return Selection(rows: result, counts: counts)
    }
}
