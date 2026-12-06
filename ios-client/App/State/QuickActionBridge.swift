import FlyxMeshKit
import UIKit

@MainActor
final class QuickActionBridge: NSObject, UIApplicationDelegate {
    enum Action {
        case toggle
        case setConnection(Bool)
        case mode(RoutingMode)
        case open(URL)

        init?(shortcutType: String) {
            switch shortcutType {
            case "io.flyxmesh.shortcut.toggle": self = .toggle
            case "io.flyxmesh.shortcut.mode.rule": self = .mode(.rule)
            case "io.flyxmesh.shortcut.mode.global": self = .mode(.global)
            case "io.flyxmesh.shortcut.mode.direct": self = .mode(.direct)
            default: return nil
            }
        }
    }

    private static weak var store: AppStore?
    private static var pending: [Action] = []
    private static var draining = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let connected = WidgetStore.load().0?.state == .running
        Self.updateMenu(connected: connected)
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = session.configuration
        if session.role == .windowApplication {
            configuration.delegateClass = FlyxMeshShortcutSceneDelegate.self
        }
        return configuration
    }

    static func attach(_ store: AppStore) async {
        self.store = store
        await drain()
    }

    static func submit(_ action: Action) async {
        pending.append(action)
        await drain()
    }

    static func connectionChangedFromIntent() async {
        guard UIApplication.shared.applicationState == .active, let store else { return }
        await store.tunnel.refreshConnectionState()
        updateMenu(connected: store.tunnel.isRunning)
    }

    private static func drain() async {
        guard !draining, let store else { return }
        draining = true
        defer { draining = false }
        while !pending.isEmpty {
            switch pending.removeFirst() {
            case .toggle: await store.toggleShortcutConnection()
            case let .setConnection(enabled): await store.toggleShortcutConnection(to: enabled)
            case let .mode(mode): store.setMode(mode)
            case let .open(url): store.handleDeepLink(url)
            }
        }
    }

    static func updateMenu(connected: Bool) {
        let entries = Bundle.main.object(forInfoDictionaryKey: "FlyxMeshShortcutItems") as? [[String: String]] ?? []
        UIApplication.shared.shortcutItems = entries.compactMap { entry in
            guard let type = entry["UIApplicationShortcutItemType"],
                  let title = entry["UIApplicationShortcutItemTitle"],
                  let symbol = entry["UIApplicationShortcutItemIconSymbolName"] else { return nil }
            let label = type == "io.flyxmesh.shortcut.toggle" ? (connected ? "断开代理" : "连接代理") : title
            return UIApplicationShortcutItem(type: type, localizedTitle: label, localizedSubtitle: nil,
                                             icon: UIApplicationShortcutIcon(systemImageName: symbol), userInfo: nil)
        }
    }
}

final class FlyxMeshShortcutSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let type = options.shortcutItem?.type, let action = QuickActionBridge.Action(shortcutType: type) else { return }
        Task { await QuickActionBridge.submit(action) }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        guard let action = QuickActionBridge.Action(shortcutType: shortcutItem.type) else {
            completionHandler(false)
            return
        }
        Task {
            await QuickActionBridge.submit(action)
            completionHandler(true)
        }
    }
}
