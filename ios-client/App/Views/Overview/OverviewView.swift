import FlyxMeshKit
import SwiftUI
import UIKit

struct OverviewView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize

    private var snapshot: TunnelSnapshot { store.tunnel.snapshot }
    private var feed: SubscriptionFeed? { store.config.activeFeed }

    var body: some View {
        FlyxPage {
            header
            connectionCard
            if store.hasAppUpdate, !store.updateDismissed, let info = store.updateInfo {
                updateBanner(info)
            }
            TrafficChart(samples: snapshot.samples, running: store.tunnel.isRunning)
            subscriptionCard
            runtimeCard
        }
        .toolbar(.hidden, for: .navigationBar)
        .accessibilityIdentifier("overview")
    }

    private func updateBanner(_ info: AppUpdateInfo) -> some View {
        FlyxCard(spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.title3)
                    .foregroundStyle(FlyxTheme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("发现新版本 \(info.version)").font(.subheadline.weight(.semibold))
                    Text(info.size > 0 ? "安装包约 \(FlyxFormat.bytes(info.size)) · 支持 AltStore / SideStore / TrollStore 升级" : "前往「关于 FlyxMesh」查看更新说明与安装方式")
                        .font(.caption)
                        .foregroundStyle(FlyxTheme.textMuted)
                }
                Spacer(minLength: 4)
                Button("稍后") { store.updateDismissed = true }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(FlyxTheme.textMuted)
            }
            HStack(spacing: 10) {
                Button("查看更新") { store.tab = .more }
                    .buttonStyle(FlyxPrimaryButtonStyle())
                Link("发布页", destination: info.releaseURL)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            FlyxBrandMark(color: FlyxTheme.accent)
                .frame(width: 39, height: 39)
                .background(FlyxTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            Text("FlyxMesh")
                .font(.system(.title2, weight: .bold))
                .tracking(-0.8)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            Menu {
                ForEach(ProxyEngine.allCases, id: \.self) { engine in
                    Button { store.setEngine(engine) } label: {
                        if store.config.engine == engine { Label(engine.title, systemImage: "checkmark") }
                        else { Text(engine.title) }
                    }
                }
            } label: {
                FlyxBadge(title: store.config.engine.shortTitle, tone: FlyxTheme.accent,
                          symbol: "cpu")
            }
            .accessibilityLabel("切换内核")
            .accessibilityIdentifier("overview.quickEngine")
        }
        .padding(.vertical, 5)
    }

    private var connectionCard: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return FlyxCard(spacing: 11) {
            HStack {
                FlyxBadge(title: snapshot.state.title, tone: snapshot.state.tone, symbol: "circle.fill")
                    .accessibilityIdentifier("overview.state")
                Spacer()
                if let started = snapshot.startedAt, store.tunnel.isRunning {
                    Text(started, style: .timer)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(FlyxTheme.textMuted)
                        .accessibilityLabel("已连接时长")
                }
            }
            layout {
                nodeInformation
                connectControl
            }
            if let error = snapshot.lastError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.bad)
            }
            Picker("分流模式", selection: Binding(get: { store.config.mode }, set: store.setMode)) {
                ForEach(RoutingMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("overview.mode")

            HStack {
                Text("来源 · \(feed?.name ?? "手动节点")")
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineLimit(2)
                    .accessibilityLabel("当前来源")
                    .accessibilityValue(feed?.name ?? "手动节点")
                Spacer(minLength: 8)
                Button { store.showExitDiagnostics() } label: {
                    Text("出口体检")
                        .fontWeight(.semibold)
                        .frame(minHeight: FlyxTheme.touchHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(FlyxTheme.accent)
                .accessibilityIdentifier("overview.exitDiagnostics")
            }
            .font(.caption)
        }
    }

    private var nodeInformation: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { store.showNodes() } label: {
                HStack(spacing: 6) {
                    if let name = store.displayedNodeName {
                        FlyxFlagView(flag: CountryFlag.flag(for: name), size: 18)
                            .accessibilityHidden(true)
                    }
                    Text(activeNodeTitle)
                        .font(.title3.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(FlyxTheme.textMuted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: FlyxTheme.touchHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("当前节点，\(activeNodeTitle)")
            .accessibilityHint("前往节点列表")
            .accessibilityIdentifier("overview.activeNode")

            if strategy != nil || store.displayedProfile != nil {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
                    : AnyLayout(HStackLayout(spacing: 4))
                layout {
                    if let name = strategy {
                        Text(name).font(.caption).foregroundStyle(FlyxTheme.textMuted)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    }
                    if let node = store.displayedProfile {
                        latencyControl(node)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var activeNodeTitle: String {
        if let name = store.displayedNodeName {
            if name == "DIRECT" { return "直连" }
            if name == "REJECT" { return "拒绝" }
            let label = CountryFlag.unflaggedName(name)
            return label.isEmpty ? name : label
        }
        if store.activeGroup != nil {
            return store.tunnel.isRunning ? "等待策略组选择节点" : "连接后查看策略组节点"
        }
        return "选择节点"
    }

    private var strategy: String? {
        guard store.config.mode != .direct else { return nil }
        return store.activeGroup?.name ?? store.displayedProfile?.protocolName.uppercased()
    }

    private var connectControl: some View {
        let running = store.tunnel.isRunning
        let busy = store.tunnel.isBusy
        let color = running ? FlyxTheme.good : FlyxTheme.accent
        return Button {
            Task { await store.toggleConnection() }
        } label: {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.small).tint(FlyxTheme.textMuted)
                } else {
                    Image(systemName: "power").accessibilityHidden(true)
                }
                Text(busy ? snapshot.state.title : running ? "断开" : "连接")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(busy ? FlyxTheme.textMuted : running ? color : FlyxTheme.onAccent)
            .padding(.horizontal, 12)
            .frame(minHeight: FlyxTheme.touchHeight)
            .background(busy ? FlyxTheme.inset : running ? color.opacity(0.12) : color,
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(ConnectButtonStyle())
        .disabled(busy)
        .accessibilityLabel(busy ? snapshot.state.title : running ? "断开连接" : "连接代理")
        .accessibilityIdentifier("overview.connect")
    }

    private func latencyControl(_ node: ProxyProfile) -> some View {
        let testing = store.testingNodes.contains(node.id)
        return Button {
            Task { await store.ping(node) }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "timer").font(.caption2.weight(.semibold))
                    .foregroundStyle(FlyxTheme.accent).accessibilityHidden(true)
                LatencyBadge(result: store.latencies[node.id], testing: testing)
            }
            .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(testing)
        .accessibilityHint("轻点测试当前节点延迟")
        .accessibilityIdentifier("overview.ping")
    }

    private var subscriptionCard: some View {
        FlyxCard(spacing: 11) {
            HStack {
                FlyxSectionTitle("订阅流量")
                Spacer()
                if let feed, feed.url != nil {
                    Button {
                        Task { await store.sync(feed) }
                    } label: {
                        Label(store.syncing.contains(feed.id) ? "同步中" : "同步", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.semibold))
                    }
                    .disabled(store.syncing.contains(feed.id))
                    .accessibilityIdentifier("overview.syncFeed")
                }
            }
            if let feed {
                Text(feed.name).font(.subheadline.weight(.medium)).lineLimit(2)
                QuotaDetails(meta: feed.meta)
            } else {
                Button {
                    store.tab = .subscriptions
                } label: {
                    HStack(spacing: 11) {
                        FlyxEmpty(title: "添加订阅", message: "导入订阅链接或配置文件，获取节点与流量配额。", icon: "tray.and.arrow.down")
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .foregroundStyle(FlyxTheme.textMuted)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("overview.addSubscription")
            }
        }
    }

    private var runtimeCard: some View {
        FlyxCard(spacing: 12) {
            HStack {
                FlyxSectionTitle("运行详情")
                Spacer()
                FlyxBadge(title: "LAN 直连保护", tone: FlyxTheme.good, symbol: "checkmark.shield")
            }
            EngineRuntimeDetails()
            LabeledContent("本地 HTTP 代理") {
                if let port = snapshot.localProxyPort, store.tunnel.isRunning {
                    Button {
                        UIPasteboard.general.string = "127.0.0.1:\(port)"
                        FlyxFeedback.tap()
                    } label: {
                        Label {
                            Text(verbatim: "127.0.0.1:\(port)")
                        } icon: {
                            Image(systemName: "document.on.document")
                        }
                        .font(.system(.caption, design: .monospaced))
                        .monospacedDigit()
                    }
                    .accessibilityLabel("复制本地代理地址")
                    .accessibilityIdentifier("overview.copyProxy")
                } else {
                    Text("未监听").foregroundStyle(FlyxTheme.textMuted)
                }
            }.font(.subheadline)
            if store.tunnel.isSimulatorLocalMode {
                Label("模拟器本地模式 · 仅监听 127.0.0.1", systemImage: "iphone")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.textMuted)
            }
        }
    }
}

struct EnginePicker: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("代理内核", selection: Binding(get: { store.config.engine }, set: store.setEngine)) {
                ForEach(ProxyEngine.allCases, id: \.self) { Text($0.shortTitle).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("engine.picker")
            EngineRuntimeDetails()
        }
    }
}

private struct EngineRuntimeDetails: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            CoreStatusBadges()
            if store.tunnel.isSimulatorLocalMode, store.config.engine != .https {
                Text("模拟器连接使用内置 HTTPS。")
                    .font(.caption2).foregroundStyle(FlyxTheme.textMuted)
            }
            Toggle("自动故障转移", isOn: Binding(get: { store.config.autoFailover }, set: store.setAutoFailover))
                .font(.subheadline)
                .accessibilityIdentifier("engine.autoFailover")
        }
    }
}

struct CoreStatusBadges: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let bundled = FlyxCoreAvailability.isMihomoLinked && FlyxCoreAvailability.isXrayLinked
            FlyxBadge(title: bundled ? "FlyxCore 已集成" : "未集成 FlyxCore",
                      tone: bundled ? FlyxTheme.good : FlyxTheme.textMuted, symbol: "cpu")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { versions }
                VStack(alignment: .leading, spacing: 4) { versions }
            }
        }
    }

    private var versions: some View {
        ForEach([ProxyEngine.mihomo, .singbox, .xray], id: \.self) { engine in
            let version = engine.coreVersion.map { $0.hasPrefix("v") ? $0 : "v" + $0 }
            FlyxBadge(title: "\(engine.shortTitle) \(version ?? "未集成")",
                      tone: engine.isLinked ? FlyxTheme.accent : FlyxTheme.textMuted)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

private struct ConnectButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.84 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}
