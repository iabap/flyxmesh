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
                FlyxSectionTitle("代理设置")
                Toggle("切换节点自动打断旧长连接", isOn: Binding(get: { store.config.interruptOnSwitch }, set: store.setInterruptOnSwitch))
                    .font(.subheadline)
                    .accessibilityIdentifier("more.interruptOnSwitch")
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
                    HStack(spacing: 11) {
                        Image(systemName: "info.circle")
                            .font(.body.weight(.medium)).foregroundStyle(FlyxTheme.accent).frame(width: 26)
                        Text("关于 FlyxMesh 与更新").font(.subheadline.weight(.semibold))
                        Spacer()
                        if store.hasAppUpdate, let latest = store.updateInfo?.version {
                            FlyxBadge(title: "新版本 \(latest)", tone: FlyxTheme.accent)
                        }
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
                    }
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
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
    @Environment(\.openURL) private var openURL
    @State private var copiedSource = false

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    private var altStoreSourceURL: URL {
        store.updateInfo?.altStoreSourceURL ?? UpdateService.defaultAltStoreSourceURL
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
                    Button(store.checkingUpdate ? "检查中…" : "检查更新") {
                        Task { await store.checkForUpdates(silent: false) }
                    }
                    .font(.subheadline.weight(.semibold))
                    .disabled(store.checkingUpdate)
                }
                if let error = store.updateError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(FlyxTheme.bad)
                } else if store.hasAppUpdate, let info = store.updateInfo {
                    Divider().overlay(FlyxTheme.hairline)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("发现新版本 \(info.version)").font(.subheadline.weight(.semibold))
                            Spacer()
                            if info.size > 0 {
                                Text(FlyxFormat.bytes(info.size)).font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                            }
                        }
                        if !info.notes.isEmpty {
                            Text(info.notes)
                                .font(.caption)
                                .foregroundStyle(FlyxTheme.textMuted)
                                .lineLimit(8)
                        }
                        if let trollURL = info.trollStoreInstallURL {
                            Button { openURL(trollURL) } label: {
                                Label("TrollStore 一键安装", systemImage: "arrow.down.app")
                            }
                            .buttonStyle(FlyxPrimaryButtonStyle())
                        }
                        HStack(spacing: 10) {
                            if let ipaURL = info.ipaURL {
                                Link("下载 IPA", destination: ipaURL).font(.subheadline.weight(.semibold))
                            }
                            Link("打开发布页", destination: info.releaseURL).font(.subheadline.weight(.medium))
                        }
                    }
                } else if store.updateChecked {
                    Text("当前已是最新版本").font(.caption).foregroundStyle(FlyxTheme.good)
                }
                Divider().overlay(FlyxTheme.hairline)
                LabeledContent("当前内核", value: store.config.engine.title)
                CoreStatusBadges()
                Text("在桌面 FlyxMesh 中导出配置备份，然后从 iOS 的「订阅」导入。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
            FlyxCard {
                FlyxSectionTitle("AltStore / SideStore 自动更新源")
                Text("添加一次更新源后，即可在 SideStore 或 AltStore 内直接一键更新重签，无需手动下载 IPA。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                HStack(spacing: 10) {
                    if let sideStoreURL = (store.updateInfo ?? AppUpdateInfo(version: version, releaseURL: UpdateService.defaultReleasesPageURL)).sideStoreAddSourceURL {
                        Button("添加 SideStore 源") { openURL(sideStoreURL) }
                            .font(.caption.weight(.semibold))
                    }
                    if let altStoreURL = (store.updateInfo ?? AppUpdateInfo(version: version, releaseURL: UpdateService.defaultReleasesPageURL)).altStoreAddSourceURL {
                        Button("添加 AltStore 源") { openURL(altStoreURL) }
                            .font(.caption.weight(.semibold))
                    }
                    Spacer()
                    Button(copiedSource ? "已复制" : "复制源地址") {
                        UIPasteboard.general.string = altStoreSourceURL.absoluteString
                        copiedSource = true
                    }
                    .font(.caption.weight(.medium))
                }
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
