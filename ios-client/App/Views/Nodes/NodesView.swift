import FlyxMeshKit
import SwiftUI

struct NodesView: View {
    @Environment(AppStore.self) private var store
    @State private var query = ""
    @State private var status: Status = .all
    @State private var sortByLatency = false
    @State private var sheet: Sheet?
    @State private var nodeToDelete: ProxyProfile?

    private enum Status: String, CaseIterable {
        case all = "全部"
        case available = "可用"
        case timeout = "超时"
    }

    private enum Sheet: Identifiable {
        case editor(ProxyProfile?), share, qr

        var id: String {
            switch self {
            case let .editor(node): "editor.\(node?.id ?? "new")"
            case .share: "share"
            case .qr: "qr"
            }
        }
    }

    private var engineNodes: [ProxyProfile] { store.config.profiles(for: store.config.engine) }

    private var filtered: [ProxyProfile] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let nodes = engineNodes.filter { node in
            switch store.nodeFilter {
            case .all: break
            case .manual where !node.feed.isEmpty: return false
            case let .feed(id) where node.feed != id: return false
            default: break
            }
            guard search.isEmpty || [node.name, node.host, node.protocolName, node.lineType].contains(where: {
                $0.localizedCaseInsensitiveContains(search)
            }) else { return false }
            let result = store.latencies[node.id]
            switch status {
            case .all: return true
            case .available: return result?.latencyMS != nil && result?.error == nil
            case .timeout: return result?.isTimeout == true
            }
        }
        guard sortByLatency else { return nodes }
        return nodes.enumerated().sorted { lhs, rhs in
            let left = store.latencies[lhs.element.id]?.latencyMS ?? Int.max
            let right = store.latencies[rhs.element.id]?.latencyMS ?? Int.max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    private var groupedFeeds: [SubscriptionFeed] {
        store.config.feeds.filter { feed in
            guard !store.config.groups(for: store.config.engine, feed: feed).isEmpty else { return false }
            switch store.nodeFilter {
            case .all: return true
            case .manual: return false
            case let .feed(id): return id == feed.id
            }
        }
    }

    var body: some View {
        List {
            filters
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 9, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(FlyxTheme.canvas)
            if let progress = store.batchProgress {
                progressRow(progress)
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(FlyxTheme.canvas)
            }
            if let id = store.bandwidthNodeID {
                bandwidthRow(id)
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(FlyxTheme.canvas)
            }
            if !groupedFeeds.isEmpty {
                groups
                    .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(FlyxTheme.canvas)
            }
            if filtered.isEmpty {
                FlyxCard {
                    if engineNodes.isEmpty {
                        FlyxEmpty(title: "当前内核暂无节点", message: "导入兼容订阅，或手动添加 HTTPS 节点。", icon: "point.3.connected.trianglepath.dotted")
                        Button("新增 HTTPS 节点") { sheet = .editor(nil) }
                            .buttonStyle(FlyxPrimaryButtonStyle())
                    } else {
                        FlyxEmpty(title: "没有匹配的节点", message: "试试其他搜索词或筛选条件。", icon: "magnifyingglass")
                        Button("清除筛选") {
                            query = ""
                            status = .all
                            store.nodeFilter = .all
                        }.font(.subheadline.weight(.medium))
                    }
                }
                .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 4, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(FlyxTheme.canvas)
            }
            ForEach(filtered) { node in
                nodeRow(node)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(FlyxTheme.canvas)
                    .contextMenu { rowActions(node) }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button { Task { await store.ping(node) } } label: {
                            Label("测速", systemImage: "timer")
                        }.tint(FlyxTheme.accent)
                        Button { store.testBandwidth(node) } label: {
                            Label("测带宽", systemImage: "speedometer")
                        }.tint(FlyxTheme.good).disabled(store.bandwidthNodeID != nil)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { nodeToDelete = node } label: {
                            Label("删除", systemImage: "trash")
                        }
                        if node.isManualHTTPS {
                            Button { sheet = .editor(node) } label: {
                                Label("编辑", systemImage: "pencil")
                            }.tint(FlyxTheme.accent)
                        }
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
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
                    Button("新增 HTTPS 节点", systemImage: "plus") { sheet = .editor(nil) }
                        .accessibilityIdentifier("nodes.addHTTPS")
                    Button("粘贴分享链接", systemImage: "link") { sheet = .share }
                        .accessibilityIdentifier("nodes.pasteShare")
                    Button("扫描二维码", systemImage: "qrcode.viewfinder") { sheet = .qr }
                        .accessibilityIdentifier("nodes.scanQR")
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加节点")
                .accessibilityIdentifier("nodes.add")
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case let .editor(node): NodeEditorSheet(node: node)
            case .share: ShareImportSheet()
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
            Text(node.feed.isEmpty ? "删除「\(node.name)」？" : "删除「\(node.name)」？下次同步可能重新导入此节点。")
        }
        .onChange(of: store.nodeFilter) {
            query = ""
            status = .all
        }
        .accessibilityIdentifier("nodes")
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    feedChip("全部", .all)
                    ForEach(store.config.feeds) { feed in feedChip(feed.name, .feed(feed.id)) }
                    feedChip("手动节点", .manual)
                }
            }.scrollIndicators(.hidden)
            FlyxSearch(prompt: "搜索节点、地址或协议", text: $query)
                .accessibilityIdentifier("nodes.search")
            HStack(spacing: 6) {
                ForEach(Status.allCases, id: \.self) { item in
                    FlyxChip(title: item.rawValue, selected: item == status) { status = item }
                }
                Spacer()
                Text("\(filtered.count) 个节点").font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
            }
        }
    }

    private func feedChip(_ title: String, _ filter: NodeFeedFilter) -> some View {
        FlyxChip(title: title, selected: store.nodeFilter == filter) { store.nodeFilter = filter }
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

    private var groups: some View {
        FlyxCard {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(groupedFeeds) { feed in
                        if groupedFeeds.count > 1 { Text(feed.name).font(.caption).foregroundStyle(FlyxTheme.textMuted) }
                        ForEach(store.config.groups(for: store.config.engine, feed: feed)) { group in
                            Menu {
                                Button("使用策略组") { store.selectGroup(group, feed: feed) }
                                if group.type == .selector || group.type == .fallback {
                                    ForEach(Array(group.members.enumerated()), id: \.offset) { _, member in
                                        Button(member) { store.selectGroup(group, feed: feed, member: member) }
                                    }
                                }
                            } label: {
                                HStack {
                                    Text(group.name).font(.subheadline.weight(.medium))
                                    Spacer()
                                    Text(groupSelection(group) ?? group.current ?? "\(group.members.count) 个成员")
                                        .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                                        .lineLimit(1)
                                    if store.config.selectedGroup == group.name && store.config.activeFeedID == feed.id {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(FlyxTheme.accent)
                                    } else {
                                        Image(systemName: "chevron.up.chevron.down").font(.caption2)
                                    }
                                }
                                .frame(minHeight: 33)
                            }
                        }
                    }
                }.padding(.top, 8)
            } label: {
                FlyxSectionTitle("策略组")
            }
            .accessibilityIdentifier("nodes.policyGroups")
        }
    }

    private func groupSelection(_ group: PolicyGroup) -> String? {
        if store.config.engine == .xray, let selected = store.config.xrayGroups[group.name] { return selected }
        return store.config.groupSelections[group.name]
    }

    private func nodeRow(_ node: ProxyProfile) -> some View {
        let active = store.activeProfile?.id == node.id
        return Button { store.selectNode(node) } label: {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(active ? FlyxTheme.accent : FlyxTheme.hairline)
                    .frame(width: 3, height: 39)
                VStack(alignment: .leading, spacing: 6) {
                    Text(node.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Text(node.endpoint)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(FlyxTheme.textMuted)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        FlyxBadge(title: node.protocolName.uppercased(), tone: FlyxTheme.accent)
                        if !node.lineType.isEmpty { FlyxBadge(title: node.lineType) }
                    }
                    if let error = store.latencies[node.id]?.error {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(FlyxTheme.bad)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 5) {
                    if store.testingNodes.contains(node.id) {
                        ProgressView().controlSize(.small).accessibilityLabel("测速中")
                    } else {
                        LatencyBadge(result: store.latencies[node.id])
                    }
                    if let bandwidth = store.bandwidths[node.id] {
                        FlyxBadge(title: "\(bandwidth.mbps.formatted(.number.precision(.fractionLength(1)))) Mbps",
                                  tone: FlyxTheme.good)
                    }
                    if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(FlyxTheme.accent) }
                }
            }
            .padding(12)
            .contentShape(Rectangle())
            .flyxCardSurface()
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("nodes.row.\(node.id)")
    }

    @ViewBuilder private func rowActions(_ node: ProxyProfile) -> some View {
        Button("设为当前", systemImage: "checkmark.circle") { store.selectNode(node) }
        Button("测速", systemImage: "timer") { Task { await store.ping(node) } }
            .disabled(store.testingNodes.contains(node.id))
        if let error = store.latencies[node.id]?.error {
            Button("查看测速错误", systemImage: "exclamationmark.circle") {
                store.notice = AppNotice(title: "测速失败 · \(node.name)", message: error)
            }
        }
        Button("测带宽", systemImage: "speedometer") { store.testBandwidth(node) }
            .disabled(store.bandwidthNodeID != nil)
        if node.isManualHTTPS { Button("编辑", systemImage: "pencil") { sheet = .editor(node) } }
        Button("删除", systemImage: "trash", role: .destructive) { nodeToDelete = node }
    }
}
