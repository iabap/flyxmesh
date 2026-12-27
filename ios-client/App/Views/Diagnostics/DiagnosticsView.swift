import FlyxMeshKit
import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var showIP = false
    @State private var customURL = ""
    @State private var traceInput = ""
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
    @State private var selectedNodes: Set<String> = []

    private var targets: [SiteTarget] { SiteTarget.presets + [store.customSite].compactMap { $0 } }
    private var matrixTargets: [SiteTarget] {
        SiteTarget.presets.filter { ["google", "chatgpt", "gemini", "claude", "netflix"].contains($0.id) }
    }

    var body: some View {
        @Bindable var store = store
        ScrollViewReader { scroll in
            FlyxPage {
                Picker("检测方式", selection: $store.diagnosticsSection) {
                    ForEach(DiagnosticsSection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("diagnostics.section")

                switch store.diagnosticsSection {
                case .health:
                    exitCard
                    domainTraceCard.id("domainTrace")
                    probeControls
                    siteGrid { target in
                        traceInput = target.url.absoluteString
                        scroll.scrollTo("domainTrace", anchor: .top)
                        startDomainTrace()
                    }
                case .connections:
                    connections
                case .matrix:
                    let nodes = store.config.activeProfiles
                    matrixSelection(nodes)
                        .onChange(of: nodes.map(\.id), initial: true) { _, ids in
                            if !selectedNodes.isSubset(of: ids) { selectedNodes.formIntersection(ids) }
                        }
                    if !store.matrixRows.isEmpty { matrix(nodes) }
                }
            }
        }
        .navigationTitle("检测")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $detail) { QuickRuleSheet(detail: $0) }
        .onChange(of: store.exitInfo?.ip) { showIP = false }
        .onChange(of: store.tab) { if store.tab != .diagnostics { showIP = false } }
        .onChange(of: store.diagnosticsSection) { showIP = false }
        .accessibilityIdentifier("diagnostics")
    }

    private var exitCard: some View {
        FlyxCard(spacing: 12) {
            HStack {
                FlyxSectionTitle("出口信息")
                Spacer()
                if store.checkingExit { ProgressView().controlSize(.small) }
                Button("刷新", systemImage: "arrow.clockwise") {
                    Task { await store.checkExit() }
                }
                .font(.subheadline.weight(.medium))
                .disabled(store.checkingExit)
                .accessibilityIdentifier("diagnostics.refreshExit")
            }
            if store.tunnel.updateError != nil {
                Label("节点切换未确认。刷新只检测当前隧道的实际出口，可能仍是原节点。", systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let info = store.exitInfo {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                    Text(showIP ? info.ip : (info.ip.contains(":") ? "••••:••••:••••" : "•••.•••.•••.•••"))
                            .font(.system(.headline, design: .monospaced))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .accessibilityLabel(showIP ? info.ip : "IP 已隐藏")
                        Spacer()
                        Button(showIP ? "隐藏 IP" : "显示 IP") { showIP.toggle() }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: FlyxTheme.touchHeight)
                            .accessibilityIdentifier("diagnostics.revealIP")
                        Button {
                            UIPasteboard.general.string = info.ip
                            FlyxFeedback.tap()
                        } label: {
                            Image(systemName: "document.on.document")
                                .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("复制 IP")
                        .accessibilityIdentifier("diagnostics.copyIP")
                    }
                    .padding(.horizontal, 10)
                    .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 8))

                    Grid(alignment: .leading, horizontalSpacing: 11, verticalSpacing: 7) {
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
                Button("一键检测全部") { Task { await store.probe(targets) } }
                    .font(.caption.weight(.semibold))
                    .disabled(targets.allSatisfy { store.checkingSites.contains($0.id) })
                    .accessibilityIdentifier("diagnostics.probeAll")
            }
            HStack(spacing: 8) {
                TextField("https:// 自定义站点", text: $customURL)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.subheadline, design: .monospaced))
                    .flyxInputSurface()
                    .accessibilityIdentifier("diagnostics.customURL")
                    .onSubmit(probeCustom)
                Button("检测", action: probeCustom)
                    .buttonStyle(.borderedProminent)
                    .disabled(customURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              store.checkingSites.contains("custom"))
                    .accessibilityIdentifier("diagnostics.probeCustom")
            }
        }
    }

    private var domainTraceCard: some View {
        FlyxCard(spacing: 11) {
            FlyxSectionTitle("域名链路诊断")
            HStack(spacing: 8) {
                TextField("域名或 HTTP(S) 地址", text: $traceInput)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.subheadline, design: .monospaced))
                    .flyxInputSurface()
                    .accessibilityIdentifier("diagnostics.traceInput")
                    .onSubmit(startDomainTrace)
                Button("开始诊断", action: startDomainTrace)
                    .buttonStyle(.borderedProminent)
                    .disabled(store.tracingDomain || traceInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("diagnostics.startTrace")
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(["openai.com", "google.com", "github.com"], id: \.self) { domain in
                        Button(domain) {
                            traceInput = domain
                            startDomainTrace()
                        }
                            .buttonStyle(.bordered)
                            .font(.caption)
                            .disabled(store.tracingDomain)
                    }
                }
            }
            .scrollIndicators(.hidden)
            if store.tracingDomain {
                ProgressView("正在诊断")
            } else if let trace = store.domainTrace {
                DomainTraceStages(trace: trace)
            }
        }
        .accessibilityIdentifier("diagnostics.domainTrace")
    }

    private func startDomainTrace() {
        let input = traceInput
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task { await store.traceDomain(input) }
    }

    private func siteGrid(trace: @escaping (SiteTarget) -> Void) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9),
                                 count: typeSize.isAccessibilitySize ? 1 : 2), spacing: 9) {
            ForEach(targets) { target in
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

    private var connections: some View {
        let search = connectionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let records = store.recentConnections.filter { record in
            if let since, record.date < since { return false }
            return record.matchesDestination(search) || record.actualAction?.title.localizedCaseInsensitiveContains(search) == true
        }
        let filtered = records.filter(connectionFilter.matches)
        return FlyxCard(spacing: 10) {
            HStack {
                FlyxSectionTitle("最近连接")
                Spacer()
                Button { store.toggleConnectionsPaused() } label: {
                    Image(systemName: store.connectionsPaused ? "play.circle" : "pause.circle")
                        .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(store.connectionsPaused ? "恢复刷新" : "暂停刷新")
                .accessibilityIdentifier("diagnostics.pauseConnections")
                Button {
                    Task { await store.refreshConnections() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("刷新最近连接")
                .accessibilityIdentifier("diagnostics.refreshConnections")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    Button {
                        if since == nil {
                            if store.connectionsPaused { store.toggleConnectionsPaused() }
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
                    .frame(minHeight: 44)
                    .padding(.trailing, 5)
                    ForEach(["淘宝", "饿了么"], id: \.self) { name in
                        FlyxChip(title: name, selected: search == name) {
                            connectionSearch = search == name ? "" : name
                            connectionFilter = .all
                        }
                    }
                }
            }
            Text("切到目标 App 操作后返回，查看新连接。iOS 无法确认来源 App，共用域名可能来自其他应用。")
                .font(.caption).foregroundStyle(FlyxTheme.textMuted)
            FlyxSearch(prompt: "搜索域名、IP、节点或规则", text: $connectionSearch)
                .accessibilityIdentifier("diagnostics.searchConnections")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(ConnectionFilter.allCases, id: \.self) { filter in
                        let count = records.filter(filter.matches).count
                        FlyxChip(title: "\(filter.rawValue) \(count)", selected: connectionFilter == filter) {
                            connectionFilter = filter
                        }
                    }
                }
            }
            if filtered.isEmpty {
                Text(since == nil ? "暂无匹配的连接" : "还没有匹配的新连接。已复用的连接不会重复显示。")
                    .font(.footnote)
                    .foregroundStyle(FlyxTheme.textMuted)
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

    private func connectionRow(_ record: ConnectionRecord) -> some View {
        let failure = connectionFailure(record)
        let time = record.date.formatted(date: .omitted, time: .standard)
        let context = [time, record.network?.uppercased()].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(record.endpoint).font(.system(.footnote, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 4) {
                    Text(context)
                    if record.actualAction == .proxy, let name = record.nodeName {
                        FlyxRouteLabel(name: name, size: 11)
                    }
                }
                .font(.caption2.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
                if let failure {
                    Text(LogStore.redact(failure)).font(.caption2).foregroundStyle(FlyxTheme.bad).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            FlyxBadge(title: record.actualAction?.title ?? "未确认", tone: record.actualAction?.tone ?? FlyxTheme.textMuted)
                .fixedSize()
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(FlyxTheme.textMuted)
        }
        .padding(.vertical, 5)
        .frame(minHeight: FlyxTheme.touchHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func matrixSelection(_ engineNodes: [ProxyProfile]) -> some View {
        let matrixNodes = engineNodes.filter { selectedNodes.contains($0.id) }
        return FlyxCard {
            HStack {
                FlyxSectionTitle("选择节点")
                Spacer()
                Text("\(matrixNodes.count) / 8")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(FlyxTheme.textMuted)
            }
            if engineNodes.isEmpty {
                FlyxEmpty(title: "暂无节点可对比", message: "先添加节点或导入订阅。", icon: "tablecells")
                Button("前往节点") { store.showNodes() }
                    .font(.subheadline.weight(.semibold))
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 6) {
                        ForEach(engineNodes) { node in
                            FlyxChip(title: node.name, selected: selectedNodes.contains(node.id), isNode: true) {
                                if selectedNodes.contains(node.id) { selectedNodes.remove(node.id) }
                                else if selectedNodes.count < 8 { selectedNodes.insert(node.id) }
                                FlyxFeedback.tap()
                            }
                            .disabled(store.comparing || (selectedNodes.count == 8 && !selectedNodes.contains(node.id)))
                            .accessibilityIdentifier("diagnostics.compareNode.\(node.id)")
                        }
                    }
                }.scrollIndicators(.hidden)
                HStack {
                    Button("全选前 8") { selectedNodes = Set(engineNodes.prefix(8).map(\.id)) }
                    Button("清空") { selectedNodes.removeAll() }
                }
                .buttonStyle(.borderless)
                .font(.subheadline)
                .disabled(store.comparing)
                Button {
                    if store.comparing { store.cancelComparison() }
                    else { store.compare(matrixNodes) }
                } label: {
                    if store.comparing {
                        HStack {
                            ProgressView().tint(FlyxTheme.onAccent).controlSize(.small)
                            Text("停止对比")
                        }
                    } else { Label("开始横向对比", systemImage: "tablecells") }
                }
                .buttonStyle(FlyxPrimaryButtonStyle())
                .disabled(matrixNodes.isEmpty && !store.comparing)
                .accessibilityIdentifier("diagnostics.compare")
            }
        }
    }

    private func matrix(_ engineNodes: [ProxyProfile]) -> some View {
        let canSelect = store.activeGroup == nil
        let activeID = canSelect ? store.activeProfile?.id : nil
        return FlyxCard(spacing: 10) {
            FlyxSectionTitle("对比结果")
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        matrixHeading("节点", width: 126)
                        matrixHeading("地区", width: 88)
                        ForEach(matrixTargets) { target in
                            HStack(spacing: 4) {
                                SiteBrandIcon(siteID: target.id, size: 20)
                                Text(target.name).font(.caption2.weight(.semibold)).lineLimit(1)
                            }
                            .foregroundStyle(FlyxTheme.textMuted)
                            .frame(width: 83, alignment: .leading)
                            .accessibilityAddTraits(.isHeader)
                        }
                        if canSelect { matrixHeading("当前节点", width: 78) }
                    }
                    ForEach(store.matrixRows) { row in
                        Divider().overlay(FlyxTheme.hairline)
                        GridRow {
                            VStack(alignment: .leading, spacing: 4) {
                                FlyxRouteLabel(name: row.nodeName).font(.footnote.weight(.semibold)).lineLimit(2)
                                if row.error != nil {
                                    Text("检测失败").font(.caption2).foregroundStyle(FlyxTheme.bad)
                                        .accessibilityHint(row.error ?? "")
                                }
                            }.frame(width: 126, alignment: .leading)
                            HStack(spacing: 4) {
                                if let value = row.exit.map(region), !value.name.isEmpty {
                                    FlyxFlagView(flag: value.flag, size: 12)
                                    Text(value.name)
                                } else {
                                    Text("—")
                                }
                            }
                                .font(.caption).frame(width: 88, alignment: .leading)
                            ForEach(matrixTargets) { target in
                                matrixCell(row.results.first(where: { $0.id == target.id }))
                            }
                            if canSelect, let node = engineNodes.first(where: { $0.id == row.profileID }) {
                                Button(activeID == node.id ? "当前" : "设为当前") { store.selectNode(node) }
                                    .font(.caption.weight(.semibold))
                                    .disabled(activeID == node.id)
                                    .frame(width: 78, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("diagnostics.matrix")
        }
    }

    private func matrixHeading(_ title: String, width: CGFloat) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
            .frame(width: width, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func matrixCell(_ result: SiteProbeResult?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let result {
                FlyxBadge(title: result.state.title, tone: result.state.tone)
                Text("\(result.latencyMS) ms").font(.caption2.monospacedDigit())
            } else {
                Text("—").font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
        }
        .frame(width: 83, alignment: .leading)
    }

    private func probeCustom() {
        let address = customURL
        Task {
            do { try await store.probeCustom(address) }
            catch { store.report(error, title: "站点地址无效") }
        }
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
            stage("② 规则匹配", status: trace.rule.status, details: [
                trace.rule.label, ruleLayer, trace.rule.action?.title, trace.rule.target,
                trace.rule.estimated ? "依据配置推算" : nil
            ])
            stage("③ 策略链", status: trace.route.status, details: [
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

    private func stage(_ title: String, status: DomainTraceResult.Status, details: [String?]) -> some View {
        let label: (String, Color) = switch status {
        case .ok: ("通过", FlyxTheme.good)
        case .warning: ("提示", FlyxTheme.accent)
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
}

private struct QuickRuleSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    let detail: RuleDetail

    private var result: SiteProbeResult? {
        detail.target.flatMap { store.siteResults[$0.id] } ?? detail.result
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
                    Text(detail.host).font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(FlyxTheme.textMuted)
                        .textSelection(.enabled)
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
                        Button("检测此站点", systemImage: "waveform.path.ecg") {
                            Task { await store.probe([target]) }
                        }
                        .disabled(store.checkingSites.contains(target.id))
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
                            Text("↑ \(FlyxFormat.bytes(connection.uploadedBytes)) · ↓ \(FlyxFormat.bytes(connection.downloadedBytes))")
                                .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                        }
                        if let failure = connectionFailure(connection) {
                            Text(LogStore.redact(failure))
                                .font(.footnote).foregroundStyle(FlyxTheme.bad).textSelection(.enabled)
                        }
                    }
                }
                FlyxCard {
                    FlyxSectionTitle("快速分流")
                    Text("将此地址添加到自定义规则顶部。").font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                    HStack {
                        ForEach(RuleAction.allCases, id: \.self) { action in
                            Button(action.title) { save(action) }
                                .buttonStyle(.bordered)
                                .tint(action.tone)
                                .accessibilityIdentifier("quickRule.\(action.rawValue)")
                        }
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

    private func save(_ action: RuleAction) {
        do {
            try store.quickRule(host: detail.host, action: action)
            dismiss()
        } catch { self.error = LogStore.redact(error.localizedDescription) }
    }
}
