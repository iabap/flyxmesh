import FlyxMeshKit
import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var showIP = false
    @State private var copiedIP = false
    @State private var issuesOnly = false
    @State private var customURL = ""
    @State private var traceInput = ""
    @State private var jumpToTrace = false
    @FocusState private var editingTrace: Bool
    @FocusState private var editingCustom: Bool
    @FocusState private var editingConnectionSearch: Bool
    @State private var connectionSearch = ""
    @State private var connectionFilter = ConnectionFilter.all
    @State private var since: Date?

    private enum ConnectionFilter: String, CaseIterable {
        case all = "全部", direct = "直连", proxy = "代理", reject = "拦截", failed = "失败"
        func matches(_ record: ConnectionRecord) -> Bool {
            switch self {
            case .all: true
            case .direct: record.actualAction == .direct
            case .proxy: record.actualAction == .proxy
            case .reject: record.actualAction == .reject
            case .failed: connectionFailure(record) != nil
            }
        }
    }
    @State private var detail: RuleDetail?

    private var targets: [SiteTarget] { [store.customSite].compactMap { $0 } + SiteTarget.presets }
    private var issues: [SiteTarget] {
        targets.filter { target in
            guard let result = store.siteResults[target.id] else { return false }
            return result.state != .ok
        }
    }
    private var checking: Bool { !store.checkingSites.isEmpty }

    var body: some View {
        @Bindable var store = store
        ScrollViewReader { scroll in
            FlyxPage {
                FlyxSegments("检测方式", DiagnosticsSection.allCases, selection: $store.diagnosticsSection, label: \.rawValue)
                    .accessibilityIdentifier("diagnostics.section")

                switch store.diagnosticsSection {
                case .health:
                    exitCard
                    domainTraceCard.id("domainTrace")
                    probeControls
                    siteGrid { target in
                        traceInput = target.id == "custom"
                            ? DiagnosticAddressPreview(target.url.absoluteString)?.origin ?? target.url.absoluteString
                            : target.url.absoluteString
                        scroll.scrollTo("domainTrace", anchor: .top)
                        startDomainTrace()
                    }
                case .connections:
                    connections
                case .matrix:
                    ComparisonView()
                }
            }
            .onChange(of: store.diagnosticsSection) {
                if jumpToTrace, store.diagnosticsSection == .health {
                    jumpToTrace = false
                    scroll.scrollTo("domainTrace", anchor: .top)
                }
            }
        }
        .navigationTitle("检测")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $detail) { item in
            QuickRuleSheet(detail: item) { target in
                store.resetDomainTrace()
                traceInput = target
                jumpToTrace = true
                store.diagnosticsSection = .health
            }
        }
        .onChange(of: store.exitInfo?.ip) { showIP = false; copiedIP = false }
        .task(id: copiedIP) {
            guard copiedIP else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copiedIP = false
        }
        .onChange(of: scenePhase) { if scenePhase != .active { hidePrivateDetails() } }
        .onChange(of: issues.isEmpty) { if issues.isEmpty { issuesOnly = false } }
        .onChange(of: store.tab) { if store.tab != .diagnostics { hidePrivateDetails() } }
        .onChange(of: store.diagnosticsSection) { hidePrivateDetails() }
        .onChange(of: store.tunnel.connectionGeneration) {
            since = nil
            connectionFilter = .all
            detail = nil
        }
        .task(id: readingConnections) {
            if readingConnections { await store.tunnel.refresh(includeConnections: true) }
        }
        .accessibilityIdentifier("diagnostics")
    }

    private var exitCard: some View {
        FlyxCard(spacing: 12) {
            HStack {
                FlyxSectionTitle("出口信息")
                Spacer()
                if store.checkingExit { ProgressView().controlSize(.small) }
                Button("刷新", systemImage: "arrow.clockwise") {
                    showIP = false
                    Task { await store.checkExit() }
                }
                .font(.subheadline.weight(.medium))
                .disabled(store.checkingExit)
                .accessibilityIdentifier("diagnostics.refreshExit")
            }
            if store.tunnel.connectionStatus.state == .stopped {
                Label("代理未连接，出口查询和站点检测将使用当前网络直连。", systemImage: "network")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
            if store.tunnel.updateError != nil {
                Label("节点切换未确认。刷新只检测当前隧道的实际出口，可能仍是原节点。", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let info = store.exitInfo {
                VStack(alignment: .leading, spacing: 7) {
                    if !info.ip.isEmpty { exitAddress(info.ip) }

                    Grid(alignment: .topLeading, horizontalSpacing: 11, verticalSpacing: 7) {
                        GridRow {
                            exitField("国家 / 地区", info)
                            exitField("城市", info.city)
                        }
                        GridRow {
                            exitField("运营商", info.isp)
                            exitField("ASN", info.asn)
                        }
                    }
                }
            } else if let error = store.exitError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(FlyxTheme.bad)
            } else {
                Text(store.checkingExit ? "正在获取出口 IP…" : "刷新以查看出口 IP、地理位置与运营商。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
        }
    }

    private func exitAddress(_ ip: String) -> some View {
        let visible = ip.replacingOccurrences(of: ":", with: ":\u{200B}")
        let address = Text(showIP ? visible : (ip.contains(":") ? "••••:••••:••••" : "•••.•••.•••.•••"))
            .font(.system(.subheadline, design: .monospaced).weight(.medium))
            .accessibilityLabel(showIP ? ip : "IP 已隐藏")
        return ViewThatFits(in: .horizontal) {
            HStack {
                address.fixedSize()
                Spacer(minLength: 5)
                addressActions(ip).fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                address.fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
                addressActions(ip).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 8))
    }

    private func addressActions(_ ip: String) -> some View {
        HStack(spacing: 7) {
            Button(showIP ? "隐藏 IP" : "显示 IP") { showIP.toggle() }
                .font(.caption.weight(.semibold))
                .frame(minHeight: FlyxTheme.touchHeight)
                .accessibilityIdentifier("diagnostics.revealIP")
            Button {
                UIPasteboard.general.setItems([["public.utf8-plain-text": ip]], options: [.localOnly: true])
                copiedIP = true
                FlyxFeedback.tap()
                AccessibilityNotification.Announcement("出口 IP 已复制").post()
            } label: {
                Image(systemName: copiedIP ? "checkmark" : "document.on.document")
                    .foregroundStyle(copiedIP ? FlyxTheme.good : FlyxTheme.accent)
                    .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(copiedIP ? "出口 IP 已复制" : "复制 IP")
            .accessibilityIdentifier("diagnostics.copyIP")
        }
    }

    private func region(_ info: ExitInfo) -> (name: String, flag: String) {
        let code = info.countryCode?.uppercased()
        let name = info.country.flatMap { $0.isEmpty ? nil : $0 }
            ?? code.flatMap { Locale(identifier: "en").localizedString(forRegionCode: $0 == "UK" ? "GB" : $0) }
            ?? info.region
        let flag = code.flatMap(CountryFlag.flag(forCountryCode:)) ?? CountryFlag.flag(for: name)
        return (CountryFlag.displayName(strippingLeadingFlag: name), flag)
    }

    private func exitField(_ title: String, _ info: ExitInfo) -> some View {
        let value = region(info)
        return exitField(title, value.name, flag: value.flag)
    }

    private func exitField(_ title: String, _ value: String, flag: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(FlyxTheme.textMuted)
            HStack(spacing: 4) {
                if let flag, !value.isEmpty { FlyxFlagView(flag: flag, size: 13) }
                Text(value.isEmpty ? "—" : value)
            }
            .font(.footnote.weight(.medium)).monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var probeControls: some View {
        FlyxCard(spacing: 11) {
            HStack {
                FlyxSectionTitle("站点检测")
                Spacer()
                Button(checking ? "停止检测" : store.customSite == nil ? "一键检测全部" : "检测预设站点") {
                    if checking { store.cancelSiteChecks() }
                    else {
                        issuesOnly = false
                        store.probe(SiteTarget.presets)
                    }
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("diagnostics.probeAll")
            }
            if checking {
                let done = max(0, store.siteBatchSize - store.checkingSites.count)
                ProgressView(value: Double(done), total: Double(max(1, store.siteBatchSize)))
                Text("检测中 · 已完成 \(done) / \(store.siteBatchSize)")
                    .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
            }
            let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                               : AnyLayout(HStackLayout(spacing: 8))
            layout {
                diagnosticField("https:// 自定义站点", value: $customURL, focus: $editingCustom,
                                id: "diagnostics.customURL", submit: probeCustom)
                Button("检测", action: probeCustom)
                    .buttonStyle(FlyxPrimaryButtonStyle(expanded: false))
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(customURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              checking)
                    .accessibilityIdentifier("diagnostics.probeCustom")
            }
            addressOptions($customURL, focus: $editingCustom, id: "diagnostics.customOrigin")
            if let custom = store.customSite {
                HStack {
                    Text(custom.name).lineLimit(1).truncationMode(.middle).foregroundStyle(FlyxTheme.textMuted)
                    Spacer()
                    Button("移除", action: store.removeCustomSite).disabled(checking)
                }.font(.footnote)
            }
            if !store.siteResults.isEmpty { siteSummary }
        }
    }

    private var siteSummary: some View {
        let stats = ProbeSummary(Array(store.siteResults.values))
        let median = stats.medianMS.map { " · 响应中位 \($0) ms" } ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            Divider().overlay(FlyxTheme.hairline)
            Text("已检测 \(stats.completed)/\(targets.count)\(median)")
                .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
            ViewThatFits(in: .horizontal) {
                HStack { probeCounts(stats) }
                VStack(alignment: .leading) { probeCounts(stats) }
            }
            if stats.issues > 0 {
                ViewThatFits(in: .horizontal) {
                    HStack { retryControls(stats) }
                    VStack(alignment: .leading) { retryControls(stats) }
                }
                .disabled(checking)
            }
        }
        .accessibilityIdentifier("diagnostics.siteSummary")
    }

    @ViewBuilder
    private func probeCounts(_ stats: ProbeSummary) -> some View {
        FlyxBadge(title: "通过 \(stats.passed)", tone: FlyxTheme.good)
        FlyxBadge(title: "受限 \(stats.restricted)", tone: stats.restricted > 0 ? FlyxTheme.amber : FlyxTheme.textMuted)
        FlyxBadge(title: "失败 \(stats.failed)", tone: stats.failed > 0 ? FlyxTheme.bad : FlyxTheme.textMuted)
    }

    @ViewBuilder
    private func retryControls(_ stats: ProbeSummary) -> some View {
        FlyxChip(title: issuesOnly ? "显示全部" : "只看异常", selected: issuesOnly) { issuesOnly.toggle() }
            .accessibilityIdentifier("diagnostics.issuesOnly")
        Button("重测异常 \(stats.issues)", systemImage: "arrow.clockwise") { store.probe(issues) }
            .font(.subheadline.weight(.medium))
            .accessibilityIdentifier("diagnostics.retryIssues")
    }

    private var domainTraceCard: some View {
        FlyxCard(spacing: 11) {
            FlyxSectionTitle("域名链路诊断")
            let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                diagnosticField("域名或 HTTP(S) 地址", value: traceDraft, focus: $editingTrace,
                                id: "diagnostics.traceInput", submit: startDomainTrace)
                Button(store.tracingDomain ? "停止诊断" : "开始诊断") {
                    if store.tracingDomain { store.resetDomainTrace() }
                    else { startDomainTrace() }
                }
                    .buttonStyle(FlyxPrimaryButtonStyle(expanded: false))
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(!store.tracingDomain && traceInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("diagnostics.startTrace")
            }
            addressOptions(traceDraft, focus: $editingTrace, id: "diagnostics.traceOrigin")
            ViewThatFits(in: .horizontal) {
                quickDomains(3)
                quickDomains(2)
                quickDomains(1)
                quickDomains(0)
            }
            .disabled(store.tracingDomain)
            if store.tracingDomain {
                ProgressView("正在诊断")
            } else if let trace = store.domainTrace {
                DomainTraceStages(trace: trace)
                if !trace.domain.isEmpty {
                    let actions = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                        : AnyLayout(HStackLayout(spacing: 16))
                    actions {
                        Button("快速分流", systemImage: "arrow.triangle.branch") {
                            detail = RuleDetail(title: trace.domain, host: trace.domain, trace: trace)
                        }
                        .frame(minHeight: FlyxTheme.touchHeight)
                        .accessibilityIdentifier("diagnostics.traceRule")
                        if let summary = trace.routingSummary {
                            Button("复制分流摘要", systemImage: "doc.on.doc") {
                                UIPasteboard.general.setItems([["public.utf8-plain-text": summary]], options: [.localOnly: true])
                                FlyxFeedback.completed()
                                store.notice = AppNotice(title: "已复制分流摘要", message: "可粘贴到面板的分流预演输入框。")
                            }
                            .frame(minHeight: FlyxTheme.touchHeight)
                            .accessibilityIdentifier("diagnostics.copyRoutingSummary")
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(FlyxTheme.accent)
                }
            }
        }
        .accessibilityIdentifier("diagnostics.domainTrace")
    }

    private func quickDomains(_ visible: Int) -> some View {
        let domains = ["openai.com", "google.com", "github.com"]
        func diagnose(_ domain: String) {
            traceInput = domain
            startDomainTrace()
        }
        return HStack(spacing: 6) {
            ForEach(domains.prefix(visible), id: \.self) { domain in
                Button(domain) { diagnose(domain) }
                    .buttonStyle(.bordered)
                    .accessibilityHint("开始域名链路诊断")
            }
            if visible < domains.count {
                Menu {
                    ForEach(domains.dropFirst(visible), id: \.self) { domain in
                        Button(domain) { diagnose(domain) }
                    }
                } label: {
                    Label(visible == 0 ? "常用域名" : "更多", systemImage: "chevron.down")
                        .frame(minHeight: FlyxTheme.touchHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("更多快捷诊断域名")
            }
        }
        .font(.caption.weight(.medium))
        .frame(minHeight: FlyxTheme.touchHeight)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var traceDraft: Binding<String> {
        Binding(get: { traceInput }, set: {
            if traceInput != $0 { store.resetDomainTrace() }
            traceInput = $0
        })
    }

    private func hidePrivateDetails() {
        showIP = false
        editingTrace = false
        editingCustom = false
    }

    private func diagnosticField(_ title: String, value: Binding<String>, focus: FocusState<Bool>.Binding,
                                 id: String, submit: @escaping () -> Void) -> some View {
        let preview = focus.wrappedValue && scenePhase == .active
            ? nil : DiagnosticAddressPreview(value.wrappedValue)
        let displayed = Binding(get: { preview?.display ?? value.wrappedValue }, set: { text in
            // Do not let the presentation placeholder become the next request target.
            if text != preview?.display { value.wrappedValue = text }
        })
        // Switching the field's axis replaces its UIKit backing view and
        // resigns first responder. Wrap just the non-editing display text.
        let wrap = !focus.wrappedValue && !value.wrappedValue.isEmpty
        return ZStack(alignment: .leading) {
            TextField(title, text: displayed)
                .focused(focus)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .foregroundStyle(wrap ? Color.clear : FlyxTheme.textPrimary)
                .accessibilityIdentifier(id)
                .accessibilityHint(preview == nil ? "" : "编辑时显示完整地址")
                .onSubmit(submit)
            if wrap {
                Text(verbatim: displayed.wrappedValue)
                    .foregroundStyle(FlyxTheme.textPrimary)
                    .lineLimit(4)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
        .font(.system(.footnote, design: .monospaced))
        .frame(minHeight: 24)
        .flyxInputSurface()
        .contentShape(Rectangle())
        .onTapGesture { focus.wrappedValue = true }
    }

    @ViewBuilder private func addressOptions(_ value: Binding<String>, focus: FocusState<Bool>.Binding, id: String) -> some View {
        if let preview = DiagnosticAddressPreview(value.wrappedValue) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                                                    : AnyLayout(HStackLayout(spacing: 8))
            layout {
                Text(preview.hint)
                    .font(.caption).foregroundStyle(preview.hasCredentials || preview.origin == nil ? FlyxTheme.bad : FlyxTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(preview.origin == nil ? "清空" : "仅保留站点") {
                    focus.wrappedValue = false
                    value.wrappedValue = preview.origin ?? ""
                }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.borderless)
                .frame(minHeight: FlyxTheme.touchHeight)
                .accessibilityIdentifier(id)
            }
            .padding(.vertical, -5)
        }
    }

    private func startDomainTrace() {
        let input = traceInput
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        editingTrace = false
        store.traceDomain(input)
    }

    private func siteGrid(trace: @escaping (SiteTarget) -> Void) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9),
                                 count: typeSize.isAccessibilitySize ? 1 : 2), spacing: 9) {
            ForEach(issuesOnly && !issues.isEmpty ? issues : targets) { target in
                let result = store.siteResults[target.id]
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        if let host = target.url.host {
                            detail = RuleDetail(title: target.name, host: host, result: result, target: target)
                        }
                    } label: {
                        siteCard(target, result: result)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("diagnostics.site.\(target.id)")
                    Button("链路追踪", systemImage: "point.3.connected.trianglepath.dotted") { trace(target) }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .disabled(store.tracingDomain)
                        .accessibilityIdentifier("diagnostics.traceSite.\(target.id)")
                }
                .padding(11)
                .flyxCardSurface()
            }
        }
    }

    private func siteCard(_ target: SiteTarget, result: SiteProbeResult?) -> some View {
        let running = store.checkingSites.contains(target.id)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                SiteBrandIcon(siteID: target.id)
                Text(target.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .minimumScaleFactor(0.75)
                Spacer(minLength: 0)
                if running { ProgressView().controlSize(.small).accessibilityLabel("检测中") }
                else if let result { FlyxBadge(title: result.state.title, tone: result.state.tone) }
                else { FlyxBadge(title: "未检测") }
            }
            if let result, !running {
                Text("\(result.statusCode.map { "HTTP \($0)" } ?? "HTTP —") · \(result.latencyMS) ms")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineLimit(1).minimumScaleFactor(0.8)
                if result.state == .ok || result.reason.isEmpty {
                    Text(routeCaption(result))
                        .font(.caption2).foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
                } else {
                    Text(LogStore.redact(result.reason))
                        .font(.caption2).foregroundStyle(result.state.tone).lineLimit(2)
                }
            } else {
                Text(target.url.host ?? "—")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 65, alignment: .topLeading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var readingConnections: Bool {
        store.tab == .diagnostics && store.diagnosticsSection == .connections &&
        store.canReadConnections && !store.tunnel.connectionsPaused
    }

    private var connections: some View {
        let search = connectionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = ConnectionSearch(search)
        let live = store.canReadConnections
        let review = !store.tunnel.runtimeExists && !store.tunnel.displayedConnections.isEmpty
        let recent = live || review ? store.tunnel.displayedConnections : []
        let records = recent.filter { record in
            if let since, record.date < since { return false }
            return query.matches(record)
        }
        let filtered = records.filter(connectionFilter.matches)
        return FlyxCard(spacing: 10) {
            HStack(spacing: 10) {
                FlyxSectionTitle(review ? "上次记录" : live && store.tunnel.connectionsPaused ? "已暂停" : "最近连接")
                Spacer(minLength: 0)
                if live {
                    Button { store.tunnel.toggleConnectionsPaused() } label: {
                        Image(systemName: store.tunnel.connectionsPaused ? "play.circle" : "pause.circle")
                            .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(store.tunnel.connectionsPaused ? "恢复刷新" : "暂停刷新")
                    .accessibilityIdentifier("diagnostics.pauseConnections")
                    Button {
                        Task { await store.tunnel.refreshConnections() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                            .contentShape(Rectangle())
                    }
                    .disabled(store.tunnel.refreshingConnections)
                    .accessibilityLabel("刷新最近连接")
                    .accessibilityIdentifier("diagnostics.refreshConnections")
                } else if review {
                    Button("结束回看") {
                        guard !store.tunnel.runtimeExists else { return }
                        editingConnectionSearch = false
                        connectionSearch = ""
                        store.tunnel.resetConnectionHistory()
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: FlyxTheme.touchHeight)
                    .accessibilityHint("清除本机保留的上次连接记录")
                }
            }
            if review {
                Text("已断开，当前显示上次连接的记录。重新连接后将自动清除。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
            if live || review {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { connectionShortcuts(search: search) }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) { connectionShortcuts(search: search) }
                }
                Text("iOS 无法确认来源 App，共用域名可能来自多个应用。")
                    .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                FlyxSearch(prompt: "域名、IP、节点或规则，空格组合", text: $connectionSearch, focus: $editingConnectionSearch)
                    .accessibilityIdentifier("diagnostics.searchConnections")
                FlyxFilters(items: ConnectionFilter.allCases, selected: connectionFilter,
                            identifier: "connections.filter", label: { "\($0.rawValue) \(records.filter($0.matches).count)" }) { filter in
                    editingConnectionSearch = false
                    connectionFilter = connectionFilter == filter ? .all : filter
                }
            }
            if !live && !review {
                Text(store.tunnel.isRunning ? "实际运行的内核或来源与当前配置不同，请先在概览核对。"
                     : store.tunnel.isBusy ? "连接状态变更中…" : "启动代理并访问目标 App 后，返回这里查看连接记录。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                Button("前往概览") { store.tab = .overview }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: FlyxTheme.touchHeight)
            } else if filtered.isEmpty {
                let filtering = !query.isEmpty || connectionFilter != .all || since != nil
                Group {
                    if live, let since, !recent.contains(where: { $0.date >= since }) {
                        Text("还没有新连接。已复用的连接不会重复显示。")
                    } else if filtering {
                        Text("没有匹配的连接。可减少关键词或清除筛选。")
                    } else if store.tunnel.connectionsPaused {
                        Text("列表已暂停，继续刷新以查看新连接。")
                    } else {
                        Text("暂无记录。访问目标 App 后，返回这里查看新连接。")
                    }
                }
                .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                if filtering {
                    Button("清除筛选") {
                        connectionSearch = ""
                        since = nil
                        connectionFilter = .all
                    }
                    .font(.subheadline.weight(.medium))
                    .accessibilityIdentifier("diagnostics.resetConnections")
                }
            }
            LazyVStack(spacing: 0) {
                ForEach(filtered) { record in
                    Button {
                        detail = RuleDetail(title: record.host, host: record.host, connection: record)
                    } label: {
                        connectionRow(record)
                    }
                    .buttonStyle(.plain)
                    Divider().overlay(FlyxTheme.hairline)
                }
            }
        }
    }

    @ViewBuilder
    private func connectionShortcuts(search: String) -> some View {
        if store.canReadConnections || since != nil {
            Button {
                editingConnectionSearch = false
                if since == nil {
                    if store.tunnel.connectionsPaused { store.tunnel.toggleConnectionsPaused() }
                    since = .now
                    connectionFilter = .all
                } else {
                    since = nil
                }
            } label: {
                if let since {
                    Text("\(since.formatted(date: .omitted, time: .standard)) 起 · 重置")
                } else {
                    Label("从现在看", systemImage: "clock")
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(FlyxTheme.accent)
            .frame(minHeight: FlyxTheme.touchHeight)
        }
        HStack(spacing: 6) {
            ForEach(["淘宝", "饿了么"], id: \.self) { name in
                FlyxChip(title: name, selected: search == name) {
                    editingConnectionSearch = false
                    connectionSearch = search == name ? "" : name
                    connectionFilter = .all
                }
            }
        }
    }

    private func connectionRow(_ record: ConnectionRecord) -> some View {
        let failure = connectionFailure(record)
        let time = record.date.formatted(date: .omitted, time: .standard)
        let large = typeSize.isAccessibilitySize
        let network = record.network?.uppercased() ?? ""
        let transport = large && record.port > 0
            ? (network.isEmpty ? "端口\u{00A0}\(record.port)" : "\(network)\u{00A0}:\(record.port)")
            : network
        let line = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        let badge = FlyxBadge(title: record.actualAction?.title ?? "未确认",
                              tone: record.actualAction?.tone ?? FlyxTheme.textMuted).fixedSize()
        return VStack(alignment: .leading, spacing: large ? 7 : 4) {
            HStack(spacing: 7) {
                Text(large ? record.host : record.endpoint)
                    .font(.system(.footnote, design: .monospaced, weight: .medium))
                    .lineLimit(large ? 3 : 1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !large { badge }
                Image(systemName: "chevron.right")
                    .font(.caption2).foregroundStyle(FlyxTheme.textMuted)
                    .accessibilityHidden(true)
            }
            line {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        if large { badge }
                        Text(time).monospacedDigit()
                        if !transport.isEmpty { Text("· \(transport)") }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    if large {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) { badge; Text(time).monospacedDigit() }
                            if !transport.isEmpty { Text(transport) }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if large { badge }
                        Text(time).monospacedDigit()
                        if !transport.isEmpty { Text(transport) }
                    }
                }
                if record.actualAction == .proxy, let name = record.nodeName {
                    FlyxRouteLabel(name: name, size: large ? 17 : 12)
                        .lineLimit(large ? 2 : 1).truncationMode(.middle)
                }
            }
            .font(.caption)
            .foregroundStyle(FlyxTheme.textMuted)
            if let failure {
                Text(LogStore.redact(failure)).font(.caption).foregroundStyle(FlyxTheme.bad).lineLimit(large ? 4 : 2)
            } else if record.dispatchOnly != true && (record.uploadedBytes > 0 || record.downloadedBytes > 0) {
                let down = FlyxFormat.bytes(record.downloadedBytes)
                let up = FlyxFormat.bytes(record.uploadedBytes)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { transferLabels(down, up) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) { transferLabels(down, up) }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(FlyxTheme.textMuted)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("下载 \(down)，上传 \(up)")
            }
        }
        .padding(.vertical, 9)
        .frame(minHeight: FlyxTheme.touchHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func transferLabels(_ down: String, _ up: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.down").foregroundStyle(FlyxTheme.accent)
            Text(down)
        }
        HStack(spacing: 4) {
            Image(systemName: "arrow.up").foregroundStyle(FlyxTheme.good)
            Text(up)
        }
    }

    private func probeCustom() {
        guard !checking else { return }
        editingCustom = false
        do {
            try store.probeCustom(customURL)
            issuesOnly = false
            customURL = ""
        } catch { store.report(error, title: "站点地址无效") }
    }
}

private struct DomainTraceStages: View {
    let trace: DomainTraceResult

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(trace.domain).font(.subheadline.weight(.semibold)).textSelection(.enabled)
                Spacer(minLength: 0)
                Text("\(trace.engine.shortTitle) · \(trace.mode.title) · \(trace.totalMS) ms")
                    .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
            }
            stage("① DNS 解析", status: trace.dns.status, details: [
                trace.dns.addresses.isEmpty ? nil : trace.dns.addresses.joined(separator: " · "),
                trace.dns.latencyMS.map { "\($0) ms" }, trace.dns.message
            ])
            stage("② 规则匹配", status: trace.rule.status, estimated: trace.rule.estimated, details: [
                trace.rule.label, ruleLayer, trace.rule.action?.title, trace.rule.target,
            ])
            stage("③ 策略链", status: trace.route.status, estimated: trace.rule.estimated, details: [
                trace.route.chain.isEmpty ? nil : trace.route.chain.joined(separator: " → "),
                trace.route.exitProtocol?.uppercased(), trace.route.message
            ])
            stage("④ 握手状态", status: trace.handshake.status, details: [
                trace.handshake.viaLocalProxy.map { $0 ? "经本地代理" : "直连" },
                trace.handshake.httpStatus.map { "HTTP \($0)" },
                trace.handshake.latencyMS.map { "\($0) ms" }, trace.handshake.message
            ])
        }
    }

    private var ruleLayer: String? {
        switch trace.rule.layer {
        case .protection: "保护规则"
        case .mode: "路由模式"
        case .custom: "自定义规则"
        case .feed: "订阅规则"
        case .fallback: "兜底策略"
        case nil: nil
        }
    }

    private func stage(_ title: String, status: DomainTraceResult.Status, estimated: Bool = false, details: [String?]) -> some View {
        let label: (String, Color) = switch status {
        case .ok: ("通过", FlyxTheme.good)
        case .warning: (estimated ? "推算" : "提示", FlyxTheme.amber)
        case .failed: ("失败", FlyxTheme.bad)
        case .skipped: ("已跳过", FlyxTheme.textMuted)
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                FlyxBadge(title: label.0, tone: label.1)
            }
            let message = details.compactMap { $0 }.joined(separator: " · ")
            if !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.textMuted)
                    .textSelection(.enabled)
            }
        }
        .padding(9)
        .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 8))
    }
}

private func routeCaption(_ result: SiteProbeResult) -> String {
    guard let route = result.route else { return "分流未知" }
    if route.action == .proxy, let target = route.target ?? result.exitNode {
        return "规则推断 · \(target)"
    }
    return route.action.title
}

private func connectionFailure(_ record: ConnectionRecord) -> String? {
    guard let error = record.error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else { return nil }
    return error
}

private struct RuleDetail: Identifiable {
    let id = UUID()
    let title: String
    let host: String
    var result: SiteProbeResult?
    var target: SiteTarget?
    var connection: ConnectionRecord?
    var trace: DomainTraceResult?
}

private struct QuickRuleSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var includeSubdomains = false
    @State private var selectedAction: RuleAction?
    let detail: RuleDetail
    let prepareTrace: (String) -> Void

    private var result: SiteProbeResult? {
        if let target = detail.target { return store.siteResults[target.id] }
        return detail.result
    }

    private func ruleLink(_ connection: ConnectionRecord) -> RouteDecision? {
        let decision = connection.decision
        if let actual = connection.actualAction, actual != decision.action { return nil }
        guard let type = decision.ruleType, let value = decision.ruleValue else { return nil }
        if let observed = connection.observedRule {
            let parts = observed.components(separatedBy: " · ")
            guard parts.count == 2, parts[1].caseInsensitiveCompare(value) == .orderedSame,
                  parts[0].lowercased().filter(\.isLetter) == type.label.lowercased().filter(\.isLetter) else { return nil }
        }
        if let id = decision.ruleID {
            return store.config.customRules.contains { $0.enabled && $0.id == id && $0.type == type && $0.value == value } ? decision : nil
        }
        return store.config.feeds.first { $0.id == decision.feedID }?.rules.contains {
            $0.type == type && $0.value == value && $0.target == decision.target
        } == true ? decision : nil
    }

    var body: some View {
        NavigationStack {
            FlyxPage {
                FlyxCard {
                    HStack(spacing: 8) {
                        if let target = detail.target { SiteBrandIcon(siteID: target.id) }
                        FlyxSectionTitle(detail.title)
                    }
                    if detail.target != nil {
                        Text(detail.host).font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(FlyxTheme.textMuted)
                            .textSelection(.enabled)
                    }
                    if let trace = detail.trace, let action = trace.rule.action {
                        LabeledContent(trace.rule.estimated ? "规则推断" : "分流结果", value: action.title)
                        if let label = trace.rule.label {
                            Text(label).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                        }
                        if !trace.route.chain.isEmpty {
                            Text(trace.route.chain.joined(separator: " → ")).font(.footnote)
                        }
                    }
                    if let result {
                        HStack {
                            FlyxBadge(title: result.state.title, tone: result.state.tone)
                            Text("HTTP \(result.statusCode.map(String.init) ?? "—") · \(result.latencyMS) ms")
                                .font(.footnote.monospacedDigit())
                        }
                        Text(routeCaption(result)).font(.subheadline)
                        Text(LogStore.redact(result.reason))
                            .font(.footnote).foregroundStyle(FlyxTheme.textMuted).textSelection(.enabled)
                    }
                    if let target = detail.target {
                        let busy = store.checkingSites.contains(target.id)
                        Button(busy ? "检测中…" : "检测此站点", systemImage: "waveform.path.ecg") {
                            store.probe([target])
                        }
                        .disabled(!store.checkingSites.isEmpty)
                    }
                    if let connection = detail.connection {
                        LabeledContent("实际分流", value: connection.actualAction?.title ?? "未确认")
                        LabeledContent("目标地址", value: connection.endpoint).textSelection(.enabled)
                        if let ip = connection.destinationIP, ip != connection.host {
                            LabeledContent("目标 IP", value: ip).textSelection(.enabled)
                        }
                        if connection.dispatchOnly == true {
                            Text("Xray 已选择出口，未报告连接是否成功。").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                        }
                        if connection.dispatchOnly != true {
                            let rule = connection.observedRule ?? connection.decision.matchedRuleDescription
                            LabeledContent(connection.observedRule == nil && connection.inferred == true ? "规则推断" : "命中规则") {
                                Text(LogStore.redact(rule)).textSelection(.enabled)
                            }
                        }
                        if let chain = connection.chain, chain.count > 1 {
                            LabeledContent("策略链", value: chain.joined(separator: " → "))
                                .font(.footnote)
                        }
                        if let name = connection.nodeName {
                            LabeledContent("出口") { FlyxRouteLabel(name: name) }.font(.footnote)
                        }
                        if let rule = ruleLink(connection) {
                            NavigationLink(connection.observedRule == nil && connection.inferred == true ? "查看推断对应规则" : "定位规则") {
                                RulesView(focus: rule)
                            }
                            .accessibilityIdentifier("quickRule.locate")
                        }
                        if connection.dispatchOnly != true {
                            Text("下载 \(FlyxFormat.bytes(connection.downloadedBytes)) · 上传 \(FlyxFormat.bytes(connection.uploadedBytes))")
                                .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                        }
                        if let failure = connectionFailure(connection) {
                            Text(LogStore.redact(failure))
                                .font(.footnote).foregroundStyle(FlyxTheme.bad).textSelection(.enabled)
                        }
                        if let target = connection.webTraceTarget {
                            Button("带入链路诊断", systemImage: "arrow.up.right") {
                                prepareTrace(target)
                                dismiss()
                            }
                            .disabled(store.tracingDomain)
                            .foregroundStyle(FlyxTheme.accent)
                            .accessibilityIdentifier("quickRule.prepareTrace")
                        }
                    }
                }
                FlyxCard {
                    if let plan = try? QuickRulePlan(host: detail.host, includeSubdomains: includeSubdomains,
                                                     rules: store.config.customRules) {
                        editor(plan)
                    } else {
                        Text("此连接没有可用于快速分流的域名或 IP。")
                            .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(FlyxTheme.bad) }
                }
            }
            .navigationTitle("检测详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭", action: dismiss.callAsFunction) } }
            .accessibilityIdentifier("quickRule.sheet")
        }
    }

    @ViewBuilder
    private func editor(_ plan: QuickRulePlan) -> some View {
        let action = selectedAction ?? plan.existing?.action ?? .proxy
        let same = plan.unchanged(action)
        let title = same ? "已在规则顶部" : plan.existing == nil ? "添加到规则顶部" : "更新并置顶"
        HStack {
            FlyxSectionTitle("快速分流")
            Spacer()
            FlyxBadge(title: plan.type.label, tone: FlyxTheme.accent)
        }
        Text(plan.value).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
        if plan.type != .ipCIDR {
            FlyxSegments("匹配范围", [false, true], selection: $includeSubdomains,
                         label: { $0 ? "包含子域名" : "仅此域名" })
                .accessibilityIdentifier("quickRule.scope")
        }
        FlyxSegments("分流动作", RuleAction.allCases,
                     selection: Binding(get: { action }, set: { selectedAction = $0 }), label: \.title)
            .accessibilityIdentifier("quickRule.action")
        VStack(alignment: .leading, spacing: 6) {
            if let rule = plan.existing {
                let old = [rule.action.title, rule.target, rule.enabled ? nil : "已停用"].compactMap { $0 }.joined(separator: " · ")
                Text("已有规则 · \(old)")
                if let target = rule.target, action == .proxy {
                    Text("保留指定出口「\(target)」。")
                } else if rule.target != nil {
                    Text("更改动作将移除指定出口。").foregroundStyle(FlyxTheme.amber)
                }
            }
            if plan.overriddenCount > 0, !same {
                Text("置顶后将优先于 \(plan.overriddenCount) 条更具体的规则。").foregroundStyle(FlyxTheme.amber)
            }
            Text(store.config.mode == .rule ? "启用后优先匹配新连接，已有连接可能继续使用原出口。" : "保存后切换到「规则」模式生效。")
        }
        .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
        Button(title) { save(plan, action) }
            .buttonStyle(FlyxPrimaryButtonStyle())
            .disabled(same)
            .accessibilityIdentifier("quickRule.save")
    }

    private func save(_ plan: QuickRulePlan, _ action: RuleAction) {
        do {
            try store.quickRule(plan, action: action)
            dismiss()
        } catch { self.error = LogStore.redact(error.localizedDescription) }
    }
}
