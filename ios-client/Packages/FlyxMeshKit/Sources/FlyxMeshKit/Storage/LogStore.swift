import Foundation

public final class LogStore: @unchecked Sendable {
    private let lock = NSLock()
    private var ring = RingBuffer<LogEntry>(capacity: 500)

    public init() {}

    public func log(_ level: LogLevel, _ message: String) {
        let entry = LogEntry(level: level, message: Self.redact(String(message.prefix(8192))))
        lock.withLock { ring.append(entry) }
    }

    public var entries: [LogEntry] { lock.withLock { ring.elements } }

    public func clear() { lock.withLock { ring = RingBuffer(capacity: 500) } }

    public func diagnosticReport(extra: [String] = []) -> String {
        let timestamp = ISO8601DateFormatter()
        let lines = entries.map { "\(timestamp.string(from: $0.date)) [\($0.level.rawValue)] \($0.message)" }
        return (extra.map(Self.redact) + lines).joined(separator: "\n")
    }

    private static let secrets = #"(?i)(["']?(?:proxy-authorization|authorization|password|passwd|token|secret|api[_-]?key|access[_-]?key|uuid|private[_-]?key|cookie)["']?\s*[:=]\s*)(?:"[^"\r\n]*"|'[^'\r\n]*'|(?:basic|bearer)\s+[^\s,;]+|[^\s,;}&]+)"#
    private static let urls = #"(?i)\b[a-z][a-z0-9+.-]*://[^\s<>"'\]\}\)]+(?:\][^\s<>"'\}\)]*)?"#
    private static let ipv4 = #"(?<![\w.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![\w.])"#
    private static let ipv6 = #"(?i)(?<![0-9a-z:])(?:[0-9a-f]*:){2,}[0-9a-f.:]*(?:%[0-9a-z_.-]+)?"#

    public static func redact(_ message: String) -> String {
        var text = replacingMatches(urls, in: message) { url in
            guard let raw = URLComponents(string: url), let scheme = raw.scheme, let host = raw.host,
                  ["https", "http"].contains(scheme.lowercased()) else { return "[redacted URL]" }
            // A subscription credential may be embedded in the path as well as the query.
            let safeHost = IPAddress(canonicalHost(host)) == nil ? host : "[redacted IP]"
            return "\(scheme)://\(safeHost)\(raw.path.isEmpty || raw.path == "/" ? "" : "/[redacted path]")" +
                (raw.query == nil ? "" : "?[redacted query]")
        }
        text = text.replacingOccurrences(of: secrets, with: "$1[redacted]", options: .regularExpression)
        text = replacingMatches(ipv6, in: text) {
            let address = String($0.prefix { $0 != "%" })
            return IPAddress(address) == nil ? $0 : "[redacted IP]"
        }
        return replacingMatches(ipv4, in: text) { IPAddress($0) == nil ? $0 : "[redacted IP]" }
    }

    private static func replacingMatches(_ pattern: String, in string: String, transform: (String) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return string }
        let matches = regex.matches(in: string, range: NSRange(string.startIndex..., in: string))
        // NSRegularExpression returns UTF-16 offsets. Work backwards on a mutable UTF-16 string.
        let result = NSMutableString(string: string)
        for match in matches.reversed() {
            result.replaceCharacters(in: match.range, with: transform(result.substring(with: match.range)))
        }
        return result as String
    }
}
