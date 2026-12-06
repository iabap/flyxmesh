import AppIntents
import Foundation
import NetworkExtension
import WidgetKit

#if targetEnvironment(simulator)
enum ToggleProxyIntent {
    // WidgetKit opens the custom URL in the app so it can toggle the local proxy.
    static let simulatorURL = URL(string: "flyxmesh://toggle")!
}
#else
private struct WidgetToggleError: LocalizedError {
    let errorDescription: String?
}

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
        try await toggleVPN()
        return .result()
    }
}

#if compiler(>=6.4)
@available(iOS 27, *)
struct BackgroundToggleProxyIntent: AppIntent {
    static let title: LocalizedStringResource = "切换 FlyxMesh 连接"
    static let isDiscoverable = false
    static let supportedModes: IntentModes = .background
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    func perform() async throws -> some IntentResult {
        try await toggleVPN()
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
private func toggleVPN() async throws {
    defer { WidgetCenter.shared.reloadAllTimelines() }
    let identifier = resolvedTunnelIdentifier()
    guard let manager = try await NETunnelProviderManager.loadAllFromPreferences().first(where: {
        ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == identifier
    }), manager.isEnabled, let session = manager.connection as? NETunnelProviderSession else {
        throw WidgetToggleError(errorDescription: "请先在 FlyxMesh 中完成首次 VPN 连接。")
    }

    switch session.status {
    case .connected, .connecting, .reasserting:
        if manager.isOnDemandEnabled {
            manager.isOnDemandEnabled = false
            manager.onDemandRules = []
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        }
        manager.connection.stopVPNTunnel()
    case .disconnected, .invalid:
        try session.startVPNTunnel()
    case .disconnecting:
        break
    @unknown default:
        break
    }
}
#endif
