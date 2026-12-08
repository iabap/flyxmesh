import Foundation

public struct RouteDecision: Codable, Equatable, Sendable {
    public enum Layer: String, Codable, Sendable { case protection, mode, custom, feed, fallback }

    public let action: RuleAction
    public let matchedRuleDescription: String
    public let layer: Layer
    public let target: String?
    public let ruleType: RuleType?
    public let ruleValue: String?
    public let ruleID: String?
    public let feedID: String?

    public init(action: RuleAction, matchedRuleDescription: String, layer: Layer, target: String? = nil,
                ruleType: RuleType? = nil, ruleValue: String? = nil, ruleID: String? = nil, feedID: String? = nil) {
        self.action = action
        self.matchedRuleDescription = matchedRuleDescription
        self.layer = layer
        self.target = target
        self.ruleType = ruleType
        self.ruleValue = ruleValue
        self.ruleID = ruleID
        self.feedID = feedID
    }
}

public struct RuleEngine: Sendable {
    public let mode: RoutingMode
    public let customRules: [CustomRule]
    public let feedRules: [FeedRule]
    public let fallback: RuleFallback
    public let feedDefault: RuleAction?
    public let feedDefaultTarget: String?
    private let feedID: String?

    static let localSuffixes = ["localhost", "local"]
    static let privateCIDRs = [
        "0.0.0.0/32", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
        "172.16.0.0/12", "192.168.0.0/16", "::/128", "::1/128", "fc00::/7", "fe80::/10"
    ]
    private static let privateNetworks = privateCIDRs.compactMap(IPPrefix.init)

    public init(mode: RoutingMode = .rule, customRules: [CustomRule] = [], feedRules: [FeedRule] = [],
                fallback: RuleFallback = .followFeed, feedDefault: RuleAction? = nil,
                feedDefaultTarget: String? = nil, feedID: String? = nil) {
        self.mode = mode
        self.customRules = customRules.compactMap { try? $0.normalized() }
        self.feedRules = feedRules.compactMap { try? $0.normalized() }
        self.fallback = fallback
        self.feedDefault = feedDefault
        self.feedDefaultTarget = feedDefaultTarget
        self.feedID = feedID
    }

    public init(config: AppConfig, feed: SubscriptionFeed? = nil) {
        let feed = feed ?? config.activeFeed
        self.init(mode: config.mode, customRules: config.customRules, feedRules: feed?.rules ?? [],
                  fallback: config.ruleFallback, feedDefault: feed?.defaultAction,
                  feedDefaultTarget: feed?.defaultTarget, feedID: feed?.id)
    }

    public func evaluate(host: String, resolvedAddresses: [String] = []) -> RouteDecision {
        let host = canonicalHost(host.trimmed)
        let literal = IPAddress(host)
        let addresses = (literal.map { [$0] } ?? []) + resolvedAddresses.compactMap(IPAddress.init)
        if Self.isLocal(host) || addresses.contains(where: Self.isPrivate) {
            return RouteDecision(action: .direct, matchedRuleDescription: "LAN protection", layer: .protection)
        }
        switch mode {
        case .direct: return RouteDecision(action: .direct, matchedRuleDescription: "Direct mode", layer: .mode)
        case .global: return RouteDecision(action: .proxy, matchedRuleDescription: "Global mode", layer: .mode)
        case .rule: break
        }

        for rule in customRules where rule.enabled && matches(rule.type, rule.value, host, literal, addresses) {
            return RouteDecision(action: rule.action, matchedRuleDescription: "Custom · \(rule.type.label) · \(rule.value)", layer: .custom,
                                 ruleType: rule.type, ruleValue: rule.value, ruleID: rule.id)
        }
        for rule in feedRules where matches(rule.type, rule.value, host, literal, addresses) {
            return RouteDecision(action: rule.action, matchedRuleDescription: "Feed · \(rule.type.label) · \(rule.value)",
                                 layer: .feed, target: rule.target, ruleType: rule.type, ruleValue: rule.value, feedID: feedID)
        }
        switch fallback {
        case .followFeed:
            return RouteDecision(action: feedDefault ?? .direct, matchedRuleDescription: feedDefault == nil ? "Default direct" : "Feed default",
                                 layer: .fallback, target: feedDefaultTarget)
        case .proxy, .direct:
            return RouteDecision(action: fallback == .proxy ? .proxy : .direct,
                                 matchedRuleDescription: "Custom fallback", layer: .fallback)
        }
    }

    static func isLocal(_ host: String) -> Bool {
        localSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static func isPrivate(_ address: IPAddress) -> Bool {
        privateNetworks.contains { $0.contains(address.unmapped) }
    }

    private func matches(_ type: RuleType, _ value: String, _ host: String,
                         _ literal: IPAddress?, _ addresses: [IPAddress]) -> Bool {
        switch type {
        case .domain: return host == value
        case .domainSuffix: return literal == nil && (host == value || host.hasSuffix("." + value))
        case .domainKeyword: return literal == nil && host.contains(value)
        case .ipCIDR:
            guard let prefix = IPPrefix(value) else { return false }
            return addresses.contains(where: prefix.contains)
        case .processName: return false
        }
    }
}
