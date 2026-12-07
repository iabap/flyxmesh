import FlyxMeshKit
import SwiftUI
import UIKit

struct OverviewView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var snapshot: TunnelSnapshot { store.tunnel.snapshot }
    private var feed: SubscriptionFeed? { store.config.activeFeed }

    var body: some View {
        FlyxPage {
            header
            if store.hasAppUpdate, !store.updateDismissed, let info = store.updateInfo {
                updateBanner(info)
            }
            connectionCard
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
            FlyxBadge(title: snapshot.state.title, tone: snapshot.state.tone, symbol: "circle.fill")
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
        FlyxCard(spacing: 13) {
            HStack {
                FlyxSectionTitle("代理连接")
                Spacer()
                if let started = snapshot.startedAt, store.tunnel.isRunning {
                    Text(started, style: .timer)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(FlyxTheme.textMuted)
                        .accessibilityLabel("已连接时长")
                }
            }
            connectControl
            if let error = snapshot.lastError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.bad)
            }
            Button { store.showNodes() } label: {
                HStack(spacing: 10) {
                    Group {
                        if let name = store.displayedNodeName {
                            FlyxFlagView(flag: CountryFlag.flag(for: name), size: 20)
                        } else {
                            Image(systemName: "globe").foregroundStyle(FlyxTheme.accent)
                        }
                    }
                    .frame(width: 26)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(store.displayedNodeName.map(CountryFlag.unflaggedName) ?? "选择节点")
                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(activeNodeCaption)
                            .font(.caption2)
                            .foregroundStyle(FlyxTheme.textMuted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(FlyxTheme.textMuted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .flyxInputSurface()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("overview.activeNode")

            Picker("分流模式", selection: Binding(get: { store.config.mode }, set: store.setMode)) {
                ForEach(RoutingMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("overview.mode")

            metrics
            TrafficChart(samples: snapshot.samples, running: store.tunnel.isRunning)
        }
    }

    private var activeNodeCaption: String {
        if let group = store.activeGroup, let feed { return "\(group.name) · \(feed.name)" }
        guard let profile = store.activeProfile else { return "当前节点" }
        return [profile.protocolName.uppercased(),
                store.config.feeds.first(where: { $0.id == profile.feed })?.name ?? "手动节点"].joined(separator: " · ")
    }

    private var connectControl: some View {
        let running = store.tunnel.isRunning
        let busy = store.tunnel.isBusy
        let color = running ? FlyxTheme.good : FlyxTheme.accent
        return Button {
            Task { await store.toggleConnection() }
        } label: {
            VStack(spacing: 7) {
                ZStack {
                    Circle().strokeBorder(color.opacity(running ? 0.27 : 0.15), lineWidth: 1)
                        .frame(width: 87, height: 87)
                    Circle().strokeBorder(color.opacity(running ? 0.42 : 0.21), lineWidth: 1)
                        .frame(width: 76, height: 76)
                    Circle().fill(running ? color.opacity(0.13) : FlyxTheme.accent)
                        .frame(width: 63, height: 63)
                    if busy {
                        ProgressView().tint(FlyxTheme.onAccent)
                    } else {
                        Image(systemName: "power")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(running ? FlyxTheme.good : FlyxTheme.onAccent)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: running)
                Text(busy ? snapshot.state.title : running ? "断开连接" : "连接代理")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(running ? FlyxTheme.good : FlyxTheme.accent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(ConnectButtonStyle())
        .disabled(busy)
        .accessibilityIdentifier("overview.connect")
    }

    private var metrics: some View {
        let latest = store.tunnel.isRunning ? snapshot.samples.last : nil
        let up = latest.map { FlyxFormat.rate($0.uploadedBytes) } ?? "—"
        let down = latest.map { FlyxFormat.rate($0.downloadedBytes) } ?? "—"
        let node = store.displayedProfile
        let delay = node.flatMap { store.latencies[$0.id] }
        let testing = node.map { store.testingNodes.contains($0.id) } ?? false
        return HStack(spacing: 0) {
            metric("↑ 上行", value: up, color: FlyxTheme.good)
            Rectangle().fill(FlyxTheme.hairline).frame(width: 1, height: 24)
            metric("↓ 下行", value: down, color: FlyxTheme.accent)
            Rectangle().fill(FlyxTheme.hairline).frame(width: 1, height: 24)
            Button {
                if let node { Task { await store.ping(node) } }
            } label: {
                metric("当前延迟", value: testing ? "测速中" : delay?.latencyMS.map { "\($0) ms" } ?? "—",
                       color: delay?.latencyMS.map(FlyxTheme.latency) ?? FlyxTheme.textMuted)
            }
            .buttonStyle(.plain)
            .disabled(node == nil || testing)
            .accessibilityHint("轻点测试当前节点延迟")
            .accessibilityIdentifier("overview.ping")
        }
    }

    private func metric(_ label: String, value: String, color: Color) -> some View {
        VStack(spacing: 4) {
            Text(label).font(.caption2).foregroundStyle(FlyxTheme.textMuted)
            Text(value).font(.system(.subheadline, design: .monospaced, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, minHeight: 40)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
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
            EnginePicker()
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
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.67), value: configuration.isPressed)
    }
}
