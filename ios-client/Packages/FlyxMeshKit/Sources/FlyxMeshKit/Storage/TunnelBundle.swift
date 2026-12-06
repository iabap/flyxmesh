import Foundation

public enum TunnelBundle {
    public static func providerIdentifier(in bundle: Bundle = .main) -> String {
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
}
