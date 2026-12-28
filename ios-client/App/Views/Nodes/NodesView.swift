import FlyxMeshKit
import SwiftUI

struct NodesView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("nodeDisplay") private var display = Display.automatic
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var locateID: String?
    @State private var status: Status = .all
    @State private var favoritesOnly = false
    @State private var addedOnly = false
    @State private var sortByLatency = false
    @State private var filteredExpansion: [String: Bool] = [:]
    @State private var expansion: [String: Bool] = [:]
    @State private var showAllMembers: Set<String> = []
    @State private var byNode = false
    @State private var sheet: Sheet?
    @State private var scannedLink: String?
    @State private var nodeToDelete: ProxyProfile?

    private typealias Status = NodeSearch.Status

    private enum Display: String { case automatic, cards, list }

    private var listLayout: Bool {
        display == .list || (display == .automatic && typeSize >= .xxLarge)
    }

    private enum Sheet: Identifiable {
        case editor(ProxyProfile?), share(String), qr, nodeFilter(SubscriptionFeed), memberships(ProxyProfile, ProxyEngine)

        var id: String {
            switch self {
            case let .editor(node): "editor.\(node?.id ?? "new")"
            case .share: "share"
            case .qr: "qr"
            case let .nodeFilter(feed): "filter.\(feed.id)"
            case let .memberships(node, engine): "groups.\(engine.rawValue).\(node.id)"
            }
        }
    }

    private var columns: [GridItem] {
        if listLayout || typeSize.isAccessibilitySize { return [GridItem(.flexible())] }
        return [GridItem(.adaptive(minimum: 150), spacing: 8)]
    }
    private var nodes: [ProxyProfile] { store.activeProfiles }
    private var filtering: Bool { favoritesOnly || addedOnly || status != .all || query.contains { !$0.isWhitespace } }
    private var reveal: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.2) }

    var body: some View {
        ScrollViewReader { scroll in
            GeometryReader { bounds in
                content(scroll, inlineFilters: bounds.size.width >= 650 && typeSize <= .large)
            }
                .task(id: store.activeCatalog.indexID) { await store.prepareNodeSearch() }
                .onChange(of: locateID) {
                    guard let id = locateID else { return }
                    locateID = nil
                    guard id == store.displayedProfile?.id else { return }
                    scroll.scrollTo("profile." + id, anchor: .center)
                }
                .onChange(of: store.requestedAddedFeedID, initial: true) {
                    guard let id = store.requestedAddedFeedID else { return }
                    store.requestedAddedFeedID = nil
                    guard id == store.config.activeFeedID else { return }
                    clearFilters()
                    addedOnly = true
                    scroll.scrollTo("nodes.start", anchor: .center)
                }
        }
    }

    private func content(_ scroll: ScrollViewProxy, inlineFilters: Bool) -> some View {
        let profiles = nodes
        let groups = store.activeCatalog.groups
        let groupIndex = store.activeCatalog.groupsByName
        let primary = store.activeGroup?.name
        let favoriteIDs = store.activeFavoriteIDs
        let (addedNames, addedCount) = store.addedNodes
        let results = store.matchingNodes(query, favoritesOnly: favoritesOnly, latencies: store.latencies,
                                          status: status, sorted: sortByLatency, added: addedOnly ? addedNames : nil)
        let byName = results.byName
        let filtered = results.nodes
        let visibleGroups = results.groups

        return ScrollView {
            Color.clear.frame(height: 1).id("nodes.start").accessibilityHidden(true)
            LazyVStack(alignment: .leading, spacing: 10) {
                filters(count: filtered.count, favorites: favoriteIDs.count, added: addedCount, counts: results.counts,
                        inline: inlineFilters)
                if !groups.isEmpty {
                    FlyxSegments("节点显示方式", [false, true], selection: $byNode, label: { $0 ? "按节点" : "按策略组" })
                        .accessibilityIdentifier("nodes.layout")
                }
                if let progress = store.batchProgress ?? store.batchResult {
                    progressRow(progress, running: store.batchProgress != nil)
                }
                if let id = store.bandwidthNodeID { bandwidthRow(id) }
                if groups.isEmpty || byNode {
                    if filtered.isEmpty { emptyState(hasNodes: !profiles.isEmpty) }
                    else if !groups.isEmpty {
                        Text("每个节点只列一次，轻点查看所属策略组。")
                            .font(.caption)
                            .foregroundStyle(FlyxTheme.textMuted)
                    }
                    nodeGrid(filtered, endpoints: !groups.isEmpty)
                } else {
                    ForEach(visibleGroups, id: \.0.name) { group, members in
                        groupCard(group, members: members, profiles: byName, groups: groupIndex, primary: primary)
                    }
                    if visibleGroups.isEmpty && filtered.isEmpty { emptyState(hasNodes: true) }
                    if !results.ungrouped.isEmpty {
                        Text("未分组 · \(results.ungrouped.count) 个节点，可测速或收藏")
                            .font(.caption)
                            .foregroundStyle(FlyxTheme.textMuted)
                        nodeGrid(results.ungrouped, endpoints: true)
                    }
                }
            }
            .frame(maxWidth: 1120)
            .padding(.horizontal, FlyxTheme.pageGutter)
            .padding(.top, 8)
            .frame(maxWidth: .infinity)
        }
        .flyxScrollBottomMargin(8)
        .scrollDismissesKeyboard(.interactively)
        .background(FlyxTheme.canvas)
        .navigationTitle("节点")
        .safeAreaInset(edge: .top, spacing: 0) { LocalImportReceipt() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if let current = store.displayedProfile, profiles.count > 1 {
                    Button {
                        searching = false
                        if !filtered.contains(where: { $0.id == current.id }) { clearFilters() }
                        if !groups.isEmpty { byNode = true }
                        locateID = current.id
                        FlyxFeedback.tap()
                    } label: { Image(systemName: "scope") }
                    .accessibilityLabel("定位当前节点，\(store.nodeLabels.title(current))")
                    .accessibilityHint("在节点列表中显示当前选择，必要时清除筛选。")
                    .accessibilityIdentifier("nodes.locate")
                }
            }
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
                    .accessibilityLabel(filtering ? "测速筛选出的 \(filtered.count) 个节点" : "一键测速")
                    .accessibilityIdentifier("nodes.testAll")

                Menu {
                    Picker("节点布局", selection: $display) {
                        Label("自动", systemImage: "rectangle.3.group").tag(Display.automatic)
                        Label("卡片", systemImage: "square.grid.2x2").tag(Display.cards)
                        Label("列表", systemImage: "list.bullet").tag(Display.list)
                    }
                        .accessibilityIdentifier("nodes.layout")
                    Divider()
                    Button("回到列表顶部", systemImage: "arrow.up.to.line") {
                        searching = false
                        scroll.scrollTo("nodes.start", anchor: .center)
                    }
                    .accessibilityIdentifier("nodes.top")
                    if let feed = store.config.activeFeed {
                        Button("设置订阅排除关键词", systemImage: "line.3.horizontal.decrease") {
                            sheet = .nodeFilter(feed)
                        }
                        .accessibilityIdentifier("nodes.nodeFilter")
                    }
                    Toggle("切换时断开旧连接",
                           isOn: Binding(get: { store.config.interruptOnSwitch }, set: store.setInterruptOnSwitch))
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("节点切换设置")
                .accessibilityIdentifier("nodes.switchSettings")

                Menu {
                    Button("新增 HTTPS 节点", systemImage: "plus") { sheet = .editor(nil) }
                        .accessibilityIdentifier("nodes.addHTTPS")
                    Button("粘贴分享链接", systemImage: "link") { sheet = .share("") }
                        .accessibilityIdentifier("nodes.pasteShare")
                    Button("扫描二维码", systemImage: "qrcode.viewfinder") { sheet = .qr }
                        .accessibilityIdentifier("nodes.scanQR")
                } label: { Image(systemName: "plus") }
                .accessibilityLabel("添加节点")
                .accessibilityIdentifier("nodes.add")
            }
        }
        .sheet(item: $sheet, onDismiss: {
            if let link = scannedLink {
                scannedLink = nil
                sheet = .share(link)
            }
        }) { item in
            switch item {
            case let .editor(node): NodeEditorSheet(node: node)
            case let .share(value): LocalImportSheet(offline: false, input: value)
            case let .nodeFilter(feed): FeedNodeFilterSheet(feed: feed)
            case let .memberships(node, engine): NodeMembershipSheet(node: node, engine: engine)
            case .qr:
                QRScannerSheet(title: "扫描节点二维码") { text in
                    scannedLink = text
                    return nil
                }
            }
        }
        .confirmationDialog("删除节点", isPresented: Binding(get: { nodeToDelete != nil }, set: {
            if !$0 { nodeToDelete = nil }
        }), titleVisibility: .visible, presenting: nodeToDelete) { node in
            Button("删除", role: .destructive) { store.deleteNode(node); nodeToDelete = nil }
            Button("取消", role: .cancel) {}
        } message: { node in
            Text("删除「\(store.nodeLabels.title(node))」？\n\(node.endpoint)")
        }
        .onChange(of: store.config.activeFeedID) { resetExpansion() }
        .onChange(of: store.config.engine) { resetExpansion() }
        .onChange(of: query) { filteredExpansion = [:] }
        .onChange(of: status) { filteredExpansion = [:] }
        .onChange(of: favoritesOnly) { filteredExpansion = [:] }
        .onChange(of: addedOnly) { filteredExpansion = [:] }
        .accessibilityIdentifier("nodes")
    }

    private func clearFilters() {
        query = ""
        status = .all
        favoritesOnly = false
        addedOnly = false
        filteredExpansion = [:]
    }

    private func resetExpansion() {
        locateID = nil
        clearFilters()
        expansion = [:]
        showAllMembers = []
        byNode = false
    }

    private func filters(count: Int, favorites: Int, added: Int, counts: [Status: Int], inline: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("当前来源 · \(store.config.activeFeed?.name ?? "手动节点")")
                    .lineLimit(2)
                    .accessibilityIdentifier("nodes.activeSource")
                Spacer(minLength: 0)
                if let feed = store.config.activeFeed, !feed.excludeKeywords.isEmpty {
                    Button("已过滤 \(store.excludedCount(in: feed)) 个") {
                        sheet = .nodeFilter(feed)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(FlyxTheme.textMuted)
            let controls = Group {
                Menu {
                    Picker("测速状态", selection: $status) {
                        ForEach(Status.allCases, id: \.self) { item in
                            Text("\(item.rawValue) · \(counts[item, default: 0])").tag(item)
                        }
                    }
                } label: {
                    filterLabel(status.rawValue, icon: "chevron.down", selected: status != .all)
                }
                .accessibilityLabel("测速状态，\(status.rawValue)")
                .accessibilityIdentifier("nodes.status")
                Button {
                    favoritesOnly.toggle()
                    FlyxFeedback.tap()
                } label: {
                    filterLabel(favorites == 0 ? "收藏" : "收藏 \(favorites)",
                                icon: favoritesOnly ? "star.fill" : "star", selected: favoritesOnly)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("只看收藏，\(favorites) 个节点")
                .accessibilityAddTraits(favoritesOnly ? .isSelected : [])
                .accessibilityIdentifier("nodes.favorites")
                if added > 0 || addedOnly {
                    Button {
                        addedOnly.toggle()
                        FlyxFeedback.tap()
                    } label: {
                        filterLabel("新增 \(added)", icon: "plus.circle", selected: addedOnly)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("只看上次同步新增的 \(added) 个节点")
                    .accessibilityAddTraits(addedOnly ? .isSelected : [])
                    .accessibilityIdentifier("nodes.added")
                }
            }
            let summary = HStack(spacing: 6) {
                Text("\(count) 个节点")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(FlyxTheme.textMuted)
                if filtering {
                    Button { clearFilters() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(FlyxTheme.textMuted)
                            .frame(minWidth: 36, minHeight: FlyxTheme.touchHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("清除筛选")
                    .accessibilityIdentifier("nodes.reset")
                }
            }
            let layout = inline ? AnyLayout(HStackLayout(spacing: 12))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            layout {
                FlyxSearch(prompt: "搜索节点、协议或地址", text: $query, focus: $searching)
                    .accessibilityIdentifier("nodes.search")
                if inline {
                    HStack(spacing: 10) { controls; summary }.fixedSize()
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            controls.fixedSize()
                            Spacer(minLength: 0)
                            summary.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) { controls.fixedSize() }
                            summary
                        }
                        VStack(alignment: .leading, spacing: 4) { controls; summary }
                    }
                }
            }
        }
    }

    private func filterLabel(_ title: String, icon: String, selected: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.caption.weight(.semibold))
            Text(title).font(.subheadline.weight(.medium))
        }
        .foregroundStyle(selected ? FlyxTheme.accent : FlyxTheme.textPrimary)
        .padding(.horizontal, 11)
        .frame(minHeight: 34)
        .background(selected ? FlyxTheme.accent.opacity(0.09) : FlyxTheme.raised, in: Capsule())
        .overlay(Capsule().strokeBorder(selected ? FlyxTheme.accent.opacity(0.45) : FlyxTheme.hairline))
        .frame(minHeight: FlyxTheme.touchHeight)
        .contentShape(Rectangle())
    }

    private func emptyState(hasNodes: Bool) -> some View {
        FlyxCard {
            if hasNodes {
                if favoritesOnly && !nodes.contains(where: store.isFavorite) {
                    FlyxEmpty(title: "还没有收藏节点", message: "点按节点上的星标，将它加入收藏。", icon: "star")
                } else {
                    FlyxEmpty(title: "没有匹配的节点", message: "试试其他搜索词，或清除当前筛选条件。", icon: "magnifyingglass")
                }
                Button("清除筛选") { clearFilters() }.font(.subheadline.weight(.medium))
            } else if store.config.activeFeedID == nil {
                FlyxEmpty(title: "当前内核暂无手动节点", message: "添加 HTTPS 节点，或粘贴分享链接。", icon: "point.3.connected.trianglepath.dotted")
                if store.config.profiles.contains(where: { $0.feed.isEmpty }) { EngineAlternatives() }
                Button("新增 HTTPS 节点") { sheet = .editor(nil) }.buttonStyle(FlyxPrimaryButtonStyle())
            } else {
                FlyxSectionTitle("此订阅暂无兼容节点")
                EngineAlternatives()
                if let feed = store.config.activeFeed, !feed.excludeKeywords.isEmpty {
                    Button("检查过滤", systemImage: "line.3.horizontal.decrease") { sheet = .nodeFilter(feed) }
                        .frame(minHeight: FlyxTheme.touchHeight)
                }
                Button("管理订阅") { store.tab = .subscriptions }.buttonStyle(FlyxPrimaryButtonStyle())
            }
        }
    }

    private func groupCard(_ group: PolicyGroup, members: [String], profiles: [String: ProxyProfile],
                           groups: [String: PolicyGroup], primary: String?) -> some View {
        let expanded = filtering ? (filteredExpansion[group.name] ?? true) : (expansion[group.name] ?? (group.name == primary))
        let current = store.selectedMember(in: group)
        let resolved = store.resolvedMember(in: group, groups: groups)
        let currentProfile = resolved.flatMap { profiles[$0] }
        let pingNodes = filtering ? members.compactMap { profiles[$0] } : groupProfiles(group, profiles: profiles, groups: groups)
        let memberLayout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(spacing: 4))
        return FlyxCard(spacing: 0, padding: 10) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(reveal) {
                        if filtering { filteredExpansion[group.name] = !expanded }
                        else { expansion[group.name] = !expanded }
                    }
                    FlyxFeedback.tap()
                } label: {
                    HStack(spacing: 9) {
                        groupIcon(group)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(memberTitle(group.name)).font(.subheadline.weight(.semibold))
                                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                                    .layoutPriority(1)
                                if group.type != .selector {
                                    FlyxBadge(title: group.type.title)
                                }
                                Text(filtering ? "\(members.count)/\(group.members.count)" : "\(group.members.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(FlyxTheme.textMuted)
                                    .accessibilityLabel(filtering ? "匹配 \(members.count) 个成员，共 \(group.members.count) 个" : "\(group.members.count) 个成员")
                            }
                            memberLayout {
                                HStack(spacing: 4) {
                                    if let name = resolved ?? current {
                                        FlyxRouteFlags(flags: CountryFlag.routeFlags(for: name), size: 12)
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
                groupBody(group, members: members, profiles: profiles, groups: groups, current: current)
                    .padding(.top, 8)
            }
        }
    }

    private func memberTitle(_ name: String?) -> String {
        guard let name else { return "未选出成员" }
        if name == "DIRECT" { return "直连" }
        if name == "REJECT" { return "拒绝" }
        let label = CountryFlag.unflaggedName(name)
        return label.isEmpty ? (name.contains("🇹🇼") ? "台湾" : name) : label
    }

    private func groupProfiles(_ group: PolicyGroup, profiles: [String: ProxyProfile], groups: [String: PolicyGroup]) -> [ProxyProfile] {
        var seen = Set<String>()
        var remaining = Array(group.members.reversed())
        var nodes: [ProxyProfile] = []
        while let member = remaining.popLast() {
            guard seen.insert(member).inserted else { continue }
            if let nested = groups[member] { remaining.append(contentsOf: nested.members.reversed()) }
            else if let profile = profiles[member] { nodes.append(profile) }
        }
        return nodes
    }

    @ViewBuilder private func groupBody(_ group: PolicyGroup, members: [String], profiles: [String: ProxyProfile],
                                        groups: [String: PolicyGroup], current: String?) -> some View {
        let limit = !filtering && !showAllMembers.contains(group.name) ? 24 : members.count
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
                        else if let nested = groups[member] {
                            Button("测速", systemImage: "timer") { store.testBatch(groupProfiles(nested, profiles: profiles, groups: groups)) }
                                .disabled(store.batchProgress != nil)
                        }
                    }
                    .overlay(alignment: .topTrailing) { if let profile { favoriteButton(profile) } }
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
        let flag = CountryFlag.flag(for: group.name)
        if flag != "🌐", flag != "🎯", flag != "🚫" {
            FlyxFlagView(flag: flag, size: 21)
                .frame(width: 35, height: 35)
                .accessibilityHidden(true)
        } else if let brand = ["gemini", "chatgpt", "claude", "youtube", "netflix", "github", "disney"].first(where: name.contains) {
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

    private func nodeGrid(_ profiles: [ProxyProfile], endpoints: Bool) -> some View {
        let activeID = store.displayedProfile?.id
        return LazyVGrid(columns: columns, spacing: 8) {
            ForEach(profiles) { profile in
                let selected = profile.id == activeID
                Button {
                    if endpoints { sheet = .memberships(profile, store.config.engine) }
                    else { store.selectNode(profile) }
                } label: {
                    tile(profile.name, profile: profile, selected: selected, showEndpoint: true)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint(endpoints ? "查看所属策略组和测速选项" : "设为当前节点")
                .accessibilityIdentifier("nodes.row.\(profile.id)")
                .contextMenu { rowActions(profile) }
                .overlay(alignment: .topTrailing) { favoriteButton(profile) }
                .id("profile." + profile.id)
            }
        }
    }

    private func favoriteButton(_ profile: ProxyProfile) -> some View {
        let selected = store.isFavorite(profile)
        return Button { store.toggleFavorite(profile) } label: {
            Image(systemName: selected ? "star.fill" : "star")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(selected ? FlyxTheme.accent : FlyxTheme.textMuted)
                .frame(width: FlyxTheme.touchHeight, height: FlyxTheme.touchHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(selected ? "取消收藏" : "收藏") \(store.nodeLabels.title(profile))")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("nodes.favorite.\(profile.id)")
    }

    @ViewBuilder private func tile(_ name: String, profile: ProxyProfile?, selected: Bool, showEndpoint: Bool) -> some View {
        if listLayout {
            listEntry(name, profile: profile, selected: selected, showEndpoint: showEndpoint)
        } else {
            card(name, profile: profile, selected: selected, showEndpoint: showEndpoint)
        }
    }

    private func listEntry(_ name: String, profile: ProxyProfile?, selected: Bool, showEndpoint: Bool) -> some View {
        let flags = CountryFlag.routeFlags(for: name)
        let title = memberTitle(profile.map { store.nodeLabels.title(name, for: $0.id) } ?? name)
        let kind = profile?.protocolName.uppercased() ?? (name == "DIRECT" || name == "REJECT" ? "规则" : "策略组")
        let large = typeSize >= .xxLarge
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                FlyxRouteFlags(flags: flags, size: 19).accessibilityHidden(true)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(large ? 3 : 2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(FlyxTheme.accent).accessibilityHidden(true)
                }
                Spacer(minLength: 0)
                if let profile, !large {
                    LatencyBadge(result: store.latencies[profile.id], testing: store.testingNodes.contains(profile.id))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(minHeight: 24)
            .padding(.trailing, profile == nil ? 0 : FlyxTheme.touchHeight - 6)
            HStack(spacing: 9) {
                Text(kind)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                if let profile {
                    if large {
                        LatencyBadge(result: store.latencies[profile.id], testing: store.testingNodes.contains(profile.id))
                    } else if showEndpoint {
                        endpointLabel(profile)
                    }
                }
            }
            .foregroundStyle(FlyxTheme.textMuted)
            if large && showEndpoint, let profile { endpointLabel(profile) }
            if let profile, let result = store.bandwidths[profile.id] {
                Text("\(result.mbps.formatted(.number.precision(.fractionLength(1)))) Mbps")
                    .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.good)
            }
        }
        .padding(.horizontal, 13).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? FlyxTheme.accent.opacity(0.09) : FlyxTheme.raised, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(selected ? FlyxTheme.accent : FlyxTheme.hairline, lineWidth: selected ? 1.2 : 0.6)
            .allowsHitTesting(false))
        .contentShape(Rectangle())
    }

    private func endpointLabel(_ profile: ProxyProfile) -> some View {
        ViewThatFits(in: .horizontal) {
            Text(profile.endpoint)
                .font(typeSize.isAccessibilitySize ? .caption.monospacedDigit() : .system(.caption, design: .monospaced))
                .fixedSize(horizontal: true, vertical: true)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.host).lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                    Text("端口 \(String(profile.port))")
                }
                .font(.caption.monospacedDigit())
            } else {
                Text(profile.endpoint)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .foregroundStyle(FlyxTheme.textMuted)
    }

    private func card(_ name: String, profile: ProxyProfile?, selected: Bool, showEndpoint: Bool) -> some View {
        let flags = CountryFlag.routeFlags(for: name)
        let special = flags.contains("🎯") || flags.contains("🚫")
        let protocolName = profile?.protocolName.uppercased() ?? (special ? "规则" : "策略组")
        let latency = profile.flatMap { store.latencies[$0.id] }
        let bandwidth = profile.flatMap { store.bandwidths[$0.id] }
        let infoLayout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 4))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                FlyxRouteFlags(flags: flags, size: 16)
                    .accessibilityHidden(true)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(FlyxTheme.accent)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: 0)
            }
            .padding(.trailing, profile == nil ? 0 : 30)
            .frame(minHeight: 23)
            Text(memberTitle(profile.map { store.nodeLabels.title(name, for: $0.id) } ?? name))
                .font(.footnote.weight(.semibold))
                .lineLimit(2)
                .truncationMode(.middle)
                .fixedSize(horizontal: false, vertical: true)
            infoLayout {
                Text(protocolName)
                    .font(.system(.caption2, design: .monospaced).weight(.medium))
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineLimit(1)
                if let profile {
                    if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                    LatencyBadge(result: latency, testing: store.testingNodes.contains(profile.id))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            if showEndpoint, let profile {
                Text(profile.endpoint)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineLimit(1).truncationMode(.middle)
            }
            if let bandwidth {
                Text("\(bandwidth.mbps.formatted(.number.precision(.fractionLength(1)))) Mbps")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(FlyxTheme.good)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, minHeight: showEndpoint ? 108 : 90, maxHeight: .infinity, alignment: .topLeading)
        .background(selected ? FlyxTheme.accent.opacity(0.09) : FlyxTheme.raised, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(selected ? FlyxTheme.accent : FlyxTheme.hairline, lineWidth: selected ? 1.2 : 0.6)
            .allowsHitTesting(false))
        .contentShape(Rectangle())
    }

    @ViewBuilder private func testActions(_ node: ProxyProfile) -> some View {
        Button(store.isFavorite(node) ? "取消收藏" : "收藏", systemImage: store.isFavorite(node) ? "star.slash" : "star") {
            store.toggleFavorite(node)
        }
        Button("测速", systemImage: "timer") { Task { await store.ping(node) } }
            .disabled(store.testingNodes.contains(node.id))
        Button("测带宽", systemImage: "speedometer") { store.testBandwidth(node) }
            .disabled(store.bandwidthNodeID != nil)
        if let error = store.latencies[node.id]?.error {
            Button("查看测速错误", systemImage: "exclamationmark.circle") {
                store.notice = AppNotice(title: "测速失败 · \(store.nodeLabels.title(node))", message: error)
            }
        }
    }

    @ViewBuilder private func rowActions(_ node: ProxyProfile) -> some View {
        testActions(node)
        if node.isManualHTTPS { Button("编辑", systemImage: "pencil") { sheet = .editor(node) } }
        if !node.feed.isEmpty && NodeDraft.canCopy(node) {
            Button("另存为手动节点", systemImage: "doc.on.doc") { sheet = .editor(node) }
        }
        if node.feed.isEmpty {
            Button("删除", systemImage: "trash", role: .destructive) { nodeToDelete = node }
        }
    }
    private func progressRow(_ progress: LatencyBatch.Summary, running: Bool) -> some View {
        let title = running ? "批量测速" : progress.remaining > 0 ? "已停止" : "测速完成"
        let icon = running ? "gauge.with.dots.needle.50percent" : progress.remaining > 0 ? "pause.circle" :
            progress.retryCount > 0 ? "exclamationmark.circle" : "checkmark.circle"
        let details = [
            "可用 \(progress.available)",
            progress.timeout > 0 ? "超时 \(progress.timeout)" : nil,
            progress.failed > 0 ? "失败 \(progress.failed)" : nil
        ].compactMap { $0 }.joined(separator: " · ")
        let counts = Text(details).font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
        let action = Button {
            store.resumeBatch()
        } label: {
            Text(progress.remaining > 0 ? "继续未测 \(progress.remaining)" : "重测异常 \(progress.retryCount)")
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .frame(minHeight: FlyxTheme.touchHeight)
        }
        .disabled(!store.testingNodes.isEmpty)
        .foregroundStyle(FlyxTheme.accent)
        .accessibilityIdentifier("nodes.retryBatch")

        return FlyxCard(spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(running ? FlyxTheme.accent : progress.retryCount > 0 ? FlyxTheme.amber : FlyxTheme.good)
                    .accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        FlyxSectionTitle(title)
                        Text("\(progress.completed) / \(progress.total)").font(.caption.monospacedDigit())
                    }
                    .fixedSize()
                    VStack(alignment: .leading, spacing: 2) {
                        FlyxSectionTitle(title)
                        Text("\(progress.completed) / \(progress.total)").font(.caption.monospacedDigit())
                    }
                }
                Spacer(minLength: 0)
                if running {
                    Button("停止") { store.cancelBatch() }
                        .font(.subheadline.weight(.semibold)).frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                        .foregroundStyle(FlyxTheme.accent)
                        .accessibilityLabel("停止测速")
                } else {
                    Button { store.dismissBatch() } label: {
                        Image(systemName: "xmark").font(.caption.weight(.bold))
                            .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                    }
                    .foregroundStyle(FlyxTheme.textMuted)
                    .accessibilityLabel("关闭本轮结果")
                }
            }
            GeometryReader { bounds in
                let unit = bounds.size.width / CGFloat(max(1, progress.total))
                HStack(spacing: 0) {
                    FlyxTheme.good.frame(width: CGFloat(progress.available) * unit)
                    FlyxTheme.amber.frame(width: CGFloat(progress.timeout) * unit)
                    FlyxTheme.bad.frame(width: CGFloat(progress.failed) * unit)
                    FlyxTheme.hairline
                }
            }
            .frame(height: 5)
            .clipShape(Capsule())
            .accessibilityHidden(true)
            if !running && progress.retryCount > 0 {
                ViewThatFits(in: .horizontal) {
                    HStack { counts.fixedSize(); Spacer(minLength: 4); action.fixedSize() }
                    VStack(alignment: .leading, spacing: 4) { counts; action }
                }
            } else {
                counts.padding(.top, 4)
            }
        }
        .accessibilityIdentifier(running ? "nodes.batchProgress" : "nodes.batchResult")
    }

    private func bandwidthRow(_ id: String) -> some View {
        FlyxCard(spacing: 9) {
            HStack {
                ProgressView().controlSize(.small)
                Text(store.activeCatalog.node(id: id).map(store.nodeLabels.title) ?? "带宽测试")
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
