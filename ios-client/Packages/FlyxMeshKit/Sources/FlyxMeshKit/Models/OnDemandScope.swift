import NetworkExtension

/// The VPN profile, including changes made in Settings or by the widget, is the source of truth.
public enum OnDemandScope: String, Sendable {
    case off, all, wifi, cellular, custom

    public static let options: [Self] = [.off, .all, .wifi, .cellular]

    public var title: String {
        switch self {
        case .off: "关闭"
        case .all: "所有网络"
        case .wifi: "仅 Wi-Fi"
        case .cellular: "仅蜂窝网络"
        case .custom: "自定义规则"
        }
    }

    public init(enabled: Bool, rules: [NEOnDemandRule]?) {
        guard enabled else { self = .off; return }
        guard let rules, let first = rules.first, first.action == .connect,
              rules.allSatisfy({ $0.dnsSearchDomainMatch == nil && $0.dnsServerAddressMatch == nil &&
                  $0.ssidMatch == nil && $0.probeURL == nil }),
              rules.count == 1 || (rules.count == 2 && rules[1].action == .ignore && rules[1].interfaceTypeMatch == .any)
        else { self = .custom; return }
        switch first.interfaceTypeMatch {
        case .any: self = .all
        case .wiFi: self = .wifi
        #if os(iOS)
        case .cellular: self = .cellular
        #endif
        default: self = .custom
        }
    }

    public var rules: [NEOnDemandRule]? {
        let connect = NEOnDemandRuleConnect()
        switch self {
        case .off: return []
        case .all: return [connect]
        case .wifi: connect.interfaceTypeMatch = .wiFi
        case .cellular:
            #if os(iOS)
            connect.interfaceTypeMatch = .cellular
            #else
            return nil
            #endif
        case .custom: return nil
        }
        // A different interface should neither start a tunnel nor tear down an existing session.
        return [connect, NEOnDemandRuleIgnore()]
    }
}
