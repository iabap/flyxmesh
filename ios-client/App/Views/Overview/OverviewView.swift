import FlyxMeshKit
import SwiftUI
import UIKit

struct OverviewView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var preparingSwitch = false
    @State private var copiedAddress: String?
    @State private var versionsExpanded = false
    @State private var quickSelection: QuickNodeSelection?
    @State private var actionSheet: OverviewSheet?
    @State private var scannedLink: String?
    @State private var queuedScan: String?
    @State private var retrying = false

    private enum OverviewSheet: String, Identifiable {
        case offline, manual, share, scan, ports, filter
        var id: String { rawValue }
    }

    private var snapshot: TunnelSnapshot.ConnectionStatus { store.tunnel.connectionStatus }
    private var feed: SubscriptionFeed? { store.config.activeFeed }
    private var firstRun: Bool { store.config.profiles.isEmpty && store.config.feeds.isEmpty }
    private var needsSetup: Bool { firstRun && store.config.mode != .direct && !store.tunnel.runtimeExists && !store.tunnel.isBusy }
    private var needsNodes: Bool {
        !firstRun && !store.tunnel.runtimeExists && store.activeCatalog.needsCompatibleNodes
    }

    var body: some View {
        GeometryReader { geometry in
            let wide = !needsSetup && typeSize <= .xLarge && geometry.size.width >= (typeSize > .large ? 820 : 720)
            FlyxPage(maximumWidth: wide ? 1120 : 700) {
                header
                OverviewLayout(wide: wide) {
                    connectionCard
                    updateNotice
                    if !needsSetup {
                        TrafficChart(expanded: wide).layoutValue(key: OverviewRightColumn.self, value: true)
                        subscriptionCard
                    }
                    runtimeCard.layoutValue(key: OverviewRightColumn.self, value: true)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .task(id: preparingSwitch) {
            guard preparingSwitch else { return }
            defer { preparingSwitch = false }
            let config = store.config
            let catalog = store.activeCatalog
            let currentID = store.displayedProfile?.id
            let favorites = store.favoriteKeys
            let latencies = store.latencies
            let choices = await Task.detached(priority: .userInitiated) {
                QuickNodeSelection(catalog: catalog, currentID: currentID, favorites: favorites, latencies: latencies)
            }.value
            guard !Task.isCancelled, config == store.config, store.tab == .overview else { return }
            if choices.canChoose { quickSelection = choices } else { store.showNodes() }
        }
        .sheet(item: $quickSelection) { choices in QuickNodeSheet(choices: choices) }
        .sheet(item: $actionSheet, onDismiss: {
            scannedLink = queuedScan
            queuedScan = nil
            if scannedLink != nil { actionSheet = .share }
        }) { sheet in
            switch sheet {
            case .offline: LocalImportSheet(offline: true)
            case .manual: NodeEditorSheet(node: nil)
            case .share: LocalImportSheet(offline: false, input: scannedLink ?? "")
            case .scan:
                QRScannerSheet(title: "扫描节点二维码") { text in
                    queuedScan = text
                    return nil
                }
            case .ports: LocalProxyEditor(settings: store.config.settings)
            case .filter:
                if let feed { FeedNodeFilterSheet(feed: feed) }
            }
        }
        .accessibilityIdentifier("overview")
    }

    @ViewBuilder private var updateNotice: some View {
        if store.hasAppUpdate, !store.updateDismissed, let info = store.updateInfo {
            updateBanner(info)
        }
    }

    private func updateBanner(_ info: AppUpdateInfo) -> some View {
        FlyxCard(spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "arrow.down.to.line")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(FlyxTheme.accent)
                    .frame(width: 44, height: 44)
                    .background(FlyxTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("可更新到 \(info.version)").font(.headline).monospacedDigit()
                    Text(info.packageDescription(hasCores: store.hasAppCores, includeBuild: false))
                        .font(.footnote.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                Button("稍后") { store.updateDismissed = true }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(FlyxTheme.textMuted)
                    .frame(minWidth: 44, minHeight: FlyxTheme.touchHeight)
                    .fixedSize()
            }
            NavigationLink {
                AboutView()
            } label: {
                HStack(spacing: 6) {
                    Text("查看更新")
                    Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FlyxTheme.accent)
                .frame(maxWidth: .infinity, minHeight: FlyxTheme.touchHeight)
                .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityIdentifier("overview.update")
        }
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) {
                brand.fixedSize()
                Spacer(minLength: 4)
                engineMenu.fixedSize()
            }
            VStack(alignment: .leading, spacing: 8) {
                brand
                engineMenu
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private var brand: some View {
        HStack(spacing: 9) {
            FlyxBrandMark(color: FlyxTheme.accent)
                .frame(width: 39, height: 39)
                .background(FlyxTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
            Text("FlyxMesh")
                .font(.system(.title2, weight: .bold))
                .tracking(-0.8)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var engineMenu: some View {
        Menu {
            ForEach(ProxyEngine.allCases, id: \.self) { engine in
                Button { store.setEngine(engine) } label: {
                    if store.config.engine == engine { Label(engine.title, systemImage: "checkmark") }
                    else { Text(engine.title) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "cpu")
                Text(store.config.engine.shortTitle)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold))
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(FlyxTheme.accent)
            .padding(.horizontal, 11)
            .padding(.vertical, 4)
            .frame(minHeight: 34)
            .background(FlyxTheme.accent.opacity(0.09), in: Capsule())
            .frame(minHeight: FlyxTheme.touchHeight)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("切换内核")
        .accessibilityValue(store.config.engine.title)
        .accessibilityIdentifier("overview.quickEngine")
        .disabled(store.tunnel.isBusy)
    }

    private var connectionCard: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return FlyxCard(spacing: 9) {
            HStack {
                HStack(spacing: 7) {
                    Circle().fill(snapshot.state.tone).frame(width: 7, height: 7)
                        .background(Circle().fill(snapshot.state.tone.opacity(0.12)).padding(-4))
                        .accessibilityHidden(true)
                    Text(snapshot.state.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(snapshot.state.tone)
                }
                .accessibilityIdentifier("overview.state")
                Spacer()
                if let started = snapshot.startedAt, store.tunnel.isRunning {
                    Text(started, style: .timer)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(FlyxTheme.textMuted)
                        .accessibilityLabel("已连接时长")
                }
            }
            if needsSetup {
                setup
            } else {
                layout {
                    nodeInformation
                    connectControl
                }
                if needsNodes {
                    EngineAlternatives()
                    if let feed, !feed.excludeKeywords.isEmpty {
                        Button("检查过滤", systemImage: "line.3.horizontal.decrease") { actionSheet = .filter }
                            .buttonStyle(RecoveryActionStyle())
                    }
                }
            }
            if let error = store.tunnel.updateError ?? snapshot.lastError, !error.isEmpty {
                connectionIssue(error, updateFailed: store.tunnel.isRunning && store.tunnel.updateError != nil)
            }
            FlyxSegments("分流模式", RoutingMode.allCases,
                selection: Binding(get: { store.config.mode }, set: store.setMode), label: \.title)
                .accessibilityIdentifier("overview.mode")
                .disabled(store.tunnel.isBusy)

            if !needsSetup {
                layout {
                    Button { store.tab = .subscriptions } label: {
                        Label(feed?.name ?? (firstRun ? "添加订阅" : "手动节点"), systemImage: "tray")
                            .foregroundStyle(FlyxTheme.textMuted)
                            .lineLimit(2)
                            .frame(minHeight: FlyxTheme.touchHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("当前来源")
                    .accessibilityValue(feed?.name ?? (firstRun ? "添加订阅" : "手动节点"))
                    .accessibilityHint("管理订阅")
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    Button { store.showExitDiagnostics() } label: {
                        Label("出口体检", systemImage: "waveform.path.ecg")
                            .fontWeight(.semibold)
                            .frame(minHeight: FlyxTheme.touchHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(FlyxTheme.accent)
                    .accessibilityIdentifier("overview.exitDiagnostics")
                }
                .font(.footnote)
                .padding(.bottom, -6)
            }
        }
    }

    private var offersQuickSwitch: Bool {
        store.config.mode != .direct && !firstRun && !needsNodes && !store.tunnel.isBusy &&
            (store.activeGroup == nil || store.activeGroup?.type == .selector)
    }

    private var nodeInformation: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if offersQuickSwitch { preparingSwitch = true } else { store.showNodes() }
            } label: {
                HStack(spacing: 6) {
                    if let name = store.displayedNodeName {
                        FlyxRouteFlags(flags: CountryFlag.routeFlags(for: name), size: 18)
                            .accessibilityHidden(true)
                    }
                    Text(activeNodeTitle)
                        .font(.title3.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if preparingSwitch {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: offersQuickSwitch ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(FlyxTheme.textMuted)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: FlyxTheme.touchHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("当前节点，\(activeNodeTitle)")
            .accessibilityHint(offersQuickSwitch ? "快捷切换或查看全部节点" : "前往节点列表")
            .accessibilityIdentifier("overview.activeNode")

            if strategy != nil || store.displayedProfile != nil {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 1))
                    : AnyLayout(HStackLayout(spacing: 4))
                layout {
                    if let name = strategy {
                        Group {
                            if store.activeGroup != nil, CountryFlag.flag(for: name) != "🌐" {
                                FlyxRouteLabel(name: name, size: 12)
                            } else {
                                Text(name)
                            }
                        }
                        .font(.caption).foregroundStyle(FlyxTheme.textMuted)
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
            if store.config.mode == .direct || store.activeGroup != nil {
                if name == "DIRECT" { return "直连" }
                if name == "REJECT" { return "拒绝" }
            }
            let title = store.displayedProfile.map { store.nodeLabels.title(name, for: $0.id) } ?? name
            let label = CountryFlag.unflaggedName(title)
            return label.isEmpty ? (name.contains("🇹🇼") ? "台湾" : name) : label
        }
        if store.activeGroup != nil {
            return store.tunnel.isRunning ? "等待策略组选择节点" : "连接后查看策略组节点"
        }
        if store.activeProfiles.isEmpty, !store.activeCatalog.groups.isEmpty,
           store.activeCatalog.groups.allSatisfy({ $0.type == .direct }) { return "直连策略" }
        return firstRun ? "添加节点" : needsNodes ? "暂无兼容节点" : "选择节点"
    }

    private var strategy: String? {
        guard store.config.mode != .direct else { return nil }
        return store.activeGroup?.name ?? store.displayedProfile?.protocolName.uppercased()
    }

    private var connectControl: some View {
        let running = store.tunnel.isRunning
        let busy = store.tunnel.isBusy
        let retry = !running && snapshot.lastError?.isEmpty == false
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
                Text(busy ? snapshot.state.title : running ? "断开" : retry ? "重试" : "连接")
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(busy ? FlyxTheme.textMuted : running || needsNodes ? color : FlyxTheme.onAccent)
            .padding(.horizontal, 15)
            .padding(.vertical, 5)
            .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil, minHeight: 48)
            .background(busy ? FlyxTheme.inset : running || needsNodes ? color.opacity(0.12) : color,
                        in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(ConnectButtonStyle())
        .disabled(busy)
        .accessibilityLabel(busy ? snapshot.state.title : running ? "断开连接" : retry ? "重试连接" : "连接代理")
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

    private func connectionIssue(_ error: String, updateFailed: Bool) -> some View {
        let safe = String(LogStore.redact(error).prefix(400))
        let issue = LogIssue(safe)
        let tone = updateFailed ? FlyxTheme.amber : FlyxTheme.bad
        return VStack(alignment: .leading, spacing: 6) {
            Label(updateFailed ? "新配置尚未确认" : issue?.rawValue ?? "连接未成功", systemImage: "exclamationmark.circle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tone)
            if updateFailed {
                let actual = [snapshot.engine.title, snapshot.mode.title, snapshot.activeNodeName.map(LogStore.redact)]
                    .compactMap { $0 }.joined(separator: " · ")
                Text("上次确认 \(actual)")
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineLimit(3)
            }
            Text(safe).lineLimit(4)
            if let issue {
                Text(issue.advice).font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { recoveryActions(issue, updateFailed: updateFailed) }
                VStack(alignment: .leading, spacing: 0) { recoveryActions(issue, updateFailed: updateFailed) }
            }
            .buttonStyle(RecoveryActionStyle())
        }
        .font(.footnote)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding([.top, .horizontal], 12)
        .padding(.bottom, 2)
        .background(tone.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func recoveryActions(_ issue: LogIssue?, updateFailed: Bool) -> some View {
        if updateFailed {
            Button(retrying ? "正在应用…" : "重新应用") {
                retrying = true
                Task {
                    defer { retrying = false }
                    await store.retryTunnelUpdate()
                }
            }
            .disabled(retrying || store.tunnel.isBusy)
            .accessibilityIdentifier("overview.retryConfig")
        }
        switch issue {
        case .port:
            Button(store.tunnel.runtimeExists ? "查看端口" : "修改端口") { actionSheet = .ports }
        case .auth where feed != nil, .sync:
            Button("管理订阅") { store.tab = .subscriptions }
        case .auth, .nodes, .network, .tls:
            Button("检查节点") { store.showNodes() }
        case .timeout, .dns:
            Button("出口体检") { store.showExitDiagnostics() }
        case .permission, nil:
            EmptyView()
        }
        NavigationLink("查看日志") { LogsView() }.accessibilityIdentifier("overview.logs")
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("添加第一条线路")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text("先选择来源，确认节点后再连接。")
                .font(.subheadline)
                .foregroundStyle(FlyxTheme.textMuted)
            Button { store.tab = .subscriptions } label: {
                setupRow("导入在线订阅", "粘贴链接或扫描订阅二维码", icon: "link", primary: true)
            }
            .accessibilityIdentifier("overview.addSubscription")
            Button { actionSheet = .offline } label: {
                setupRow("离线导入", "从本地文件或配置文本添加", icon: "folder")
            }
            .accessibilityIdentifier("overview.addOffline")
            Menu {
                Button("新增 HTTPS 节点", systemImage: "plus") { actionSheet = .manual }
                Button("粘贴分享链接", systemImage: "link") { actionSheet = .share }
                Button("扫描节点二维码", systemImage: "qrcode.viewfinder") { actionSheet = .scan }
            } label: {
                setupRow("添加节点", "手动填写、粘贴分享链接或扫码", icon: "plus")
            }
            .accessibilityIdentifier("overview.addNode")
            Divider()
        }
        .buttonStyle(.plain)
    }

    private func setupRow(_ title: String, _ detail: String, icon: String, primary: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(FlyxTheme.accent)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(primary ? FlyxTheme.accent : FlyxTheme.textPrimary)
                Text(detail).font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(FlyxTheme.textMuted)
        }
        .multilineTextAlignment(.leading)
        .padding(12)
        .background(primary ? FlyxTheme.accent.opacity(0.09) : FlyxTheme.inset,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }

    private var subscriptionCard: some View {
        FlyxCard(spacing: 8) {
            HStack {
                FlyxSectionTitle("订阅流量")
                Spacer()
                if let feed, feed.url != nil {
                    SubscriptionRefreshButton(feed: feed)
                        .padding(.vertical, -6)
                        .accessibilityIdentifier("overview.syncFeed")
                }
            }
            if let feed {
                Button { store.tab = .subscriptions } label: {
                    HStack(spacing: 5) {
                        Text(feed.name).font(.subheadline.weight(.medium)).lineLimit(2)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .foregroundStyle(FlyxTheme.textMuted)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .padding(.vertical, -8)
                }
                .buttonStyle(.plain)
                .accessibilityHint("管理订阅")
                QuotaDetails(meta: feed.meta)
                SubscriptionSyncNotice(feed: feed)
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

    private func listener(_ name: String, port: UInt16, preferred: Int) -> some View {
        let address = "127.0.0.1:\(port)"
        let copied = copiedAddress == address
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) :
            AnyLayout(HStackLayout(spacing: 6))
        return VStack(alignment: .leading, spacing: 3) {
            layout {
                Text("本地 \(name) 代理").font(.subheadline)
                if !typeSize.isAccessibilitySize { Spacer() }
                Button {
                    UIPasteboard.general.string = address
                    copiedAddress = address
                    FlyxFeedback.completed()
                } label: {
                    Label {
                        Text(verbatim: address)
                    } icon: {
                        Image(systemName: copied ? "checkmark.circle.fill" : "document.on.document")
                    }
                    .font(.system(.caption, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(copied ? FlyxTheme.good : FlyxTheme.accent)
                    .frame(minHeight: FlyxTheme.touchHeight)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(copied ? "已复制本地 \(name) 地址" : "复制本地 \(name) 地址")
                .accessibilityValue(address)
                .accessibilityIdentifier(name == "HTTP" ? "overview.copyProxy" : "overview.copySocks")
            }
            if Int(port) != preferred {
                Text("当前使用 \(String(port))，设置中的端口为 \(String(preferred))。")
                    .font(.caption).foregroundStyle(FlyxTheme.textMuted)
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
            let engine = store.tunnel.isRunning ? snapshot.engine : store.config.engine
            DisclosureGroup(isExpanded: $versionsExpanded) {
                CoreVersionList(engine: engine).padding(.top, 6)
            } label: {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) :
                    AnyLayout(HStackLayout(spacing: 8))
                layout {
                    Text("内核版本")
                    if !typeSize.isAccessibilitySize { Spacer() }
                    if !versionsExpanded {
                        Text(engine.versionLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(FlyxTheme.textMuted)
                    }
                }
                    .font(.subheadline)
                    .foregroundStyle(FlyxTheme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(minHeight: FlyxTheme.touchHeight)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("overview.coreVersions")
            Divider().overlay(FlyxTheme.hairline)
            FailoverSetting()
            Divider().overlay(FlyxTheme.hairline)
            if let port = snapshot.localProxyPort, store.tunnel.isRunning {
                listener("HTTP", port: port, preferred: store.config.settings.httpPort)
                if snapshot.engine == .xray, let socks = snapshot.localSOCKSPort {
                    listener("SOCKS5", port: socks, preferred: store.config.settings.socksPort)
                }
            } else {
                LabeledContent("本地 HTTP 代理", value: "未监听").font(.subheadline)
            }
            if store.tunnel.isSimulatorLocalMode {
                Label("模拟器本地模式 · 仅监听 127.0.0.1", systemImage: "iphone")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.textMuted)
            }
        }
        .task(id: copiedAddress) {
            guard copiedAddress != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copiedAddress = nil }
        }
    }
}

private enum OverviewRightColumn: LayoutValueKey {
    static let defaultValue = false
}

/// Keep the live chart and its review selection mounted when rotating or
/// resizing a window. Only the position and width of each card change.
private struct OverviewLayout: Layout {
    let wide: Bool
    private let spacing: CGFloat = 14

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return CGSize(width: width, height: arrange(subviews, width: width))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(subviews, width: bounds.width, origin: bounds.origin)
    }

    private func arrange(_ subviews: Subviews, width: CGFloat, origin: CGPoint? = nil) -> CGFloat {
        let column = wide ? max(0, (width - spacing) / 2) : width
        let size = ProposedViewSize(width: column, height: nil)
        var heights: [CGFloat] = [0, 0]
        for card in subviews {
            let index = wide && card[OverviewRightColumn.self] ? 1 : 0
            if heights[index] > 0 { heights[index] += spacing }
            if let origin {
                card.place(at: CGPoint(x: origin.x + CGFloat(index) * (column + spacing),
                                       y: origin.y + heights[index]), anchor: .topLeading, proposal: size)
            }
            heights[index] += card.sizeThatFits(size).height
        }
        return max(heights[0], heights[1])
    }
}

struct EnginePicker: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            FlyxSegments("代理内核", ProxyEngine.allCases,
                         selection: Binding(get: { store.config.engine }, set: store.setEngine), label: \.shortTitle)
                .accessibilityIdentifier("engine.picker")
                .disabled(store.tunnel.isBusy)
            if store.tunnel.isSimulatorLocalMode, store.config.engine != .https {
                Text("模拟器连接使用内置 HTTPS。").font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
        }
    }
}

struct FailoverSetting: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        let plan = store.failoverPlan
        let detail = status(for: plan).map { "\($0) · \(plan.description)" } ?? plan.description
        VStack(alignment: .leading, spacing: 4) {
            Toggle("自动故障转移", isOn: Binding(get: { store.config.autoFailover }, set: store.setAutoFailover))
                .font(.subheadline)
                .accessibilityHint(detail)
                .accessibilityIdentifier("engine.autoFailover")
            Text(detail)
                .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func status(for plan: FailoverPlan) -> String? {
        guard store.config.autoFailover else { return nil }
        guard !plan.candidates.isEmpty else { return "已暂停" }
        guard store.tunnel.isRunning else { return "待连接" }
        let snapshot = store.tunnel.connectionStatus
        guard store.tunnel.updateError == nil, snapshot.engine == store.config.engine,
              snapshot.mode == store.config.mode, snapshot.activeFeedID == store.config.activeFeedID else {
            return "等待配置生效"
        }
        return "监测中"
    }
}

private extension ProxyEngine {
    var versionText: String {
        if self == .https { return "原生" }
        guard let version = coreVersion, !version.isEmpty else { return isLinked ? "已集成" : "未集成" }
        return version.hasPrefix("v") ? version : "v" + version
    }

    var versionLabel: String { "\(shortTitle) · \(versionText)" }
}

struct CoreVersionList: View {
    let engine: ProxyEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(ProxyEngine.allCases, id: \.self) { item in
                let current = engine == item
                LabeledContent {
                    Text(item.versionText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(current ? FlyxTheme.accent : FlyxTheme.textMuted)
                } label: {
                    Text(current ? "\(item.shortTitle) · 当前" : item.shortTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(current ? FlyxTheme.accent : FlyxTheme.textPrimary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct EngineAlternatives: View {
    @Environment(AppStore.self) private var store
    @State private var matches: [ActiveNodeCatalog.EngineMatch] = []
    @State private var sourceID: UUID?

    private var detail: String {
        let config = store.config
        guard let feed = config.activeFeed else {
            return "请检查手动节点是否支持 \(config.engine.shortTitle)，也可以在「订阅」启用其他来源。"
        }
        if !feed.excludeKeywords.isEmpty {
            return "筛选后没有适用于 \(config.engine.shortTitle) 的节点，请检查排除关键词。"
        }
        return "此订阅暂无适用于 \(config.engine.shortTitle) 的节点。"
    }

    var body: some View {
        let source = store.activeCatalog
        VStack(alignment: .leading, spacing: 6) {
            Text(detail).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
            if sourceID == source.id, let first = matches.first {
                if matches.count == 1 {
                    Button("切换到 \(first.engine.shortTitle) · \(first.count) 个节点") { select(first) }
                        .buttonStyle(.bordered)
                } else {
                    Menu {
                        ForEach(matches) { match in
                            Button("\(match.engine.shortTitle) · \(match.count) 个节点") { select(match) }
                        }
                    } label: {
                        Label("切换到兼容内核", systemImage: "cpu")
                    }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(FlyxTheme.onAccent)
                }
            }
        }
        .tint(FlyxTheme.accent)
        .task(id: source.id) {
            let engines = ProxyEngine.allCases.filter { $0.isLinked && (!store.tunnel.isSimulatorLocalMode || $0 == .https) }
            let result = await Task.detached(priority: .userInitiated) { source.matchingEngines(engines) }.value
            guard !Task.isCancelled, store.activeCatalog.id == source.id else { return }
            matches = result
            sourceID = source.id
        }
    }

    private func select(_ option: ActiveNodeCatalog.EngineMatch) {
        guard !store.tunnel.isBusy, store.activeCatalog.id == sourceID, matches.contains(option) else { return }
        store.setEngine(option.engine)
    }
}

private struct RecoveryActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(FlyxTheme.accent)
            .frame(minHeight: FlyxTheme.touchHeight)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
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
