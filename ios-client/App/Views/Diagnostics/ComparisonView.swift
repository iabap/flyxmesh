import FlyxMeshKit
import SwiftUI

struct ComparisonView: View {
    @Environment(AppStore.self) private var store
    @State private var picking = false
    @State private var sortSite: String?
    private let targets = SiteTarget.comparison

    var body: some View {
        let nodes = store.activeProfiles
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let picked = store.comparisonSelection.compactMap { byID[$0] }
        let rows = store.comparing ? store.matrixRows : NodeMatrixRow.ranked(store.matrixRows, for: sortSite)
        FlyxCard(spacing: 10) {
            HStack {
                FlyxSectionTitle("对比节点")
                Spacer()
                FlyxBadge(title: "已选 \(picked.count) / \(NodeMatrixRow.limit)", tone: FlyxTheme.accent)
            }
            if nodes.isEmpty {
                FlyxEmpty(title: "暂无节点可对比", message: "先添加节点、导入订阅或切换内核。", icon: "tablecells")
                Button("前往节点") { store.showNodes() }
            } else {
                selection(nodes, picked: picked)
                if store.comparing {
                    ProgressView(value: Double(rows.count), total: Double(max(1, store.comparisonTotal)))
                    Text("正在对比 · 已完成 \(rows.count) / \(store.comparisonTotal)")
                        .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                } else if rows.count < store.comparisonTotal {
                    Text("已停止 · 已完成 \(rows.count) / \(store.comparisonTotal)")
                        .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                }
                Button {
                    if store.comparing { store.cancelComparison() }
                    else { store.compare() }
                } label: {
                    Label(store.comparing ? "停止对比" : "开始对比", systemImage: store.comparing ? "stop.fill" : "tablecells")
                }
                .buttonStyle(FlyxPrimaryButtonStyle())
                .disabled(picked.isEmpty && !store.comparing)
                .accessibilityIdentifier("diagnostics.compare")
            }
        }
        .sheet(isPresented: $picking) { ComparisonPicker() }

        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    FlyxSectionTitle(store.comparing ? "检测进度" : "上次对比")
                    Spacer()
                    if !store.comparing {
                        Picker("排序依据", selection: $sortSite) {
                            Text("综合表现").tag(String?.none)
                            ForEach(targets) { site in Text(site.name).tag(Optional(site.id)) }
                        }
                        .accessibilityIdentifier("diagnostics.matrixSort")
                    }
                }
                if !store.comparing {
                    Text(explanation(rows)).font(.caption).foregroundStyle(FlyxTheme.textMuted)
                }
            }
            .accessibilityIdentifier("diagnostics.matrix")
            let currentID = store.config.mode == .direct ? nil : store.displayedProfile?.id
            let group = store.activeGroup
            ForEach(rows) { row in
                if let node = byID[row.id] {
                    ComparisonCard(row: row, node: node, current: currentID == row.id, group: group,
                                   sortSite: store.comparing ? nil : sortSite)
                }
            }
        }
    }

    @ViewBuilder
    private func selection(_ nodes: [ProxyProfile], picked: [ProxyProfile]) -> some View {
        if picked.isEmpty {
            Text("独立检测 \(targets.count) 个站点，保留当前代理线路。")
                .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    ForEach(picked) { node in
                        Button {
                            store.setComparisonSelection(store.comparisonSelection.filter { $0 != node.id })
                        } label: {
                            HStack(spacing: 6) {
                                FlyxRouteLabel(name: store.nodeLabels.title(node)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200)
                                if !store.comparing { Image(systemName: "xmark.circle.fill").foregroundStyle(FlyxTheme.textMuted) }
                            }
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 10).padding(.vertical, 8)
                            .background(FlyxTheme.inset, in: Capsule())
                            .frame(minHeight: FlyxTheme.touchHeight)
                        }
                        .buttonStyle(.plain).disabled(store.comparing)
                        .accessibilityLabel(store.nodeLabels.title(node))
                        .accessibilityHint("移出对比")
                    }
                }
            }.scrollIndicators(.hidden)
        }
        if !store.comparing {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { selectionActions(nodes, empty: picked.isEmpty) }
                VStack(alignment: .leading) { selectionActions(nodes, empty: picked.isEmpty) }
            }
            .font(.subheadline.weight(.medium))
        }
    }

    @ViewBuilder
    private func selectionActions(_ nodes: [ProxyProfile], empty: Bool) -> some View {
        Button(empty ? "选择节点" : "调整选择", systemImage: "list.bullet") { picking = true }
            .buttonStyle(.bordered).accessibilityIdentifier("diagnostics.pickNodes")
        if empty {
            let favorites = nodes.filter { store.isFavorite($0) }
            let batch = (favorites.isEmpty ? nodes : favorites).prefix(NodeMatrixRow.limit)
            Button(favorites.isEmpty ? "选择前 \(batch.count) 个" : "选取收藏 \(batch.count) 个") {
                store.setComparisonSelection(batch.map(\.id))
            }
        } else {
            Button("清空") { store.setComparisonSelection([]) }
        }
    }

    private func explanation(_ rows: [NodeMatrixRow]) -> String {
        if let sortSite {
            let any = rows.contains { $0.results.contains { $0.id == sortSite && $0.state == .ok } }
            return any ? "优先显示通过所选站点且响应更快的节点。" : "本轮没有节点通过该站点，按综合表现排列。"
        }
        if rows.allSatisfy({ $0.summary.passed == 0 }) { return "本轮没有节点通过检测，请检查连接后重试。" }
        return "优先显示通过站点更多的节点，数量相同时比较响应时间中位数。"
    }
}

private struct ComparisonPicker: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var filter = Filter.all
    private enum Filter: String, CaseIterable { case all = "全部", favorites = "收藏", selected = "已选" }

    var body: some View {
        let selected = store.comparisonSelection
        let favorites = store.activeFavoriteIDs
        let matches = store.matchingNodes(query, favoritesOnly: filter == .favorites)
        let visible = filter == .selected ? matches.nodes.filter { selected.contains($0.id) } : matches.nodes
        let additions = visible.filter { !selected.contains($0.id) }.prefix(max(0, NodeMatrixRow.limit - selected.count))
        NavigationStack {
            VStack(spacing: 10) {
                FlyxSearch(prompt: "节点、协议、地址或组名", text: $query)
                    .task(id: store.activeCatalog.indexID) { await store.prepareNodeSearch() }
                FlyxSegments("筛选范围", Filter.allCases, selection: $filter, label: \.rawValue)
                HStack(spacing: 12) {
                    Text("\(visible.count) 个节点").foregroundStyle(FlyxTheme.textMuted)
                    Spacer()
                    Button(additions.isEmpty ? "批量选择" : "加选 \(additions.count) 个") {
                        store.setComparisonSelection(selected + additions.map(\.id))
                    }.disabled(additions.isEmpty)
                    Button("清空") { store.setComparisonSelection([]) }.disabled(selected.isEmpty)
                }.font(.subheadline.monospacedDigit())
                if visible.isEmpty {
                    FlyxEmpty(title: "没有符合条件的节点", message: filter == .favorites && favorites.isEmpty ?
                              "点按节点上的星标，即可加入收藏。" : "试试其他关键词或显示全部节点。", icon: "magnifyingglass")
                    Button("显示全部") { query = ""; filter = .all }
                    Spacer()
                } else {
                    List(visible) { node in
                        let picked = selected.contains(node.id)
                        Button {
                            store.setComparisonSelection(picked ? selected.filter { $0 != node.id } : selected + [node.id])
                            FlyxFeedback.tap()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                    .font(.title3).foregroundStyle(picked ? FlyxTheme.accent : FlyxTheme.textMuted)
                                VStack(alignment: .leading, spacing: 3) {
                                    FlyxRouteLabel(name: store.nodeLabels.title(node)).lineLimit(2).truncationMode(.middle)
                                    if store.nodeLabels[node.id] != nil {
                                        Text(node.endpoint).font(.caption).foregroundStyle(FlyxTheme.textMuted)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                }
                                Spacer()
                                if favorites.contains(node.id) {
                                    Image(systemName: "star.fill").foregroundStyle(FlyxTheme.amber).accessibilityLabel("已收藏")
                                }
                                Text(node.protocolName.uppercased()).font(.caption2).foregroundStyle(FlyxTheme.textMuted)
                            }
                            .font(.subheadline.weight(.medium)).frame(minHeight: FlyxTheme.touchHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!picked && selected.count >= NodeMatrixRow.limit)
                        .accessibilityAddTraits(picked ? .isSelected : [])
                        .accessibilityIdentifier("diagnostics.compareNode.\(node.id)")
                        .listRowInsets(EdgeInsets(top: 3, leading: 8, bottom: 3, trailing: 8))
                        .flyxListRow()
                    }
                    .listStyle(.plain).scrollDismissesKeyboard(.interactively)
                    .id([filter.rawValue, query])
                }
            }
            .padding(.horizontal, FlyxTheme.pageGutter)
            .background(FlyxTheme.surface)
            .navigationTitle("选择节点 · \(selected.count)/\(NodeMatrixRow.limit)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct ComparisonCard: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let row: NodeMatrixRow
    let node: ProxyProfile
    let current: Bool
    let group: PolicyGroup?
    let sortSite: String?

    private var canSelect: Bool {
        guard !store.tunnel.isBusy, store.config.mode != .direct else { return false }
        if let group {
            return group.type == .selector && group.members.contains(node.name) && (store.nodeLabels[node.id] ?? 1) == 1
        }
        return store.activeCatalog.groups.isEmpty
    }

    var body: some View {
        FlyxCard(spacing: 8, padding: 13) {
            let stats = row.summary
            HStack(spacing: 4) {
                FlyxRouteLabel(name: store.nodeLabels.title(node)).font(.subheadline.weight(.semibold))
                    .lineLimit(2).truncationMode(.middle)
                Spacer(minLength: 2)
                let favorite = store.isFavorite(node)
                Button { store.toggleFavorite(node) } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .foregroundStyle(favorite ? FlyxTheme.amber : FlyxTheme.textMuted)
                        .frame(width: FlyxTheme.touchHeight, height: FlyxTheme.touchHeight)
                        .contentShape(Rectangle())
                }.accessibilityLabel("\(favorite ? "取消收藏" : "收藏") \(store.nodeLabels.title(node))")
                if current {
                    FlyxBadge(title: "当前", tone: FlyxTheme.good)
                } else if canSelect && !store.comparing {
                    Button("设为当前") {
                        if let group { store.selectGroupMember(group, member: node.name) }
                        else { store.selectNode(node) }
                    }.font(.caption.weight(.semibold))
                }
            }
            HStack {
                let median = stats.medianMS.map { " · 中位 \($0) ms" } ?? ""
                Text("通过 \(stats.passed)/\(SiteTarget.comparison.count)\(median)").foregroundStyle(FlyxTheme.textMuted)
                Spacer()
                if let exit = row.exit {
                    Text(exit.country.flatMap { $0.isEmpty ? nil : $0 } ?? exit.region)
                        .foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
                }
            }.font(.caption.monospacedDigit())
            if row.error != nil {
                Label("未能启动节点检测", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(FlyxTheme.bad)
            } else {
                let count = typeSize.isAccessibilitySize ? 2 : 5
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: count), spacing: 5) {
                    ForEach(SiteTarget.comparison) { site in
                        let result = row.results.first { $0.id == site.id }
                        let label = result?.state == .ok ? "\(result?.latencyMS ?? 0) ms" : (result?.state.title ?? "—")
                        VStack(spacing: 6) {
                            SiteBrandIcon(siteID: site.id, size: 19)
                            Text(label).font(.caption2.monospacedDigit().weight(.medium))
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .foregroundStyle(result?.state.tone ?? FlyxTheme.textMuted)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(sortSite == site.id ? FlyxTheme.accent.opacity(0.13) : FlyxTheme.inset,
                                    in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(site.name) \(label)")
                    }
                }
            }
        }
    }
}
