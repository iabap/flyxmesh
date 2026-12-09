import FlyxMeshKit
import SwiftUI

struct NodesView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""
    @State private var status: Status = .all
    @State private var sortByLatency = false
    @State private var expansion: [String: Bool] = [:]
    @State private var showAllMembers: Set<String> = []
    @State private var showEndpoints = false
    @State private var sheet: Sheet?
    @State private var nodeToDelete: ProxyProfile?

    private enum Status: String, CaseIterable {
        case all = "全部", available = "可用", timeout = "超时"
    }

    private enum Sheet: Identifiable {
        case editor(ProxyProfile?), share, qr, nodeFilter(SubscriptionFeed)

        var id: String {
            switch self {
            case let .editor(node): "editor.\(node?.id ?? "new")"
            case .share: "share"
            case .qr: "qr"
            case let .nodeFilter(feed): "filter.\(feed.id)"
            }
        }
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 8), count: typeSize.isAccessibilitySize ? 1 : 2)
    }
    private var nodes: [ProxyProfile] { store.config.activeProfiles }
    private var groups: [PolicyGroup] { store.config.activePolicyGroups }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var reveal: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.2) }

    var body: some View {
        let profiles = nodes
        let byName = profiles.reduce(into: [String: ProxyProfile]()) { nodes, profile in
            if nodes[profile.name] == nil { nodes[profile.name] = profile }
        }
        let filtered = filteredNodes(profiles)
        let visibleGroups = groups.compactMap { group -> (PolicyGroup, [String])? in
            let members = filteredMembers(group, profiles: byName)
            guard !members.isEmpty || status == .all && matches(group.name) else { return nil }
            return (group, members)
        }

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                filters(count: filtered.count)
                if let feed = store.config.activeFeed {
                    let excluded = store.config.excludedNodeNames(in: feed).count
                    Button {
                        sheet = .nodeFilter(feed)
                    } label: {
                        Label(feed.excludeKeywords.isEmpty ? "节点过滤" : "已过滤 \(excluded) 个节点",
                              systemImage: "line.3.horizontal.decrease")
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                    .accessibilityIdentifier("nodes.nodeFilter")
                }
                if let progress = store.batchProgress { progressRow(progress) }
                if let id = store.bandwidthNodeID { bandwidthRow(id) }
                if groups.isEmpty {
                    if filtered.isEmpty { emptyState(hasNodes: !profiles.isEmpty) }
                    nodeGrid(filtered, endpoints: false)
                } else {
                    ForEach(visibleGroups, id: \.0.name) { group, members in
                        groupCard(group, members: members, profiles: byName)
                    }
                    if visibleGroups.isEmpty && filtered.isEmpty { emptyState(hasNodes: true) }
                    if !filtered.isEmpty { endpoints(filtered) }
                }
            }
            .padding(.horizontal, FlyxTheme.pageGutter)
            .padding(.top, 8)
        }
        .flyxScrollBottomMargin(8)
        .scrollDismissesKeyboard(.interactively)
        .background(FlyxTheme.canvas)
        .navigationTitle("节点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    sortByLatency.toggle()
                    FlyxFeedback.tap()
                } label: {
                    Image(systemName: sortByLatency ? "arrow.down.circle.fill" : "arrow.up.arrow.down")
                }
                .accessibilityLabel("按延迟排序")
                .accessibilityAddTraits(sortByLatency ? .isSelected : [])
                .accessibilityIdentifier("nodes.sort")

                Button { store.testBatch(filtered) } label: { Image(systemName: "timer") }
                    .disabled(filtered.isEmpty || store.batchProgress != nil)
                    .accessibilityLabel("一键测速")
                    .accessibilityIdentifier("nodes.testAll")

                Menu {
                    Toggle("切换节点自动打断旧长连接",
                           isOn: Binding(get: { store.config.interruptOnSwitch }, set: store.setInterruptOnSwitch))
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("节点切换设置")
                .accessibilityIdentifier("nodes.switchSettings")

                Menu {
                    Button("新增 HTTPS 节点", systemImage: "plus") { sheet = .editor(nil) }
                        .accessibilityIdentifier("nodes.addHTTPS")
                    Button("粘贴分享链接", systemImage: "link") { sheet = .share }
                        .accessibilityIdentifier("nodes.pasteShare")
                    Button("扫描二维码", systemImage: "qrcode.viewfinder") { sheet = .qr }
                        .accessibilityIdentifier("nodes.scanQR")
                } label: { Image(systemName: "plus") }
                .accessibilityLabel("添加节点")
                .accessibilityIdentifier("nodes.add")
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case let .editor(node): NodeEditorSheet(node: node)
            case .share: ShareImportSheet()
            case let .nodeFilter(feed): FeedNodeFilterSheet(feed: feed)
            case .qr:
                QRScannerSheet(title: "扫描节点二维码") { text in
                    do { try store.importShare(text); return nil }
                    catch { return "二维码中没有可导入的节点分享链接。" }
                }
            }
        }
        .confirmationDialog("删除节点", isPresented: Binding(get: { nodeToDelete != nil }, set: {
            if !$0 { nodeToDelete = nil }
        }), titleVisibility: .visible, presenting: nodeToDelete) { node in
            Button("删除", role: .destructive) { store.deleteNode(node); nodeToDelete = nil }
            Button("取消", role: .cancel) {}
        } message: { node in
            Text("删除「\(node.name)」？")
        }
        .onChange(of: store.config.activeFeedID) {
            query = ""
            status = .all
            resetExpansion()
        }
        .onChange(of: store.config.engine) { resetExpansion() }
        .accessibilityIdentifier("nodes")
    }

    private func resetExpansion() {
        expansion = [:]
        showAllMembers = []
        showEndpoints = false
    }

    private func filters(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当前来源 · \(store.config.activeFeed?.name ?? "手动节点")")
                .font(.caption)
                .foregroundStyle(FlyxTheme.textMuted)
                .lineLimit(2)
                .accessibilityIdentifier("nodes.activeSource")
            FlyxSearch(prompt: "搜索节点或策略组", text: $query)
                .accessibilityIdentifier("nodes.search")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    statusFilter
                    Spacer(minLength: 6)
                    countLabel(count)
                }
                VStack(alignment: .leading, spacing: 4) {
                    ScrollView(.horizontal) { statusFilter }.scrollIndicators(.hidden)
                    countLabel(count)
                }
            }
        }
    }

    private var statusFilter: some View {
        HStack(spacing: 6) {
            ForEach(Status.allCases, id: \.self) { item in
                FlyxChip(title: item.rawValue, selected: item == status) { status = item }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func countLabel(_ count: Int) -> some View {
        Text("\(count) 个节点")
            .font(.caption.monospacedDigit())
            .foregroundStyle(FlyxTheme.textMuted)
    }

    private func matches(_ text: String) -> Bool {
        search.isEmpty || text.localizedCaseInsensitiveContains(search)
    }

    private func matchesStatus(_ profile: ProxyProfile?) -> Bool {
        let result = profile.flatMap { store.latencies[$0.id] }
        switch status {
        case .all: return true
        case .available: return result?.latencyMS != nil && result?.error == nil
        case .timeout: return result?.isTimeout == true
        }
    }

    private func sortedByLatency<T>(_ values: [T], profile: (T) -> ProxyProfile?) -> [T] {
        guard sortByLatency else { return values }
        func key(_ value: T) -> Int {
            guard let result = profile(value).flatMap({ store.latencies[$0.id] }), result.error == nil else { return Int.max }
            return result.latencyMS ?? Int.max
        }
        return values.enumerated().sorted { first, second in
            (key(first.element), first.offset) < (key(second.element), second.offset)
        }.map(\.element)
    }

    private func filteredNodes(_ profiles: [ProxyProfile]) -> [ProxyProfile] {
        let filtered = profiles.filter {
            matchesStatus($0) && [$0.name, $0.host, $0.protocolName, $0.lineType].contains(where: matches)
        }
        return sortedByLatency(filtered) { $0 }
    }

    private func filteredMembers(_ group: PolicyGroup, profiles: [String: ProxyProfile]) -> [String] {
        let groupMatches = matches(group.name)
        let filtered = group.members.filter { member in
            let profile = profiles[member]
            return matchesStatus(profile) && (groupMatches || matches(member)
                || profile.map { matches($0.host) || matches($0.protocolName) } == true)
        }
        return sortedByLatency(filtered) { profiles[$0] }
    }

    private func emptyState(hasNodes: Bool) -> some View {
        FlyxCard {
            if hasNodes {
                FlyxEmpty(title: "没有匹配的节点", message: "试试其他搜索词或筛选条件。", icon: "magnifyingglass")
                Button("清除筛选") { query = ""; status = .all }.font(.subheadline.weight(.medium))
            } else if store.config.activeFeedID == nil {
                FlyxEmpty(title: "当前内核暂无手动节点", message: "添加 HTTPS 节点，或粘贴分享链接。", icon: "point.3.connected.trianglepath.dotted")
                Button("新增 HTTPS 节点") { sheet = .editor(nil) }.buttonStyle(FlyxPrimaryButtonStyle())
            } else {
                FlyxEmpty(title: "此订阅暂无兼容节点", message: "可切换内核，或在订阅页启用其他订阅。", icon: "globe")
            }
        }
    }

    private func groupCard(_ group: PolicyGroup, members: [String], profiles: [String: ProxyProfile]) -> some View {
        let expanded = expansion[group.name] ?? (!search.isEmpty || status != .all || group.name == store.activeGroup?.name)
        let current = store.selectedMember(in: group)
        let resolved = store.resolvedMember(in: group)
        let currentProfile = resolved.flatMap { profiles[$0] }
        let pingNodes = groupProfiles(group, profiles: profiles)
        let memberLayout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 4))
        return FlyxCard(spacing: 0, padding: 10) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(reveal) { expansion[group.name] = !expanded }
                    FlyxFeedback.tap()
                } label: {
                    HStack(spacing: 9) {
                        groupIcon(group)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(group.name).font(.subheadline.weight(.semibold))
                                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                                    .layoutPriority(1)
                                if group.type != .selector {
                                    FlyxBadge(title: group.type.title)
                                }
                                Text("\(group.members.count)").font(.caption2.monospacedDigit())
                                    .foregroundStyle(FlyxTheme.textMuted)
                                    .accessibilityLabel("\(group.members.count) 个成员")
                            }
                            memberLayout {
                                HStack(spacing: 4) {
                                    if let resolved {
                                        FlyxFlagView(flag: CountryFlag.flag(for: resolved), size: 12)
                                            .accessibilityHidden(true)
                                    }
                                    Text(memberTitle(resolved ?? current))
                                        .font(.caption)
                                        .foregroundStyle(FlyxTheme.textMuted)
                                        .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                                }
                                if let currentProfile {
                                    LatencyBadge(result: store.latencies[currentProfile.id],
                                                 testing: store.testingNodes.contains(currentProfile.id))
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                        }
                        Spacer(minLength: 2)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(FlyxTheme.textMuted)
                    }
                    .frame(minHeight: FlyxTheme.touchHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint(expanded ? "收起成员" : "展开成员")
                .accessibilityIdentifier("nodes.group.\(group.name)")

                Button { store.testBatch(pingNodes) } label: {
                    Image(systemName: "timer")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: FlyxTheme.touchHeight, height: FlyxTheme.touchHeight)
                        .background(FlyxTheme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                .disabled(pingNodes.isEmpty || store.batchProgress != nil)
                .accessibilityLabel("测速 · \(group.name)")
            }
            if expanded {
                groupBody(group, members: members, profiles: profiles, current: current)
                    .padding(.top, 8)
            }
        }
    }

    private func memberTitle(_ name: String?) -> String {
        guard let name else { return "未选出成员" }
        if name == "DIRECT" { return "直连" }
        if name == "REJECT" { return "拒绝" }
        let label = CountryFlag.unflaggedName(name)
        return label.isEmpty ? name : label
    }

    private func groupProfiles(_ group: PolicyGroup, profiles: [String: ProxyProfile]) -> [ProxyProfile] {
        let byName = groups.reduce(into: [String: PolicyGroup]()) { $0[$1.name] = $1 }
        var seen = Set<String>()
        var remaining = Array(group.members.reversed())
        var nodes: [ProxyProfile] = []
        while let member = remaining.popLast() {
            guard seen.insert(member).inserted else { continue }
            if let nested = byName[member] { remaining.append(contentsOf: nested.members.reversed()) }
            else if let profile = profiles[member] { nodes.append(profile) }
        }
        return nodes
    }

    @ViewBuilder private func groupBody(_ group: PolicyGroup, members: [String], profiles: [String: ProxyProfile],
                                        current: String?) -> some View {
        let limit = search.isEmpty && status == .all && !showAllMembers.contains(group.name) ? 24 : members.count
        if group.type == .urltest || group.type == .fallback {
            let automatic = store.config.groupSelections[group.name] == nil
            Button {
                store.selectGroupMember(group, member: nil)
            } label: {
                Label("自动选择", systemImage: automatic ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath")
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: 36)
            }
            .buttonStyle(.plain)
            .foregroundStyle(FlyxTheme.accent)
            .accessibilityAddTraits(automatic ? .isSelected : [])
        }
        if members.isEmpty {
            Text(group.type == .direct ? "🎯 直连" : "暂无可显示的成员")
                .font(.caption)
                .foregroundStyle(FlyxTheme.textMuted)
                .padding(.vertical, 7)
        } else {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(members.prefix(limit)), id: \.self) { member in
                    let profile = profiles[member]
                    let selected = current == member
                    Button { store.selectGroupMember(group, member: member) } label: {
                        tile(member, profile: profile, selected: selected, showEndpoint: false)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("nodes.member.\(group.name).\(member)")
                    .contextMenu {
                        if let profile { testActions(profile) }
                        else if let nested = groups.first(where: { $0.name == member }) {
                            Button("测速", systemImage: "timer") { store.testBatch(groupProfiles(nested, profiles: profiles)) }
                                .disabled(store.batchProgress != nil)
                        }
                    }
                }
            }
            if members.count > limit {
                Button("展开剩余 \(members.count - limit) 个节点") {
                    withAnimation(reveal) { _ = showAllMembers.insert(group.name) }
                }
                .font(.caption.weight(.semibold))
                .frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder private func groupIcon(_ group: PolicyGroup) -> some View {
        let name = group.name.lowercased()
        if let brand = ["gemini", "chatgpt", "claude", "youtube", "netflix", "github", "disney"].first(where: name.contains) {
            SiteBrandIcon(siteID: brand, size: 35)
        } else {
            let symbol = if name.contains("telegram") || name.contains("电报") { "paperplane.fill" }
                else if name.contains("bilibili") || name.contains("哔哩") { "tv" }
                else if ["代理", "节点选择", "proxy"].contains(name) { "globe" }
                else if name.contains("ai") { "sparkles" }
                else if group.type == .direct { "arrow.forward.circle" }
                else { "folder" }
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(FlyxTheme.accent)
                .frame(width: 35, height: 35)
                .background(FlyxTheme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
        }
    }

    private func endpoints(_ filtered: [ProxyProfile]) -> some View {
        FlyxCard(spacing: 5, padding: 10) {
            Button {
                withAnimation(reveal) { showEndpoints.toggle() }
            } label: {
                HStack {
                    Text("全部节点列表（\(filtered.count)）").font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: showEndpoints ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(FlyxTheme.textMuted)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showEndpoints { nodeGrid(filtered, endpoints: true) }
        }
    }

    private func nodeGrid(_ profiles: [ProxyProfile], endpoints: Bool) -> some View {
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(profiles) { profile in
                if endpoints {
                    tile(profile.name, profile: profile, selected: false, showEndpoint: true)
                        .contextMenu { rowActions(profile) }
                } else {
                    let selected = profile.id == store.activeProfile?.id
                    Button { store.selectNode(profile) } label: {
                        tile(profile.name, profile: profile, selected: selected, showEndpoint: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("nodes.row.\(profile.id)")
                    .contextMenu { rowActions(profile) }
                }
            }
        }
    }

    private func tile(_ name: String, profile: ProxyProfile?, selected: Bool, showEndpoint: Bool) -> some View {
        let flag = CountryFlag.flag(for: name)
        let special = ["🎯", "🚫"].contains(flag)
        let protocolName = profile?.protocolName.uppercased() ?? (special ? "规则" : "策略组")
        let latency = profile.flatMap { store.latencies[$0.id] }
        let bandwidth = profile.flatMap { store.bandwidths[$0.id] }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                FlyxFlagView(flag: flag, size: 16)
                Spacer(minLength: 2)
                if let profile {
                    LatencyBadge(result: latency, testing: store.testingNodes.contains(profile.id))
                }
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(FlyxTheme.accent)
                        .accessibilityHidden(true)
                }
            }
            Text(memberTitle(name))
                .font(.footnote.weight(.semibold))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text(protocolName)
                .font(.system(.caption2, design: .monospaced).weight(.medium))
                .foregroundStyle(FlyxTheme.textMuted)
                .lineLimit(1)
            if showEndpoint, let profile {
                Text(profile.endpoint)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineLimit(1)
                if let error = latency?.error {
                    Text(error).font(.caption2).foregroundStyle(FlyxTheme.bad).lineLimit(1)
                }
            }
            if let bandwidth {
                Text("\(bandwidth.mbps.formatted(.number.precision(.fractionLength(1)))) Mbps")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(FlyxTheme.good)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, minHeight: showEndpoint ? 99 : 81, maxHeight: .infinity, alignment: .topLeading)
        .background(selected ? FlyxTheme.accent.opacity(0.10) : FlyxTheme.raised, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(selected ? FlyxTheme.accent : FlyxTheme.hairline, lineWidth: 1)
            .allowsHitTesting(false))
        .contentShape(Rectangle())
    }

    @ViewBuilder private func testActions(_ node: ProxyProfile) -> some View {
        Button("测速", systemImage: "timer") { Task { await store.ping(node) } }
            .disabled(store.testingNodes.contains(node.id))
        Button("测带宽", systemImage: "speedometer") { store.testBandwidth(node) }
            .disabled(store.bandwidthNodeID != nil)
        if let error = store.latencies[node.id]?.error {
            Button("查看测速错误", systemImage: "exclamationmark.circle") {
                store.notice = AppNotice(title: "测速失败 · \(node.name)", message: error)
            }
        }
    }

    @ViewBuilder private func rowActions(_ node: ProxyProfile) -> some View {
        testActions(node)
        if node.isManualHTTPS { Button("编辑", systemImage: "pencil") { sheet = .editor(node) } }
        if node.feed.isEmpty {
            Button("删除", systemImage: "trash", role: .destructive) { nodeToDelete = node }
        }
    }
    private func progressRow(_ progress: (completed: Int, total: Int)) -> some View {
        FlyxCard(spacing: 8) {
            HStack {
                FlyxSectionTitle("批量测速")
                Spacer()
                Text("\(progress.completed) / \(progress.total)").font(.caption.monospacedDigit())
                Button("停止") { store.cancelBatch() }.font(.caption.weight(.semibold))
            }
            ProgressView(value: Double(progress.completed), total: Double(progress.total))
                .accessibilityLabel("批量测速进度")
        }
        .accessibilityIdentifier("nodes.batchProgress")
    }

    private func bandwidthRow(_ id: String) -> some View {
        FlyxCard(spacing: 9) {
            HStack {
                ProgressView().controlSize(.small)
                Text(store.config.profiles.first(where: { $0.id == id })?.name ?? "带宽测试")
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer()
                if let progress = store.bandwidthProgress {
                    Text("\(progress.mbps.formatted(.number.precision(.fractionLength(1)))) Mbps")
                        .font(.caption.monospacedDigit())
                }
                Button("取消") { store.cancelBandwidth() }
                    .font(.caption.weight(.semibold))
                    .accessibilityIdentifier("nodes.cancelBandwidth")
            }
        }
    }

}

private extension PolicyGroup.Kind {
    var title: String {
        switch self {
        case .selector: "选择"
        case .urltest: "自动"
        case .fallback: "故障转移"
        case .direct: "直连"
        }
    }
}
