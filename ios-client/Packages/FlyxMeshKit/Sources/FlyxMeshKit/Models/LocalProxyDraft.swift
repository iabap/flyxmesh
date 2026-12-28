import Foundation

public struct LocalProxyDraft: Equatable, Sendable {
    public var http: String
    public var socks: String
    public var bypass: String

    public init(settings: ProxySettings) {
        http = String(settings.httpPort)
        socks = String(settings.socksPort)
        bypass = settings.proxyBypass.replacingOccurrences(of: ";", with: "\n")
    }

    public func validatingPorts(in original: ProxySettings, running: Bool) throws -> ProxySettings {
        guard let http = Self.port(http), let socks = Self.port(socks) else {
            throw FlyxMeshError.invalid("端口必须在 1–65535 之间。")
        }
        guard http != socks else { throw FlyxMeshError.invalid("HTTP 和 SOCKS5 端口不能相同。") }
        guard !running || (original.httpPort == http && original.socksPort == socks) else {
            throw FlyxMeshError.invalid("请先断开连接，或还原端口后只修改绕过列表。")
        }
        var result = original
        result.httpPort = http
        result.socksPort = socks
        return result
    }

    public func applying(to original: ProxySettings, running: Bool) throws -> ProxySettings {
        var result = try validatingPorts(in: original, running: running)
        guard !bypass.contains("://") else { throw FlyxMeshError.invalid("请填写域名或地址，无需协议和网址路径。") }
        result.proxyBypass = try Self.normalizeBypass(bypass)
        return result
    }

    private static func port(_ input: String) -> Int? {
        let value = input.trimmed
        guard value.utf8.allSatisfy({ (48...57).contains($0) }), let port = Int(value), validPort(port) else { return nil }
        return port
    }

    static func normalizeBypass(_ raw: String) throws -> String {
        guard raw.utf8.count <= 4096 else { throw FlyxMeshError.invalid("绕过列表不能超过 4096 字节。") }
        var seen = Set<String>()
        return try raw.replacingOccurrences(of: "\r\n", with: "\n").split { ",;\n".contains($0) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ")) }
            .filter { item in
                guard !item.isEmpty else { return false }
                let key = item.lowercased()
                guard key == "<local>" ||
                      item.range(of: #"^[A-Za-z0-9.*?_:/\[\]-]+$"#, options: .regularExpression) != nil else {
                    throw FlyxMeshError.invalid("请填写域名、IP 或网段，无需协议和网址路径。")
                }
                return seen.insert(key).inserted
            }.joined(separator: ";")
    }
}
