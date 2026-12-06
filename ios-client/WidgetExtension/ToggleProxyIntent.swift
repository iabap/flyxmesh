import AppIntents
import Foundation
import NetworkExtension
import WidgetKit

enum WidgetRoutingMode: String, AppEnum {
    case rule, global, direct

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "分流模式"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .rule: "规则", .global: "全局", .direct: "直连"
    ]

    var symbol: String {
        switch self {
        case .rule: "arrow.triangle.2.circlepath"
        case .global: "globe"
        case .direct: "arrow.forward.circle.fill"
        }
    }

    var longTitle: LocalizedStringResource {
        switch self {
        case .rule: "规则分流"
        case .global: "全局代理"
        case .direct: "全局直连"
        }
    }
}

struct SetRoutingModeIntent: AppIntent {
    static let title: LocalizedStringResource = "设置 FlyxMesh 分流模式"
    static let openAppWhenRun = false

    @Parameter(title: "分流模式") var mode: WidgetRoutingMode

    init() {}
    init(mode: WidgetRoutingMode) { self.mode = mode }

    func perform() async throws -> some IntentResult {
        guard WidgetStore.updateMode(mode.rawValue) != nil else {
            throw WidgetIntentError(errorDescription: "无法保存 FlyxMesh 分流模式。")
        }
        reloadProxyWidgets()
        return .result()
    }
}

struct CycleRoutingModeIntent: AppIntent {
    static let title: LocalizedStringResource = "循环切换 FlyxMesh 分流模式"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        guard WidgetStore.cycleMode() != nil else {
            throw WidgetIntentError(errorDescription: "无法保存 FlyxMesh 分流模式。")
        }
        reloadProxyWidgets()
        return .result()
    }
}

struct RefreshWidgetIntent: AppIntent {
    static let title: LocalizedStringResource = "刷新 FlyxMesh 流量"
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult {
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

private struct WidgetIntentError: LocalizedError {
    let errorDescription: String?
}

func reloadProxyWidgets() {
    WidgetCenter.shared.reloadAllTimelines()
    if #available(iOS 18.0, *) {
        ControlCenter.shared.reloadAllControls()
    }
}

#if targetEnvironment(simulator)
enum ToggleProxyIntent {
    // WidgetKit opens the custom URL in the app so it can toggle the local proxy.
    static let simulatorURL = URL(string: "flyxmesh://toggle")!
}
#else
struct ToggleProxyIntent: AppIntent {
    static let title: LocalizedStringResource = "切换 FlyxMesh 连接"
    static let description = IntentDescription("连接或断开 FlyxMesh VPN。")
    static let isDiscoverable = false

    // Network Extension preferences are scoped to the app that created the VPN.
    static let openAppWhenRun = true

    #if compiler(>=6.2)
    @available(iOS 26, *)
    static let supportedModes: IntentModes = .foreground(.immediate)
    #endif

    func perform() async throws -> some IntentResult {
        try await setVPNConnection()
        return .result()
    }
}

#if compiler(>=6.4)
@available(iOS 27, *)
struct BackgroundToggleProxyIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "切换 FlyxMesh 连接"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    func perform() async throws -> some IntentResult {
        try await setVPNConnection(startActivity: true)
        return .result()
    }
}
#endif

private func resolvedTunnelIdentifier() -> String {
    let bundle = Bundle.main
    let host: Bundle
    if bundle.bundleURL.pathExtension == "appex",
       let parent = Bundle(url: bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) {
        host = parent
    } else {
        host = bundle
    }
    if let plugins = host.builtInPlugInsURL,
       let items = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) {
        let preferred = plugins.appendingPathComponent("FlyxMeshTunnel.appex")
        for url in [preferred] + items.filter({ $0.pathExtension == "appex" && $0 != preferred }) {
            guard let plugin = Bundle(url: url),
                  let info = plugin.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
                  info["NSExtensionPointIdentifier"] as? String == "com.apple.networkextension.packet-tunnel",
                  let identifier = plugin.bundleIdentifier else { continue }
            return identifier
        }
    }
    return "\(host.bundleIdentifier ?? "io.flyxmesh.ios").tunnel"
}

@MainActor
private func setVPNConnection(_ desired: Bool? = nil, startActivity: Bool = false) async throws {
    defer { reloadProxyWidgets() }
    let identifier = resolvedTunnelIdentifier()
    guard let manager = try await NETunnelProviderManager.loadAllFromPreferences().first(where: {
        ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier
    }), manager.isEnabled, let session = manager.connection as? NETunnelProviderSession else {
        throw WidgetIntentError(errorDescription: "请先在 FlyxMesh 中完成首次 VPN 连接。")
    }

    switch session.status {
    case .connected, .connecting, .reasserting:
        guard desired != true else { return }
        if manager.isOnDemandEnabled {
            manager.isOnDemandEnabled = false
            manager.onDemandRules = []
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        manager.connection.stopVPNTunnel()
        WidgetStore.markStopped()
    case .disconnected, .invalid:
        if desired == false {
            WidgetStore.markStopped()
            return
        }
        try session.startVPNTunnel()
        #if FLYXMESH_APP
        if startActivity { await LiveActivityManager.startFromConnectionIntent(session) }
        #endif
    case .disconnecting:
        if desired == false { WidgetStore.markStopped() }
    @unknown default:
        break
    }
}
#endif

@available(iOS 18.0, *)
struct ToggleProxyControlIntent: SetValueIntent {
    static let title: LocalizedStringResource = "设置 FlyxMesh 连接"
    static let openAppWhenRun = true

    #if compiler(>=6.2)
    @available(iOS 26, *)
    static let supportedModes: IntentModes = .foreground(.immediate)
    #endif

    #if compiler(>=6.4)
    @available(iOS 27, *)
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    #endif

    @Parameter(title: "连接代理") var value: Bool

    func perform() async throws -> some IntentResult {
        #if targetEnvironment(simulator)
        #if FLYXMESH_APP
        await QuickActionBridge.submit(.setConnection(value))
        #endif
        reloadProxyWidgets()
        #else
        try await setVPNConnection(value, startActivity: true)
        #if FLYXMESH_APP
        await QuickActionBridge.connectionChangedFromIntent()
        #endif
        #endif
        return .result()
    }
}

@available(iOS 18.0, *)
enum ModeControlAction: String, AppEnum {
    case cycle, rule, global, direct

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "点击操作"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .cycle: "循环切换", .rule: "切换为规则", .global: "切换为全局", .direct: "切换为直连"
    ]
}

@available(iOS 18.0, *)
struct ModeControlConfigurationIntent: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "FlyxMesh 分流模式"
    static let isDiscoverable = true
    @Parameter(title: "点击操作", default: .cycle) var action: ModeControlAction
}

@available(iOS 18.0, *)
struct ModeControlIntent: AppIntent {
    static let title: LocalizedStringResource = "切换 FlyxMesh 分流模式"
    static let openAppWhenRun = false

    @Parameter(title: "点击操作") var action: ModeControlAction

    init() {}
    init(action: ModeControlAction) { self.action = action }

    func perform() async throws -> some IntentResult {
        let updated = action == .cycle ? WidgetStore.cycleMode() : WidgetStore.updateMode(action.rawValue)
        guard updated != nil else {
            throw WidgetIntentError(errorDescription: "无法保存 FlyxMesh 分流模式。")
        }
        reloadProxyWidgets()
        return .result()
    }
}

@available(iOS 18.0, *)
enum QuickControlDestination: String, AppEnum {
    case overview, nodes, diagnostics

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "打开页面"
    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .overview: "打开概览", .nodes: "切换节点", .diagnostics: "连通检测"
    ]

    var title: LocalizedStringResource {
        switch self {
        case .overview: "打开概览"
        case .nodes: "切换节点"
        case .diagnostics: "连通检测"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "globe"
        case .nodes: "paperplane.fill"
        case .diagnostics: "gauge.with.dots.needle.67percent"
        }
    }
}

@available(iOS 18.0, *)
struct QuickActionControlConfigurationIntent: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "FlyxMesh 快捷入口"
    static let isDiscoverable = true
    @Parameter(title: "打开页面", default: .overview) var destination: QuickControlDestination
}

@available(iOS 18.0, *)
struct QuickActionControlIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 FlyxMesh 页面"
    static let openAppWhenRun = true

    #if compiler(>=6.2)
    @available(iOS 26, *)
    static let supportedModes: IntentModes = .foreground(.immediate)
    #endif

    #if compiler(>=6.4)
    @available(iOS 27, *)
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    #endif

    @Parameter(title: "打开页面") var destination: QuickControlDestination

    init() {}
    init(destination: QuickControlDestination) { self.destination = destination }

    func perform() async throws -> some IntentResult {
        #if FLYXMESH_APP
        if let url = URL(string: "flyxmesh://\(destination.rawValue)") {
            await QuickActionBridge.submit(.open(url))
        }
        #endif
        return .result()
    }
}
