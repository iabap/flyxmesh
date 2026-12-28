import Foundation

/// A locally validated test endpoint. Only the server is suitable for a settings summary.
public struct DelayTarget: Sendable {
    public let value: String
    public let url: URL
    public let server: String
    public let hasQuery: Bool
    public var insecure: Bool { url.scheme == "http" }
    public var preset: DelayTestPreset {
        if url == DelayTestPreset.gstatic.url { return .gstatic }
        if url == DelayTestPreset.cloudflare.url { return .cloudflare }
        return .custom
    }
    public var label: String {
        switch preset {
        case .gstatic: "Google gstatic · 204"
        case .cloudflare: "Cloudflare · 204"
        case .custom: server
        }
    }

    private static let reserved = [
        "0.0.0.0/8", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
        "224.0.0.0/3", "::/96", "64:ff9b::/96", "64:ff9b:1::/48", "100::/64", "2001::/32", "2001:db8::/32",
        "2002::/16", "ff00::/8"
    ].compactMap(IPPrefix.init)

    public init(_ raw: String) throws {
        let text = raw.trimmed
        if text.isEmpty {
            value = ""
            url = DelayTestPreset.gstatic.url!
            server = "https://www.gstatic.com"
            hasQuery = false
            return
        }
        let invalid = FlyxMeshError.invalid("请填写不含账号和密码的公网 HTTP 或 HTTPS 地址。")
        guard text.utf8.count <= 2048 else { throw FlyxMeshError.invalid("测速地址过长。") }
        guard var components = try? subscriptionURL(text), let scheme = components.scheme else { throw invalid }
        var host = canonicalHost(components.host ?? "")
        if let address = IPAddress(host)?.unmapped {
            guard !RuleEngine.isPrivate(address), !Self.reserved.contains(where: { $0.contains(address) }) else { throw invalid }
            host = address.bytes.count == 16 ? "[\(address.description)]" : address.description
        } else {
            let labels = host.split(separator: ".")
            guard validHost(host), labels.count >= 2, !host.contains("_"), !RuleEngine.isLocal(host),
                  !host.hasSuffix(".lan"), host != "home.arpa", !host.hasSuffix(".home.arpa"),
                  let first = labels.last?.utf8.first, (97...122).contains(first) else { throw invalid }
        }
        components.host = host
        guard let url = components.url, let value = components.string, value.utf8.count <= 2048 else { throw invalid }
        self.url = url
        self.value = value
        server = "\(scheme)://\(host)" + (components.port.map { ":\($0)" } ?? "")
        hasQuery = components.percentEncodedQuery != nil
    }
}
