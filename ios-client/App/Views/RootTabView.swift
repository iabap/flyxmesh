import SwiftUI

struct RootTabView: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        @Bindable var store = store
        TabView(selection: $store.tab) {
            NavigationStack { OverviewView() }
                .tabItem { tabLabel("概览", icon: "square.grid.2x2", id: "tab.overview") }
                .tag(FlyxTab.overview)
            NavigationStack { NodesView() }
                .tabItem { tabLabel("节点", icon: "point.3.connected.trianglepath.dotted", id: "tab.nodes") }
                .tag(FlyxTab.nodes)
            NavigationStack { DiagnosticsView() }
                .tabItem { tabLabel("检测", icon: "waveform.path.ecg", id: "tab.diagnostics") }
                .tag(FlyxTab.diagnostics)
            NavigationStack { SubscriptionsView() }
                .tabItem { tabLabel("订阅", icon: "tray.full", id: "tab.subscriptions") }
                .tag(FlyxTab.subscriptions)
            NavigationStack { MoreView() }
                .tabItem { tabLabel("更多", icon: "ellipsis.circle", id: "tab.more") }
                .tag(FlyxTab.more)
        }
        .tint(FlyxTheme.accent)
        .foregroundStyle(FlyxTheme.textPrimary)
        .preferredColorScheme(store.config.theme.colorScheme)
        .onChange(of: store.tunnel.snapshot.state) { store.invalidateExitDiagnostics() }
        .onChange(of: store.tunnel.snapshot.activeNodeID) { store.invalidateExitDiagnostics() }
        .onChange(of: store.tunnel.snapshot.activeNodeName) { store.invalidateExitDiagnostics() }
        .alert(item: $store.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("好")))
        }
    }

    private func tabLabel(_ title: String, icon: String, id: String) -> some View {
        Label(title, systemImage: icon).accessibilityIdentifier(id)
    }
}
