import Foundation

/// The original profile is kept in memory so a background refresh cannot be
/// mistaken for an edit the user is saving or a new manual profile.
public struct NodeDraft: Sendable {
    public enum Field: String, CaseIterable, Sendable { case host, port, username, password, sni, upstreamIP }

    public let original: ProxyProfile?
    public var node: ProxyProfile
    public var port: String
    public var saveCopy: Bool
    private let initial: ProxyProfile

    public init(_ original: ProxyProfile? = nil) {
        self.original = original
        initial = original ?? ProxyProfile(host: "", port: 443)
        node = initial
        port = String(node.port)
        saveCopy = !(original?.feed.isEmpty ?? true)
    }

    public var dirty: Bool {
        node != initial || port != String(initial.port) || (saveCopy && initial.feed.isEmpty)
    }

    public func isCurrent(in config: AppConfig) -> Bool {
        guard let original else { return true }
        return config.profiles.contains(original)
    }

    public static func canCopy(_ profile: ProxyProfile) -> Bool {
        profile.isCompatible(with: .https)
    }

    public var issues: [Field: String] {
        var issues: [Field: String] = [:]
        if node.host.trimmed.isEmpty {
            issues[.host] = "请填写主机名或 IP 地址。"
        } else if !Self.validAddress(node.host) {
            issues[.host] = "请检查地址，无需协议、端口或路径。"
        }
        let text = port.trimmed
        if !text.utf8.allSatisfy({ (48...57).contains($0) }) || !(1...65535).contains(Int(text) ?? 0) {
            issues[.port] = "请填 1–65535 的整数。"
        }
        if node.username.contains(":") { issues[.username] = "用户名不能含冒号。" }
        if node.username.isEmpty && !node.password.isEmpty { issues[.username] = "请同时填写用户名。" }
        if !node.username.isEmpty && node.password.isEmpty { issues[.password] = "请同时填写密码。" }
        if node.username.rangeOfCharacter(from: .controlCharacters) != nil { issues[.username] = "请移除制表符等控制字符。" }
        if node.password.rangeOfCharacter(from: .controlCharacters) != nil { issues[.password] = "请移除制表符等控制字符。" }
        if !node.sni.trimmed.isEmpty && !Self.validAddress(node.sni) { issues[.sni] = "请填写有效的主机名或 IP。" }
        if !node.upstreamIP.trimmed.isEmpty && IPAddress(node.upstreamIP.trimmed) == nil {
            issues[.upstreamIP] = "请填写 IPv4 或 IPv6 地址。"
        }
        return issues
    }

    @discardableResult
    public func apply(to config: inout AppConfig) throws -> ProxyProfile {
        guard isCurrent(in: config) else { throw FlyxMeshError.invalid("节点已变化，请重新打开。") }
        guard ["", "https"].contains(initial.protocolName), saveCopy || initial.feed.isEmpty else {
            throw FlyxMeshError.invalid("请选择手动 HTTPS 节点，或另存为副本。")
        }
        if saveCopy && (original == nil || !Self.canCopy(initial)) {
            throw FlyxMeshError.invalid("仅可复制无需中转的 HTTPS 节点。")
        }
        let invalid = issues
        if let first = Field.allCases.compactMap({ invalid[$0] }).first { throw FlyxMeshError.invalid(first) }
        var saved = node
        saved.id = saveCopy ? UUID().uuidString : initial.id
        saved.port = Int(port.trimmed) ?? 0
        saved.source = "manual"
        saved.feed = ""
        saved.lineType = saveCopy ? "" : initial.lineType
        saved.protocolName = "https"
        saved.rawURI = nil
        saved.outboundJSON = nil
        saved = try saved.normalized()
        if saveCopy, saved.name == original?.name { saved.name += " · 副本" }
        if let original { try Self.preserveOptions(of: original, in: &saved) }
        if let original, !saveCopy, let index = config.profiles.firstIndex(of: original) {
            config.profiles[index] = saved
        } else {
            guard !config.profiles.contains(where: { $0.id == saved.id }) else {
                throw FlyxMeshError.invalid("节点编号重复，请重新添加。")
            }
            config.profiles.append(saved)
        }
        if config.active.isEmpty, config.activeFeedID == nil { config.activateFeed(nil) }
        return saved
    }

    // The edited fields are authoritative. Keep unrelated TLS and transport
    // options, including Xray pins, without retaining old credentials in a URI.
    private static func preserveOptions(of original: ProxyProfile, in saved: inout ProxyProfile) throws {
        var data = original.outboundJSON
        if let raw = original.rawURI {
            guard let url = URLComponents(string: raw), url.scheme?.lowercased() == "https" else {
                throw FlyxMeshError.invalid("无法保留此节点的 HTTPS 链接设置，请检查原始配置。")
            }
            if data == nil { data = try ShareURIParser.parse(raw).outboundJSON }
            let superseded: Set<String> = ["sni", "peer", "servername", "allowinsecure", "insecure", "skip-cert-verify"]
            let query = (url.percentEncodedQuery ?? "").split(separator: "&").filter { item in
                let name = String(item.prefix(while: { $0 != "=" }))
                return !superseded.contains((name.removingPercentEncoding ?? name).lowercased())
            }.joined(separator: "&")
            let address = saved.host.contains(":") ? "[\(saved.host)]" : saved.host
            saved.rawURI = "https://\(address):\(saved.port)" + (query.isEmpty ? "" : "?" + query)
        }
        guard let data else { return }
        var out = try jsonObject(data)
        if out["server"] != nil { out["server"] = saved.host }
        if out["server_port"] != nil { out["server_port"] = saved.port }
        if out["tag"] != nil { out["tag"] = saved.name }
        out["username"] = saved.username.isEmpty ? nil : saved.username
        out["password"] = saved.password.isEmpty ? nil : saved.password
        if var tls = out["tls"] as? [String: Any] {
            tls["server_name"] = saved.sni.isEmpty ? nil : saved.sni
            tls["insecure"] = saved.insecure ? true : nil
            out["tls"] = tls
        }
        saved.outboundJSON = try jsonData(out)
    }

    private static func validAddress(_ input: String) -> Bool {
        let raw = input.trimmed
        let host = canonicalHost(raw)
        if raw.hasPrefix("[") || raw.hasSuffix("]") {
            return raw.hasPrefix("[") && raw.hasSuffix("]") && IPAddress(String(raw.dropFirst().dropLast())) != nil
        }
        if host.filter({ $0 == "." }).count == 3 && host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            return IPAddress(host) != nil
        }
        return validHost(host)
    }
}
