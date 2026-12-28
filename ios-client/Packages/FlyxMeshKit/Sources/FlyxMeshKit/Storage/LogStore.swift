import Foundation

public final class LogStore: @unchecked Sendable {
    private let lock = NSLock()
    private var ring = RingBuffer<LogEntry>(capacity: 500)

    public init() {}

    public func log(_ level: LogLevel, _ message: String, at date: Date = Date()) {
        let entry = LogEntry(date: date, level: level, message: Self.redact(String(message.prefix(8192))))
        lock.withLock { ring.append(entry) }
    }

    public var entries: [LogEntry] { lock.withLock { ring.elements } }

    public func clear(through cutoff: Date? = nil) {
        lock.withLock {
            var next = RingBuffer<LogEntry>(capacity: 500)
            if let cutoff {
                for entry in ring.elements where entry.date > cutoff { next.append(entry) }
            }
            ring = next
        }
    }

    public func diagnosticReport(extra: [String] = []) -> String {
        let timestamp = ISO8601DateFormatter()
        let lines = entries.map { "\(timestamp.string(from: $0.date)) [\($0.level.rawValue)] \($0.message)" }
        return (extra.map(Self.redact) + lines).joined(separator: "\n")
    }

    // Static literals, compiled once for the app and once for the packet tunnel.
    private static let secrets = try! NSRegularExpression(pattern: #"(?i)(["']?(?:proxy-authorization|authorization|user[_-]?name|user|login|password|passwd|access[_-]?token|refresh[_-]?token|token|secret|api[_-]?key|access[_-]?key|private[_-]?key|uuid|cookie|用户名|账号|密码|密钥|令牌)["']?\s*[:=：]\s*)(?:"(?:\\.|[^"\\\r\n])*+"?|'(?:\\.|[^'\\\r\n])*+'?|(?:basic|bearer)\s+\S+|[^\s,;}&]+)"#)
    private static let headers = try! NSRegularExpression(pattern: #"(?i)\b((?:set-)?cookie|(?:proxy-)?authorization(?!\s*:\s*(?:basic|bearer)\b))\s*:\s*[^\r\n]+"#)
    private static let authorization = try! NSRegularExpression(pattern: #"(?i)\b(basic|bearer)\s+[a-z0-9._~+/=-]{6,}"#)
    private static let identifiers = try! NSRegularExpression(pattern: #"(?i)\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\b"#)
    private static let urls = try! NSRegularExpression(pattern: #"(?i)\b[a-z][a-z0-9+.-]*://[^\s<>"]+"#)
    private static let ipv4 = try! NSRegularExpression(pattern: #"(?<![0-9.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9]|\.[0-9])"#)
    private static let ipv6 = try! NSRegularExpression(pattern: #"(?i)(?<![0-9a-z])(?:[0-9a-f]{0,4}:){2,8}[0-9a-f.:]*(?:%[0-9a-z_.-]+)?"#)

    public static func redact(_ message: String) -> String {
        var text = replacing(headers, in: message, with: "$1: [redacted]")
        text = replacingMatches(urls, in: text) { url in
            // Credentials can appear anywhere past the authority, including fragments and literal parentheses.
            guard let raw = URLComponents(string: url), let scheme = raw.scheme, let host = raw.host,
                  ["https", "http"].contains(scheme.lowercased()) else { return "[redacted URL]" }
            let normalized = canonicalHost(host)
            guard validHost(normalized), IPAddress(normalized) == nil else { return "[redacted URL]" }
            return "\(scheme)://\(normalized)"
        }
        text = replacing(secrets, in: text, with: "$1[redacted]")
        text = replacing(authorization, in: text, with: "$1 [redacted]")
        text = replacing(identifiers, in: text, with: "[redacted ID]")
        text = replacingMatches(ipv6, in: text) { candidate in
            let prefix = candidate.hasPrefix(":") && !candidate.hasPrefix("::") ? ":" : ""
            let address = candidate.dropFirst(prefix.count).prefix { $0 != "%" }
            let literal = address.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard IPAddress(literal) != nil else { return candidate }
            return prefix + "[redacted IP]" + (candidate.hasSuffix(".") ? "." : "")
        }
        return replacingMatches(ipv4, in: text) { IPAddress($0) == nil ? $0 : "[redacted IP]" }
    }

    private static func replacing(_ regex: NSRegularExpression, in string: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: string, range: NSRange(string.startIndex..., in: string), withTemplate: template)
    }

    private static func replacingMatches(_ regex: NSRegularExpression, in string: String, transform: (String) -> String) -> String {
        let matches = regex.matches(in: string, range: NSRange(string.startIndex..., in: string))
        guard !matches.isEmpty else { return string }
        // NSRegularExpression returns UTF-16 offsets. Work backwards on a mutable UTF-16 string.
        let result = NSMutableString(string: string)
        for match in matches.reversed() {
            result.replaceCharacters(in: match.range, with: transform(result.substring(with: match.range)))
        }
        return result as String
    }
}
