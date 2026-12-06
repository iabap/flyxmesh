import SwiftUI

@main
struct FlyxMeshApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environment(store)
                .onOpenURL { store.handleDeepLink($0) }
                .task { await store.run() }
        }
    }
}
