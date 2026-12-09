import Darwin
import Foundation

public enum RuleType: String, Codable, CaseIterable, Sendable {
    case domainSuffix = "domain_suffix"
    case domain
    case domainKeyword = "domain_keyword"
    case ipCIDR = "ip_cidr"
    case processName = "process_name"

    public init?(input: String) {
        switch input.trimmed.lowercased() {
        case "domain_suffix", "domain-suffix", "suffix": self = .domainSuffix
        case "domain", "full": self = .domain
        case "domain_keyword", "domain-keyword", "keyword": self = .domainKeyword
        case "ip_cidr", "ip-cidr", "ip-cidr6", "cidr", "ip": self = .ipCIDR
        case "process_name", "process-name", "process": self = .processName
        default: return nil
        }
    }

    public var label: String { rawValue.uppercased().replacingOccurrences(of: "_", with: "-") }
}

public enum RuleAction: String, Codable, CaseIterable, Sendable {
    case proxy, direct, reject

    public init?(input: String) {
        switch input.trimmed.lowercased() {
        case "proxy", "代理": self = .proxy
        case "direct", "直连": self = .direct
        case "reject", "block", "拒绝": self = .reject
        default: return nil
        }
    }
}

public struct CustomRule: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var type: RuleType
    public var value: String
    public var action: RuleAction
    public var enabled: Bool
    public var target: String?

    public init(id: String = UUID().uuidString, type: RuleType, value: String,
                action: RuleAction, enabled: Bool = true, target: String? = nil) {
        self.id = id
        self.type = type
        self.value = value
        self.action = action
        self.enabled = enabled
        self.target = action == .proxy ? target : nil
    }

    private enum CodingKeys: String, CodingKey { case id, type, value, action, enabled, target }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let type = RuleType(input: try c.decode(String.self, forKey: .type)),
              let action = RuleAction(input: try c.decode(String.self, forKey: .action)) else {
            throw FlyxMeshError.invalid("Invalid rule type or action")
        }
        self.init(id: try c.decodeIfPresent(String.self, forKey: .id) ?? "", type: type,
                  value: try c.decode(String.self, forKey: .value), action: action,
                  enabled: try c.value(.enabled, false), target: try c.decodeIfPresent(String.self, forKey: .target))
    }

    public func normalized() throws -> Self {
        var result = self
        result.value = try normalizedRuleValue(value, type: type)
        let target = target?.trimmed ?? ""
        result.target = nil
        if action == .proxy, !target.isEmpty {
            guard target.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw FlyxMeshError.invalid("无效的目标策略组或出口")
            }
            result.target = target
        }
        return result
    }
}

public struct FeedRule: Codable, Equatable, Sendable {
    public let type: RuleType
    public let value: String
    public let action: RuleAction
    public let target: String?
    public var signature: String { Self.signature(type: type, value: value) }

    public static func signature(type: RuleType, value: String) -> String {
        let canonical = (try? normalizedRuleValue(value, type: type)) ?? value.trimmed
        return "\(type.label),\(canonical)"
    }

    static func canonicalSignature(_ raw: String) -> String? {
        let parts = raw.split(separator: ",", maxSplits: 1)
        guard parts.count == 2, let type = RuleType(input: String(parts[0])) else { return nil }
        return signature(type: type, value: String(parts[1]))
    }

    public init(type: RuleType, value: String, action: RuleAction, target: String? = nil) {
        self.type = type
        self.value = value
        self.action = action
        self.target = target
    }

    public func normalized() throws -> Self {
        try Self(type: type, value: normalizedRuleValue(value, type: type), action: action, target: target)
    }
}

func canonicalHost(_ host: String) -> String {
    let host = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    return host.hasSuffix(".") ? String(host.dropLast()) : host
}

func validHost(_ host: String) -> Bool {
    if IPAddress(host) != nil { return true }
    guard !host.isEmpty, host.utf8.count <= 253 else { return false }
    return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
        !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
    }
}

private func normalizedRuleValue(_ value: String, type: RuleType) throws -> String {
    let raw = value.trimmed
    let error = FlyxMeshError.invalid("Invalid \(type.label) rule value")
    guard !raw.isEmpty else { throw error }
    switch type {
    case .domain, .domainSuffix:
        var host = raw
        if raw.contains("://"), let parsed = URLComponents(string: raw)?.host, !parsed.isEmpty {
            host = parsed
        } else if !raw.contains("://") {
            host = String(raw.prefix { $0 != "/" })
        }
        if !host.hasPrefix("["), host.filter({ $0 == ":" }).count == 1 {
            host = String(host.prefix { $0 != ":" })
        }
        host = canonicalHost(host)
        if type == .domainSuffix {
            if host.hasPrefix("*.") { host.removeFirst(2) }
            if host.hasPrefix(".") { host.removeFirst() }
        }
        guard IPAddress(host) == nil, validHost(host) else { throw error }
        return host
    case .domainKeyword:
        let keyword = raw.lowercased()
        guard keyword.utf8.count <= 128, keyword.rangeOfCharacter(from: CharacterSet(charactersIn: " \t\r\n,/")) == nil else {
            throw error
        }
        return keyword
    case .ipCIDR:
        guard let prefix = IPPrefix(raw.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) else { throw error }
        return prefix.description
    case .processName:
        // Preserve desktop backup rules. The iOS packet tunnel has no process-name match.
        guard raw != ".", raw != "..", raw.unicodeScalars.count <= 128,
              raw.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\,:")) == nil,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { throw error }
        return raw
    }
}

struct IPAddress: Equatable {
    let bytes: [UInt8]

    init?(_ host: String) {
        guard !host.utf8.contains(0) else { return nil }
        for (family, count) in [(AF_INET, 4), (AF_INET6, 16)] {
            var bytes = [UInt8](repeating: 0, count: count)
            if inet_pton(family, host, &bytes) == 1 {
                self.bytes = bytes
                return
            }
        }
        return nil
    }

    init(bytes: [UInt8]) { self.bytes = bytes }

    var unmapped: Self {
        if bytes.count == 16, bytes.prefix(12).elementsEqual([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255]) {
            return Self(bytes: Array(bytes.suffix(4)))
        }
        return self
    }

    var description: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        _ = inet_ntop(bytes.count == 4 ? AF_INET : AF_INET6, bytes, &buffer, socklen_t(buffer.count))
        return String(cString: buffer)
    }
}

struct IPPrefix {
    let network: IPAddress
    let length: Int

    init?(_ value: String) {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), var address = IPAddress(String(parts[0])) else { return nil }
        if parts.count == 1 { address = address.unmapped }
        let bitCount = address.bytes.count * 8
        if parts.count == 2 {
            guard !parts[1].isEmpty, parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
                  let bits = Int(parts[1]), (0...bitCount).contains(bits) else { return nil }
            length = bits
        } else {
            length = bitCount
        }
        network = IPAddress(bytes: Self.mask(address.bytes, length: length))
    }

    var description: String { "\(network.description)/\(length)" }

    func contains(_ address: IPAddress) -> Bool {
        let candidate = network.bytes.count == 4 ? address.unmapped : address
        return network.bytes.count == candidate.bytes.count &&
            network.bytes == Self.mask(candidate.bytes, length: length)
    }

    private static func mask(_ bytes: [UInt8], length: Int) -> [UInt8] {
        bytes.enumerated().map { offset, byte in
            let bits = min(8, max(0, length - offset * 8))
            return UInt8(truncatingIfNeeded: 0xff << (8 - bits)) & byte
        }
    }
}
