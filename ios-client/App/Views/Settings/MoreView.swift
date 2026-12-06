import FlyxMeshKit
import SwiftUI

struct MoreView: View {
    @Environment(AppStore.self) private var store
    @State private var port = ""
    @State private var onDemandSaving = false

    var body: some View {
        FlyxPage {
            FlyxCard(spacing: 0) {
                NavigationLink {
                    RulesView()
                } label: {
                    settingsLink("分流规则", icon: "arrow.triangle.branch")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("more.rules")
                Divider().overlay(FlyxTheme.hairline)
                NavigationLink {
                    LogsView()
                } label: {
                    settingsLink("运行日志", icon: "text.alignleft")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("more.logs")
            }
            FlyxCard {
                FlyxSectionTitle("连接与内核")
                EnginePicker()
                Divider().overlay(FlyxTheme.hairline)
                HStack(spacing: 8) {
                    Text("本地 HTTP 端口").font(.subheadline)
                    Spacer()
                    TextField("7890", text: $port)
                        .keyboardType(.numberPad)
                        .font(.system(.subheadline, design: .monospaced))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .padding(8)
                        .frame(width: 76)
                        .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 8))
                        .disabled(store.tunnel.runtimeExists)
                        .accessibilityLabel("本地 HTTP 端口")
                        .accessibilityIdentifier("more.port")
                        .onSubmit(savePort)
                    Button("保存", action: savePort)
                        .font(.caption.weight(.semibold))
                        .disabled(store.tunnel.runtimeExists || port == String(store.config.settings.httpPort))
                        .accessibilityIdentifier("more.savePort")
                }
                if store.tunnel.runtimeExists {
                    Text("断开连接后可修改监听端口。").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                }
                Toggle("按需 VPN", isOn: Binding(get: { store.tunnel.onDemand }, set: setOnDemand))
                    .font(.subheadline)
                    .disabled(store.tunnel.isSimulatorLocalMode || store.tunnel.isBusy || onDemandSaving)
                    .accessibilityIdentifier("more.onDemand")
                if store.tunnel.isSimulatorLocalMode {
                    Text("按需 VPN 仅在真机可用。").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                }
                Toggle("实时活动与灵动岛", isOn: Binding(get: { store.liveActivityEnabled }, set: store.setLiveActivityEnabled))
                    .font(.subheadline)
                    .accessibilityIdentifier("more.liveActivity")
            }
            FlyxCard {
                FlyxSectionTitle("外观主题")
                Picker("外观主题", selection: Binding(get: { store.config.theme }, set: store.setTheme)) {
                    ForEach(ThemePreference.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("more.theme")
            }
            FlyxCard(spacing: 0) {
                NavigationLink {
                    AboutView()
                } label: {
                    settingsLink("关于 FlyxMesh", icon: "info.circle")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("more.about")
            }
        }
        .navigationTitle("更多")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: store.config.settings.httpPort, initial: true) {
            port = String(store.config.settings.httpPort)
        }
        .accessibilityIdentifier("more")
    }

    private func settingsLink(_ title: String, icon: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.body.weight(.medium)).foregroundStyle(FlyxTheme.accent).frame(width: 26)
            Text(title).font(.subheadline.weight(.semibold))
            Spacer()
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
        }
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }

    private func savePort() {
        do { try store.setPort(port); FlyxFeedback.completed() }
        catch { store.report(error, title: "保存端口失败") }
    }

    private func setOnDemand(_ enabled: Bool) {
        onDemandSaving = true
        Task {
            await store.setOnDemand(enabled)
            onDemandSaving = false
        }
    }
}

private struct AboutView: View {
    @Environment(AppStore.self) private var store

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        FlyxPage {
            FlyxCard {
                HStack(spacing: 13) {
                    FlyxBrandMark(color: FlyxTheme.accent)
                        .frame(width: 44, height: 44)
                        .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 4) {
                        FlyxSectionTitle("FlyxMesh")
                        Text("版本 \(version)").font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                    }
                    Spacer()
                }
                LabeledContent("当前内核", value: store.config.engine.title)
                CoreStatusBadges()
                Text("在桌面 FlyxMesh 中导出配置备份，然后从 iOS 的「订阅」导入。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
            FlyxCard {
                FlyxSectionTitle("开源许可")
                Link("FlyxMesh · GPL-3.0", destination: URL(string: "https://github.com/iabap/flyxmesh/blob/HEAD/LICENSE")!)
                Link("sing-box / Libbox · GPL-3.0", destination: URL(string: "https://github.com/SagerNet/sing-box/blob/v1.14.7/LICENSE")!)
            }
        }
        .navigationTitle("关于 FlyxMesh")
        .navigationBarTitleDisplayMode(.inline)
    }
}
