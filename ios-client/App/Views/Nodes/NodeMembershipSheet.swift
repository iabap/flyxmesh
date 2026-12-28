import FlyxMeshKit
import SwiftUI

struct NodeMembershipSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""
    @FocusState private var groupFocused: Bool
    let node: ProxyProfile
    let engine: ProxyEngine

    var body: some View {
        let catalog = store.activeCatalog
        NavigationStack {
            Group {
                if engine == store.config.engine, catalog.node(id: node.id) == node {
                    // Group references use the first endpoint with that name, just like the compiler.
                    let unique = catalog.member(named: node.name)?.id == node.id
                    let groups = unique ? catalog.groups.filter {
                        $0.type != .direct && $0.members.contains(node.name)
                    } : []
                    content(groups)
                } else {
                    FlyxEmpty(title: "节点已变更", message: "请返回节点列表重新选择。", icon: "arrow.clockwise")
                        .padding()
                }
            }
            .background(FlyxTheme.canvas)
            .navigationTitle("节点详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("关闭", action: dismiss.callAsFunction) }
            }
        }
    }

    private func content(_ groups: [PolicyGroup]) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = groups.count > 8 && !term.isEmpty ? groups.filter { $0.name.localizedCaseInsensitiveContains(term) } : groups
        let searching = groups.count > 8 && (groupFocused || !term.isEmpty)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if searching {
                    Text(store.nodeLabels.title(node)).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                } else {
                    details
                }
                if groups.isEmpty {
                    FlyxEmpty(title: "未分组", message: "此节点没有加入可选策略组。", icon: "square.stack.3d.up")
                } else {
                    if !searching {
                        FlyxSectionTitle("所属策略组 · \(groups.count)")
                            .padding(.top, 6)
                        Text("轻点需要切换到此节点的策略组。")
                            .font(.footnote)
                            .foregroundStyle(FlyxTheme.textMuted)
                    }
                    if groups.count > 8 {
                        FlyxSearch(prompt: "搜索策略组", text: $query, focus: $groupFocused)
                        if searching {
                            Text("匹配 \(filtered.count) / \(groups.count) 个策略组")
                                .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                        }
                    }
                    if filtered.isEmpty {
                        FlyxEmpty(title: "没有匹配的策略组", message: "试试更短的组名。", icon: "magnifyingglass")
                    }
                    ForEach(filtered) { group in groupButton(group) }
                }
            }
            .padding(FlyxTheme.pageGutter)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var details: some View {
        let favorite = store.isFavorite(node)
        let busy = store.bandwidthNodeID == node.id
        let actions = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return FlyxCard(spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.nodeLabels.title(node)).font(.headline)
                    Text("\(node.protocolName.uppercased()) · \(node.endpoint)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(FlyxTheme.textMuted)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button {
                    store.toggleFavorite(node)
                } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .foregroundStyle(favorite ? FlyxTheme.amber : FlyxTheme.textMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(favorite ? "取消收藏" : "收藏")
            }
            HStack {
                LatencyBadge(result: store.latencies[node.id], testing: store.testingNodes.contains(node.id))
                if let bandwidth = busy ? store.bandwidthProgress : store.bandwidths[node.id] {
                    Text("\(bandwidth.mbps.formatted(.number.precision(.fractionLength(1)))) Mbps")
                        .font(.footnote.monospacedDigit().weight(.medium)).foregroundStyle(FlyxTheme.good)
                }
            }
            if let error = store.latencies[node.id]?.error {
                Text(error).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
            }
            actions {
                Button {
                    Task { await store.ping(node) }
                } label: {
                    Label("测试延迟", systemImage: "timer").frame(maxWidth: .infinity, minHeight: 30)
                }
                .disabled(store.testingNodes.contains(node.id))
                Button {
                    if busy { store.cancelBandwidth() } else { store.testBandwidth(node) }
                } label: {
                    Label(busy ? "停止测试" : "测试带宽", systemImage: busy ? "stop.circle" : "speedometer")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .disabled(!busy && store.bandwidthNodeID != nil)
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.bordered)
            Text(!busy && store.bandwidthNodeID != nil ? "正在测试其他节点的带宽。" : "每次带宽测试最多下载 8 MiB，计入节点用量。")
                .font(.caption)
                .foregroundStyle(FlyxTheme.textMuted)
        }
    }

    @ViewBuilder private func groupButton(_ group: PolicyGroup) -> some View {
        let pinned = store.config.groupSelections[group.name]
        let active = pinned == node.name
        let detail = if active { "已选中此节点" }
        else if group.type != .selector && pinned == nil { "轻点改为手动选择" }
        else if let current = store.selectedMember(in: group) { "当前 · \(current)" }
        else { "尚未选择" }
        let label = FlyxCard(spacing: 0, padding: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.name).font(.subheadline.weight(.semibold))
                    Text(detail).font(.caption).foregroundStyle(active ? FlyxTheme.accent : FlyxTheme.textMuted)
                }
                Spacer(minLength: 4)
                Image(systemName: active ? "checkmark.circle.fill" : "chevron.right")
                    .foregroundStyle(active ? FlyxTheme.accent : FlyxTheme.textMuted)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        if active {
            label.accessibilityElement(children: .combine).accessibilityAddTraits(.isSelected)
        } else {
            Button {
                store.selectGroupMember(group, member: node.name)
                dismiss()
            } label: { label }
            .buttonStyle(.plain)
            .accessibilityIdentifier("nodes.chooseGroup.\(group.name)")
        }
    }
}
