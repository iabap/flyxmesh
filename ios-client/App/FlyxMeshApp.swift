import SwiftUI

@main
struct FlyxMeshApp: App {
    @UIApplicationDelegateAdaptor(QuickActionBridge.self) private var quickActions
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(store)
                .onOpenURL { store.handleDeepLink($0) }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    store.setForeground(phase == .active)
                }
                .task {
                    await QuickActionBridge.attach(store)
                    await store.run()
                }
        }
    }
}
