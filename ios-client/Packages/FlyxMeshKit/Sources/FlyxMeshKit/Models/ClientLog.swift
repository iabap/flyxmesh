import Foundation

public enum LogIssue: String, Sendable {
    case port = "端口占用", auth = "认证失败", dns = "域名解析", tls = "TLS 握手"
    case timeout = "请求超时", network = "无法建立连接", permission = "VPN 授权", sync = "订阅同步"
    case nodes = "节点不可用"

    public init?(_ message: String) {
        let text = message.lowercased()
        func has(_ markers: String...) -> Bool { markers.contains { text.contains($0) } }
        if has("address already in use", "eaddrinuse", "端口冲突") || (has("端口") && has("占用")) { self = .port }
        else if has("vpn permission", "vpn 授权", "vpn 配置权限", "permission denied for vpn") { self = .permission }
        else if has("此内核支持的节点", "没有可用节点", "无可用节点", "找不到可用的中转节点") { self = .nodes }
        else if has("http 407", "407 proxy", "认证失败", "authentication failed", "鉴权失败") { self = .auth }
        else if has("dns", "no such host", "域名解析", "unknownhost") { self = .dns }
        else if has("tls", "x509", "sslhandshake", "证书") { self = .tls }
        else if has("timeout", "timed out", "deadline exceeded", "超时") { self = .timeout }
        else if has("connection refused", "network is unreachable", "网络不可达", "连接被拒绝") { self = .network }
        else if has("同步失败", "订阅更新失败") { self = .sync }
        else { return nil }
    }

    public var advice: String {
        switch self {
        case .port: "检查本地监听端口，或在「更多」换一个空闲端口。"
        case .auth: "检查节点凭据及订阅有效期，再尝试同步订阅。"
        case .dns: "检查当前网络和 DNS 设置，可在「检测」追踪出错的域名。"
        case .tls: "检查系统时间、证书和节点的服务器名称。"
        case .timeout: "先确认网络可用，再试其他节点或重测异常站点。"
        case .network: "检查网络及节点地址和端口，或在「检测」对比其他节点。"
        case .permission: "在「概览」重新连接并允许系统添加 VPN 配置。"
        case .nodes: "检查当前来源是否有此内核支持的节点，或切换内核。"
        case .sync: "在「订阅」确认来源和到期时间，再单独同步该订阅。"
        }
    }
}

public extension LogLevel {
    var title: String {
        switch self {
        case .debug: "调试"
        case .info: "信息"
        case .warning: "警告"
        case .error: "错误"
        }
    }
}

public struct LogSnapshot: Sendable {
    public let counts: [LogLevel: Int]
    public let matched: Int
    public let visible: [LogEntry]
    public var latestIssue: (LogEntry, LogIssue)? {
        guard let entry = visible.first(where: { $0.level == .warning || $0.level == .error }),
              let issue = LogIssue(entry.message) else { return nil }
        return (entry, issue)
    }

    public init(_ entries: [LogEntry], query: String, level: LogLevel?, since: Date?) {
        let terms = query.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        let results = entries.reversed().filter { entry in
            if let since, entry.date < since { return false }
            guard !terms.isEmpty else { return true }
            let text = "\(entry.level.rawValue) \(entry.level.title) \(entry.message)".lowercased()
            return terms.allSatisfy { text.contains($0) }
        }
        counts = results.reduce(into: [:]) { $0[$1.level, default: 0] += 1 }
        matched = results.count
        visible = results.filter { level == nil || $0.level == level }
    }

    // No query, destination, node name or free-form log data in the summary.
    public var summary: String {
        let errors = visible.filter { $0.level == .error }.count
        let warnings = visible.filter { $0.level == .warning }.count
        var lines = ["日志记录 \(visible.count)", "错误 \(errors) · 警告 \(warnings)"]
        if let (_, issue) = latestIssue { lines.append("最近异常 · \(issue.rawValue)") }
        return lines.joined(separator: "\n")
    }
}
