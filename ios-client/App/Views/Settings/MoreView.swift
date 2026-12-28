import FlyxMeshKit
import SwiftUI

private enum SettingTopic: String, CaseIterable {
    case rules = "分流规则 路由 自定义规则 订阅规则 拦截 rule fenliuguize luyou"
    case logs = "运行日志 日志级别 脱敏记录 排查摘要 诊断 报告 debug log yunxingrizhi"
    case engine = "连接与内核 切换代理内核 引擎 HTTPS Mihomo Clash sing-box Xray engine core dailineihe qiehuanneihe"
    case network = "连接设置 本地代理与绕过列表 本地端口 监听端口 直连 局域网 白名单 排除 例外 HTTP SOCKS5 127.0.0.1 7890 7891 port bypass bendidaili raoguo jiantingduankou duankou"
    case vpn = "连接设置 按需 VPN 自动连接 无线局域网 蜂窝 移动网络 Wi-Fi on demand anxu zidonglianjie"
    case activity = "连接设置 实时活动与灵动岛 锁屏 流量网速 Live Activity shishihuodong lingdongdao"
    case failover = "代理设置 自动故障转移 自动切换 可用性 备用节点 测速 延迟 failover fallback zidongguzhangzhuanyi zidongqiehuan"
    case interrupt = "代理设置 切换时断开旧连接 节点切换 中断 断开连接 interrupt qiehuan duankailianjie"
    case theme = "外观主题 深色 暗色 浅色 夜间 跟随系统 颜色 皮肤 显示 theme dark light system waiguanzhuti anse shense qianse"
    case backup = "配置备份与迁移 导入备份 导出备份 恢复配置 脱敏 凭据 订阅 维护 backup restore json peizhibeifen qianyi daoru daochu"
    case delay = "延迟测试地址 节点测速 测速网址 测速地址 204 测试链接 URL ping latency test cesudizhi yanchiceshi"
    case about = "关于 FlyxMesh 客户端更新 版本与内核 代理内核版本 应用更新 检查更新 下载 升级 安装包 更新说明 发布页 IPA SideStore AltStore TrollStore version update guanyu banben gengxin shengji xiazai anzhuang"

    static func matching(_ input: String) -> Set<Self> {
        func normalize(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .replacingOccurrences(of: "-", with: "")
        }
        let words = normalize(input).split(whereSeparator: \.isWhitespace)
        return Set(allCases.filter { topic in
            let index = normalize(topic.rawValue)
            return words.allSatisfy { index.contains($0) }
        })
    }
}

struct MoreView: View {
    @Environment(AppStore.self) private var store
    @State private var proxySettingsOpen = false
    @State private var editDelay = false
    @State private var onDemandSaving = false
    @State private var replacingScope: OnDemandScope?
    @State private var finding = false
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        let matches = SettingTopic.matching(query)
        FlyxPage {
            if matches.isEmpty {
                FlyxCard {
                    FlyxEmpty(title: "没有匹配的设置", message: "试试“端口”“故障转移”或“主题”。", icon: "magnifyingglass")
                    Button("清空搜索") { query = ""; focused = true }.buttonStyle(.bordered)
                }
            }
            group([.rules, .logs], matches)
            group([.engine, .network, .vpn, .activity], matches, "连接与内核")
            group([.failover, .interrupt], matches, "代理设置")
            group([.theme], matches, "外观主题")
            group([.backup, .delay], matches)
            group([.about], matches)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if finding {
                FlyxSearch(prompt: "搜索设置", text: $query, focus: $focused)
                    .accessibilityIdentifier("more.query")
                    .frame(maxWidth: 700)
                    .padding(.horizontal, FlyxTheme.pageGutter)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity)
                    .background(FlyxTheme.canvas)
                    .task { focused = true }
            }
        }
        .navigationTitle("更多")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if finding {
                    Button("取消") { focused = false; query = ""; finding = false }
                } else {
                    Button("搜索设置", systemImage: "magnifyingglass") { finding = true }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("more.find")
                }
            }
        }
        .sheet(isPresented: $proxySettingsOpen) {
            LocalProxyEditor(settings: store.config.settings)
        }
        .sheet(isPresented: $editDelay) { DelayTestEditor(saved: store.config.delayTestURL) }
        .accessibilityIdentifier("more")
    }

    @ViewBuilder
    private func group(_ topics: [SettingTopic], _ matches: Set<SettingTopic>, _ title: String? = nil) -> some View {
        let visible = topics.filter(matches.contains)
        if !visible.isEmpty {
            FlyxCard(spacing: title == nil ? 0 : 14) {
                if let title { FlyxSectionTitle(title) }
                ForEach(visible, id: \.self) { topic in
                    if topic != visible.first { Divider().overlay(FlyxTheme.hairline) }
                    setting(topic)
                }
            }
        }
    }

    @ViewBuilder
    private func setting(_ topic: SettingTopic) -> some View {
        switch topic {
        case .rules:
            NavigationLink {
                RulesView()
            } label: {
                let enabled = store.config.customRules.lazy.filter(\.enabled).count
                let subscribed = store.config.activeFeed?.rules.count ?? 0
                settingsLink("分流规则", icon: "arrow.triangle.branch",
                             detail: ("自定义 \(enabled) 条已启用", "订阅 \(subscribed) 条"))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("more.rules")
        case .logs:
            NavigationLink {
                LogsView()
            } label: {
                settingsLink("运行日志", icon: "text.alignleft")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("more.logs")
        case .engine:
            EnginePicker()
        case .network:
            Button { proxySettingsOpen = true } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("本地代理与绕过列表").font(.subheadline.weight(.medium))
                        let http = "HTTP \(store.config.settings.httpPort)"
                        let socks = "SOCKS5 \(store.config.settings.socksPort)"
                        detailPair(http, socks)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
                }
                .frame(minHeight: FlyxTheme.touchHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("more.localProxy")
        case .vpn:
            onDemandMenu
        case .activity:
            Toggle("实时活动与灵动岛", isOn: Binding(get: { store.liveActivityEnabled }, set: store.setLiveActivityEnabled))
                .font(.subheadline)
                .accessibilityIdentifier("more.liveActivity")
        case .failover:
            FailoverSetting()
        case .interrupt:
            Toggle("切换时断开旧连接", isOn: Binding(get: { store.config.interruptOnSwitch }, set: store.setInterruptOnSwitch))
                .font(.subheadline)
                .accessibilityIdentifier("more.interruptOnSwitch")
        case .theme:
            FlyxSegments("外观主题", ThemePreference.allCases,
                         selection: Binding(get: { store.config.theme }, set: store.setTheme), label: \.title) {
                themeSample($0)
            }
            .accessibilityIdentifier("more.theme")
        case .backup:
            Button {
                focused = false
                store.requestedBackup = true
                store.tab = .subscriptions
            } label: {
                settingsLink("配置备份与迁移", icon: "externaldrive")
            }
            .buttonStyle(.plain)
            .accessibilityHint("前往订阅中的备份与维护")
            .accessibilityIdentifier("more.backup")
        case .delay:
            Button { focused = false; editDelay = true } label: {
                settingsLink("延迟测试地址", icon: "speedometer")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("more.delay")
        case .about:
            NavigationLink {
                AboutView()
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: "info.circle")
                        .font(.body.weight(.medium)).foregroundStyle(FlyxTheme.accent).frame(width: 26)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("关于 FlyxMesh 与更新").font(.subheadline.weight(.semibold))
                        if store.hasAppUpdate, let latest = store.updateInfo?.version {
                            Text("可更新到 \(latest)").font(.caption.weight(.medium)).foregroundStyle(FlyxTheme.accent)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
                }
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("more.about")
        }
    }

    private func themeSample(_ theme: ThemePreference) -> some View {
        let light = Color(red: 0.97, green: 0.98, blue: 1)
        let dark = Color(red: 0.11, green: 0.15, blue: 0.20)
        let border = Color(red: 0.53, green: 0.61, blue: 0.72)
        return ZStack {
            LinearGradient(stops: [
                .init(color: theme == .dark ? dark : light, location: 0.5),
                .init(color: theme == .light ? light : dark, location: 0.5)
            ], startPoint: UnitPoint(x: 0, y: 0.2), endPoint: UnitPoint(x: 1, y: 0.8))
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 2).fill(Color(red: 0.30, green: 0.46, blue: 0.81)).frame(width: 6)
                VStack(alignment: .leading, spacing: 4) {
                    Capsule().fill(border).frame(height: 3)
                    Capsule().fill(border.opacity(0.72)).frame(width: 12, height: 3)
                }
            }.padding(5)
        }
        .frame(width: 36, height: 26)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(border, lineWidth: 1))
        .accessibilityHidden(true)
    }

    private func detailPair(_ first: String, _ second: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(verbatim: "\(first)  ·  \(second)").fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: first)
                Text(verbatim: second)
            }
        }
        .monospacedDigit().font(.caption).foregroundStyle(FlyxTheme.textMuted)
    }

    private func settingsLink(_ title: String, icon: String, detail: (String, String)? = nil) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.body.weight(.medium)).foregroundStyle(FlyxTheme.accent).frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold))
                if let detail {
                    detailPair(detail.0, detail.1)
                }
            }
            .padding(.vertical, 8)
            Spacer()
            Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
        }
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }

    private var onDemandMenu: some View {
        let tunnel = store.tunnel
        let disabled = tunnel.isSimulatorLocalMode || tunnel.isBusy || onDemandSaving
        return VStack(alignment: .leading, spacing: 2) {
            Menu {
                ForEach(OnDemandScope.options, id: \.self) { scope in
                    Button {
                        if tunnel.onDemand == .custom { replacingScope = scope }
                        else { setOnDemand(scope) }
                    } label: {
                        if tunnel.onDemand == scope { Label(scope.title, systemImage: "checkmark") }
                        else { Text(scope.title) }
                    }
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text("按需 VPN").fixedSize(horizontal: true, vertical: false)
                        Spacer()
                        scopeLabel.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("按需 VPN")
                        scopeLabel
                    }
                }
                .font(.subheadline)
                .foregroundStyle(disabled ? FlyxTheme.textMuted : FlyxTheme.textPrimary)
                .frame(maxWidth: .infinity, minHeight: FlyxTheme.touchHeight, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("按需 VPN")
                .accessibilityValue(tunnel.onDemand.title)
            }
            .disabled(disabled)
            .accessibilityIdentifier("more.onDemand")
            Text(onDemandNote).font(.caption).foregroundStyle(FlyxTheme.textMuted).fixedSize(horizontal: false, vertical: true)
        }
        .confirmationDialog("替换现有的按需规则？", isPresented: Binding(
            get: { replacingScope != nil }, set: { if !$0 { replacingScope = nil } }
        ), titleVisibility: .visible, presenting: replacingScope) { scope in
            Button("改为「\(scope.title)」", role: .destructive) { setOnDemand(scope) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("当前 VPN 配置含有自定义条件。修改后将移除这些条件。")
        }
    }

    private var scopeLabel: some View {
        HStack(spacing: 6) {
            if onDemandSaving { ProgressView().controlSize(.small) }
            Text(onDemandSaving ? "保存中" : store.tunnel.onDemand.title)
            if !store.tunnel.isSimulatorLocalMode && !onDemandSaving {
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold))
            }
        }
        .foregroundStyle(store.tunnel.isSimulatorLocalMode || store.tunnel.isBusy ? FlyxTheme.textMuted : FlyxTheme.accent)
    }

    private var onDemandNote: String {
        if store.tunnel.isSimulatorLocalMode { return "按需 VPN 仅在真机可用。" }
        switch store.tunnel.onDemand {
        case .off: return "选择自动连接 VPN 的网络。手动断开时会同时关闭按需连接。"
        case .all: return "在所有网络上按需自动连接。手动断开时会同时关闭按需连接。"
        case .wifi, .cellular: return "仅在所选网络自动连接。换网不会主动断开已有连接，手动断开会关闭按需连接。"
        case .custom: return "当前 VPN 配置使用自定义条件。"
        }
    }

    private func setOnDemand(_ scope: OnDemandScope) {
        guard !onDemandSaving, store.tunnel.onDemand != scope else { return }
        onDemandSaving = true
        Task {
            await store.setOnDemand(scope)
            onDemandSaving = false
        }
    }
}

extension AppUpdateInfo {
    func packageDescription(hasCores: Bool, includeBuild: Bool) -> String {
        var parts = [hasCores ? "全内核" : "仅 HTTPS"]
        if includeBuild, let buildNumber { parts.append("构建\u{00A0}\(buildNumber)") }
        if ipaURL != nil, size > 0 {
            parts.append(FlyxFormat.bytes(size).replacingOccurrences(of: " ", with: "\u{00A0}"))
        }
        return parts.joined(separator: " · ")
    }
}

struct AboutView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var copiedSource = false
    @State private var notesOpen = false
    @State private var unavailableInstaller: String?

    private var source: AppUpdateInfo {
        store.updateInfo ?? AppUpdateInfo(version: store.appVersionString, releaseURL: UpdateService.defaultReleasesPageURL)
    }

    private var edition: String { store.hasAppCores ? "全内核" : "仅 HTTPS" }

    var body: some View {
        FlyxPage {
            FlyxCard(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        identity.fixedSize()
                        Spacer(minLength: 0)
                        checkButton.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        identity
                        checkButton
                    }
                }
                if store.checkingUpdate {
                    HStack(spacing: 9) {
                        ProgressView().controlSize(.small)
                        Text("正在检查 iOS 更新…").font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                    }
                } else {
                    if let error = store.updateError {
                        Label(store.hasAppUpdate ? error + "以下是上次检查结果。" : error, systemImage: "exclamationmark.circle")
                            .font(.subheadline)
                            .foregroundStyle(FlyxTheme.bad)
                            .fixedSize(horizontal: false, vertical: true)
                        if !store.hasAppUpdate { releaseLink }
                    }
                    if store.hasAppUpdate, let info = store.updateInfo {
                        Divider().overlay(FlyxTheme.hairline)
                        availableUpdate(info)
                    } else if store.updateError == nil, let checked = store.updateCheckedAt {
                        Label("暂无可用更新 · \(checked.formatted(date: .omitted, time: .shortened)) 检查", systemImage: "checkmark.circle")
                            .font(.footnote).foregroundStyle(FlyxTheme.good)
                    }
                }
            }
            FlyxCard {
                FlyxSectionTitle("内核版本")
                CoreVersionList(engine: store.config.engine)
                Text("可在桌面版导出配置备份，再从 iOS 的「订阅」导入。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
            if store.hasAppCores {
                sourceCard
            }
            FlyxCard {
                FlyxSectionTitle("开源许可")
                Link("FlyxMesh · GPL-3.0", destination: URL(string: "https://github.com/iabap/flyxmesh/blob/HEAD/LICENSE")!)
                Link("sing-box / Libbox · GPL-3.0", destination: URL(string: "https://github.com/SagerNet/sing-box/blob/v1.14.7/LICENSE")!)
            }
        }
        .navigationTitle("关于 FlyxMesh")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: store.updateInfo) { _, _ in
            copiedSource = false
            notesOpen = false
            unavailableInstaller = nil
        }
        .task(id: copiedSource) {
            guard copiedSource else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copiedSource = false }
        }
    }

    private var identity: some View {
        HStack(spacing: 12) {
            FlyxBrandMark(color: FlyxTheme.accent)
                .frame(width: 44, height: 44)
                .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                FlyxSectionTitle("FlyxMesh").foregroundStyle(FlyxTheme.textPrimary)
                Text("\(store.appVersionString) · \(edition)")
                Text("构建 \(store.appBuildNumber)")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(FlyxTheme.textMuted)
        }
        .accessibilityElement(children: .combine)
    }

    private var checkButton: some View {
        Button {
            if store.checkingUpdate {
                store.cancelUpdateCheck()
            } else {
                Task { await store.checkForUpdates() }
            }
        } label: {
            Text(store.checkingUpdate ? "取消检查" : (store.updateError == nil ? "检查更新" : "重新检查"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FlyxTheme.accent)
                .frame(minHeight: FlyxTheme.touchHeight)
        }
        .accessibilityIdentifier("update.check")
    }

    private var releaseLink: some View {
        Link(destination: source.releaseURL) {
            Label("查看发布页", systemImage: "arrow.up.right")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(FlyxTheme.accent)
                .frame(minHeight: FlyxTheme.touchHeight)
        }
    }

    @ViewBuilder
    private func availableUpdate(_ info: AppUpdateInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.to.line")
                .font(.title3.weight(.medium))
                .foregroundStyle(FlyxTheme.accent)
                .frame(width: 44, height: 44)
                .background(FlyxTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(info.version).font(.title2.weight(.semibold)).monospacedDigit()
                    .accessibilityLabel("可更新到 \(info.version)")
                Text(info.packageDescription(hasCores: store.hasAppCores, includeBuild: true))
                    .font(.footnote.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
            }
        }
        .accessibilityElement(children: .combine)
        if store.updateOlderManifest && store.updateError == nil {
            Text("当前显示上次发布的清单，最新版本暂时无法确认。")
                .font(.footnote).foregroundStyle(FlyxTheme.amber)
        }
        if !info.notes.isEmpty {
            DisclosureGroup("更新说明", isExpanded: $notesOpen) {
                Text(info.notes).font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            .font(.subheadline.weight(.medium))
            .frame(minHeight: FlyxTheme.touchHeight)
        }
        if let ipa = info.ipaURL {
            Link(destination: ipa) {
                Label("下载 IPA", systemImage: "arrow.down.app")
            }
            .buttonStyle(FlyxPrimaryButtonStyle())
            .accessibilityIdentifier("update.ipa")
            adaptiveLinks {
                if let trollURL = info.trollStoreInstallURL {
                    Button("用 TrollStore 安装") { launch("TrollStore", url: trollURL) }
                        .frame(minHeight: FlyxTheme.touchHeight)
                }
                releaseLink
            }
            if unavailableInstaller == "TrollStore" {
                Text("无法打开 TrollStore。请确认已安装，或下载 IPA 后自行签名。")
                    .font(.footnote).foregroundStyle(FlyxTheme.amber)
            }
        } else {
            Text("暂时没有适用于当前版本的 IPA，请查看发布页。")
                .font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
            releaseLink
        }
    }

    private var sourceCard: some View {
        FlyxCard(spacing: 9) {
            FlyxSectionTitle("AltStore / SideStore 更新源")
            Text("添加全内核版更新源后，可在对应应用中更新并重新签名。")
                .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            adaptiveLinks {
                if let url = source.sideStoreAddSourceURL {
                    Button("添加 SideStore 源") { launch("SideStore", url: url) }
                        .frame(minHeight: FlyxTheme.touchHeight)
                }
                if let url = source.altStoreAddSourceURL {
                    Button("添加 AltStore 源") { launch("AltStore", url: url) }
                        .frame(minHeight: FlyxTheme.touchHeight)
                }
            }
            if let installer = unavailableInstaller, installer != "TrollStore" {
                Text("无法打开 \(installer)。请确认已安装，或复制地址后手动添加。")
                    .font(.footnote).foregroundStyle(FlyxTheme.amber)
            }
            Button {
                UIPasteboard.general.setItems([["public.utf8-plain-text": source.altStoreSourceURL.absoluteString]],
                                              options: [.localOnly: true])
                copiedSource = true
            } label: {
                Label(copiedSource ? "已复制源地址" : "复制源地址", systemImage: copiedSource ? "checkmark" : "doc.on.doc")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: FlyxTheme.touchHeight)
                    .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func launch(_ installer: String, url: URL) {
        unavailableInstaller = nil
        openURL(url) { accepted in
            if !accepted { unavailableInstaller = installer }
        }
    }

    private func adaptiveLinks<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { content() }.fixedSize()
            VStack(alignment: .leading, spacing: 4) { content() }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(FlyxTheme.accent)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
