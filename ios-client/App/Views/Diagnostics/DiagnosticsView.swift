import FlyxMeshKit
import SwiftUI
import UIKit

struct DiagnosticsView: View {
    @Environment(AppStore.self) private var store
    @State private var section: Section = .health
    @State private var showIP = false
    @State private var customURL = ""
    @State private var connectionSearch = ""
    @State private var detail: RuleDetail?
    @State private var selectedNodes: Set<String> = []

    private enum Section: String, CaseIterable {
        case health = "当前出口体检"
        case matrix = "多节点对比"
    }

    private var targets: [SiteTarget] { SiteTarget.presets + [store.customSite].compactMap { $0 } }
    private var engineNodes: [ProxyProfile] { store.config.activeProfiles }
    private var matrixNodes: [ProxyProfile] { engineNodes.filter { selectedNodes.contains($0.id) } }
    private var matrixTargets: [SiteTarget] {
        SiteTarget.presets.filter { ["google", "chatgpt", "gemini", "claude", "netflix"].contains($0.id) }
    }

    var body: some View {
        FlyxPage {
            Picker("检测方式", selection: $section) {
                ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("diagnostics.section")

            if section == .health {
                exitCard
                probeControls
                siteGrid
                connections
            } else {
                matrixSelection
                if !store.matrixRows.isEmpty { matrix }
            }
        }
        .navigationTitle("检测")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $detail) { QuickRuleSheet(detail: $0) }
        .onChange(of: engineNodes.map(\.id)) {
            selectedNodes.formIntersection(engineNodes.map(\.id))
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
                    Task { await store.checkExit() }
                }
                .font(.subheadline.weight(.medium))
                .disabled(store.checkingExit)
                .accessibilityIdentifier("diagnostics.refreshExit")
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
                            .accessibilityIdentifier("diagnostics.revealIP")
                        Button {
                            UIPasteboard.general.string = info.ip
                            FlyxFeedback.tap()
                        } label: {
                            Image(systemName: "document.on.document").frame(minWidth: 35, minHeight: 34)
                        }
                        .accessibilityLabel("复制 IP")
                        .accessibilityIdentifier("diagnostics.copyIP")
                    }
                    .padding(.horizontal, 10)
                    .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 8))

                    Grid(alignment: .leading, horizontalSpacing: 11, verticalSpacing: 7) {
                        GridRow {
                            exitField("国家 / 地区", flaggedRegion(info))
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

    private func flaggedRegion(_ info: ExitInfo) -> String {
        let code = info.countryCode?.uppercased()
        let name = info.country.flatMap { $0.isEmpty ? nil : $0 }
            ?? code.flatMap { Locale(identifier: "en").localizedString(forRegionCode: $0 == "UK" ? "GB" : $0) }
            ?? info.region
        guard !name.isEmpty else { return "" }
        let flag = FlyxFlag.safeFlag(code.flatMap(CountryFlag.flag(forCountryCode:)) ?? CountryFlag.flag(for: name))
        return "\(flag) \(CountryFlag.displayName(strippingLeadingFlag: name))"
    }

    private func exitField(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(FlyxTheme.textMuted)
            Text(value.isEmpty ? "—" : value)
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

    private var siteGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 9), GridItem(.flexible(), spacing: 9)], spacing: 9) {
            ForEach(targets) { target in
                let result = store.siteResults[target.id]
                Button {
                    if let host = target.url.host {
                        detail = RuleDetail(title: target.name, host: host, result: result, target: target)
                    }
                } label: {
                    siteCard(target, result: result)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("diagnostics.site.\(target.id)")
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
            if let result {
                Text("\(result.statusCode.map { "HTTP \($0)" } ?? "HTTP —") · \(result.latencyMS) ms")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Text(routeCaption(result))
                    .font(.caption2).foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
            } else {
                Text(target.url.host ?? "—")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 65, alignment: .topLeading)
        .padding(11)
        .contentShape(Rectangle())
        .flyxCardSurface()
        .accessibilityElement(children: .combine)
    }

    private var connections: some View {
        let search = connectionSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = store.recentConnections.filter { record in
            search.isEmpty || record.host.localizedCaseInsensitiveContains(search) ||
                record.nodeName?.localizedCaseInsensitiveContains(search) == true
        }
        return FlyxCard(spacing: 10) {
            HStack {
                FlyxSectionTitle("最近连接")
                Spacer()
                Button { store.toggleConnectionsPaused() } label: {
                    Image(systemName: store.connectionsPaused ? "play.circle" : "pause.circle")
                        .frame(minWidth: 34, minHeight: 34)
                }
                .accessibilityLabel(store.connectionsPaused ? "恢复刷新" : "暂停刷新")
                .accessibilityIdentifier("diagnostics.pauseConnections")
                Button {
                    Task { await store.refreshConnections() }
                } label: {
                    Image(systemName: "arrow.clockwise").frame(minWidth: 34, minHeight: 34)
                }
                .accessibilityLabel("刷新最近连接")
                .accessibilityIdentifier("diagnostics.refreshConnections")
            }
            FlyxSearch(prompt: "搜索域名或节点", text: $connectionSearch)
            if filtered.isEmpty {
                Text(search.isEmpty ? "暂无连接记录" : "没有匹配的连接")
                    .font(.footnote)
                    .foregroundStyle(FlyxTheme.textMuted)
            }
            LazyVStack(spacing: 0) {
                ForEach(filtered.prefix(80)) { record in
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
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(record.host).font(.system(.footnote, design: .monospaced)).lineLimit(1)
                Text(record.date.formatted(date: .omitted, time: .standard) + " · " +
                     "↑ \(FlyxFormat.bytes(record.uploadedBytes)) · ↓ \(FlyxFormat.bytes(record.downloadedBytes))")
                    .font(.caption2.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
            }
            Spacer(minLength: 4)
            FlyxBadge(title: record.decision.action.title, tone: record.decision.action.tone)
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(FlyxTheme.textMuted)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var matrixSelection: some View {
        FlyxCard {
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
                    HStack(spacing: 6) {
                        ForEach(engineNodes) { node in
                            FlyxChip(title: FlyxFlag.safeLabeledName(node.name), selected: selectedNodes.contains(node.id)) {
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

    private var matrix: some View {
        FlyxCard(spacing: 10) {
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
                        if store.activeGroup == nil { matrixHeading("当前节点", width: 78) }
                    }
                    ForEach(store.matrixRows) { row in
                        Divider().overlay(FlyxTheme.hairline)
                        GridRow {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(FlyxFlag.safeLabeledName(row.nodeName)).font(.footnote.weight(.semibold)).lineLimit(2)
                                if row.error != nil {
                                    Text("检测失败").font(.caption2).foregroundStyle(FlyxTheme.bad)
                                        .accessibilityHint(row.error ?? "")
                                }
                            }.frame(width: 126, alignment: .leading)
                            Text(row.exit.map(flaggedRegion).flatMap { $0.isEmpty ? nil : $0 } ?? "—")
                                .font(.caption).frame(width: 88, alignment: .leading)
                            ForEach(matrixTargets) { target in
                                matrixCell(row.results.first(where: { $0.id == target.id }))
                            }
                            if store.activeGroup == nil, let node = engineNodes.first(where: { $0.id == row.profileID }) {
                                Button(store.activeProfile?.id == node.id ? "当前" : "设为当前") { store.selectNode(node) }
                                    .font(.caption.weight(.semibold))
                                    .disabled(store.activeProfile?.id == node.id)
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

private func routeCaption(_ result: SiteProbeResult) -> String {
    let route = result.route?.action
    if route == .proxy, let exit = result.exitNode { return "走代理 · \(exit)" }
    return route?.title ?? "分流未知"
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
                        Text(result.reason).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                    }
                    if let target = detail.target {
                        Button("检测此站点", systemImage: "waveform.path.ecg") {
                            Task { await store.probe([target]) }
                        }
                        .disabled(store.checkingSites.contains(target.id))
                    }
                    if let connection = detail.connection {
                        FlyxBadge(title: connection.decision.action.title, tone: connection.decision.action.tone)
                        if let name = connection.nodeName { Text(FlyxFlag.safeLabeledName(name)).font(.footnote) }
                        if let error = connection.error { Text(error).font(.footnote).foregroundStyle(FlyxTheme.bad) }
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
