import SwiftUI
import UIKit
import FlyxMeshKit

enum FlyxTheme {
    static let canvas = adaptive(0xF5F6F8, 0x181B21)
    static let surface = adaptive(0xFCFCFD, 0x232831)
    static let inset = adaptive(0xF1F3F6, 0x1B2028)
    static let raised = adaptive(0xFFFFFF, 0x2B303A)
    static let textPrimary = adaptive(0x1D2634, 0xE9EDF5)
    static let textMuted = adaptive(0x515E70, 0xAFBACC)
    static let hairline = adaptive(0xD9DFE7, 0x3A4350)
    static let accent = adaptive(0x2855B3, 0xA6BCFF)
    static let onAccent = adaptive(0xFFFFFF, 0x18264C)
    static let good = adaptive(0x18714A, 0x84D7AC)
    static let amber = adaptive(0x7E590A, 0xE7C579)
    static let orange = adaptive(0x99501B, 0xF0AB7C)
    static let bad = adaptive(0xA12C3D, 0xF6A1AE)
    static let radius: CGFloat = 14
    static let pageGutter: CGFloat = 16
    static let touchHeight: CGFloat = 44

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            let hex = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }

    static func latency(_ milliseconds: Int) -> Color {
        if milliseconds < 180 { return good }
        if milliseconds <= 450 { return amber }
        return orange
    }
}

@MainActor enum FlyxFeedback {
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func completed(_ success: Bool = true) {
        UINotificationFeedbackGenerator().notificationOccurred(success ? .success : .warning)
    }
}

extension ThemePreference {
    var colorScheme: ColorScheme? {
        switch self {
        case .light: .light
        case .dark: .dark
        case .system: nil
        }
    }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }
}

extension RoutingMode {
    var title: String {
        switch self {
        case .rule: "规则"
        case .global: "全局"
        case .direct: "直连"
        }
    }
}

extension ProxyEngine {
    var title: String { self == .https ? "内置 HTTPS" : shortTitle }
}

extension SubscriptionFormat {
    var title: String {
        switch self {
        case .pxlocal: "FLYX"
        case .clash: "Clash"
        case .singbox: "sing-box"
        case .base64: "Base64"
        }
    }
}

extension RuleAction {
    var title: String {
        switch self {
        case .proxy: "走代理"
        case .direct: "直连"
        case .reject: "拒绝"
        }
    }

    var tone: Color {
        switch self {
        case .proxy: FlyxTheme.accent
        case .direct: FlyxTheme.good
        case .reject: FlyxTheme.bad
        }
    }
}

extension RuleType {
    var title: String {
        switch self {
        case .domainSuffix: "域名后缀"
        case .domain: "完整域名"
        case .domainKeyword: "域名关键词"
        case .ipCIDR: "IP 网段"
        case .processName: "进程名（桌面）"
        }
    }
}

extension RuleFallback {
    var title: String {
        switch self {
        case .followFeed: "跟随订阅"
        case .proxy: "代理"
        case .direct: "直连"
        }
    }
}

extension ProxyProfile {
    var endpoint: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    var isManualHTTPS: Bool { feed.isEmpty && protocolName == "https" }
}

extension SubscriptionFeed {
    var displayKind: String {
        kind == "flyx" ? "FLYX" : (SubscriptionFormat(rawValue: kind)?.title ?? "订阅")
    }
}

extension SiteProbeState {
    var title: String {
        switch self {
        case .ok: "可用"
        case .challenge: "验证"
        case .blocked: "受限"
        case .timeout: "超时"
        case .error: "失败"
        }
    }

    var tone: Color {
        switch self {
        case .ok: FlyxTheme.good
        case .challenge: FlyxTheme.amber
        case .blocked: FlyxTheme.orange
        case .timeout, .error: FlyxTheme.bad
        }
    }
}

extension TunnelSnapshot.State {
    var title: String {
        switch self {
        case .stopped: "未连接"
        case .starting: "连接中"
        case .running: "已连接"
        case .stopping: "断开中"
        case .failed: "连接失败"
        }
    }

    var tone: Color {
        switch self {
        case .stopped: FlyxTheme.textMuted
        case .starting, .stopping: FlyxTheme.amber
        case .running: FlyxTheme.good
        case .failed: FlyxTheme.bad
        }
    }
}

extension LogLevel {
    var title: String {
        switch self {
        case .debug: "调试"
        case .info: "信息"
        case .warning: "警告"
        case .error: "错误"
        }
    }

    var tone: Color {
        switch self {
        case .debug: FlyxTheme.textMuted
        case .info: FlyxTheme.accent
        case .warning: FlyxTheme.amber
        case .error: FlyxTheme.bad
        }
    }
}
