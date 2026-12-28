import FlyxMeshKit
import SwiftUI

struct QuickNodeSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""
    @FocusState private var searching: Bool
    let choices: QuickNodeSelection

    var body: some View {
        let visible = choices.matching(query)
        let currentID = store.displayedProfile?.id
        let busy = store.tunnel.isBusy
        let scope = choices.group?.name ?? store.config.activeFeed?.name ?? "手动节点"
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(scope).lineLimit(2)
                    Spacer(minLength: 4)
                    Text("\(visible.count) / \(choices.nodes.count)").monospacedDigit().fixedSize()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(FlyxTheme.textMuted)
                if busy {
                    Text("正在更新连接，完成后可切换节点。").font(.caption).foregroundStyle(FlyxTheme.amber)
                }
                if choices.nodes.count > 8 {
                    FlyxSearch(prompt: "搜索节点、协议或地址", text: $query, focus: $searching)
                        .accessibilityIdentifier("quickNodes.search")
                }
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            if visible.isEmpty {
                                FlyxEmpty(title: "没有匹配的节点", message: "试试更短的关键词。", icon: "magnifyingglass")
                            }
                            ForEach(visible) { node in row(node, selected: currentID == node.id, busy: busy) }
                        }
                    }
                    .onChange(of: query) {
                        if let first = visible.first { scroll.scrollTo(first.id, anchor: .top) }
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .padding(.horizontal, FlyxTheme.pageGutter)
            .padding(.top, 8)
            .background(FlyxTheme.canvas)
            .navigationTitle("快捷切换")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: store.config) {
                guard !choices.matchesSource(store.config) else { return }
                dismiss()
                store.notice = AppNotice(title: "节点列表已更新", message: "当前来源或可用线路已变化，请重新选择。")
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("全部节点") {
                        dismiss()
                        store.showNodes()
                    }
                    .accessibilityIdentifier("quickNodes.all")
                }
            }
        }
    }

    private func row(_ node: ProxyProfile, selected: Bool, busy: Bool) -> some View {
        let favorite = store.isFavorite(node)
        let large = typeSize.isAccessibilitySize
        let latency = LatencyBadge(result: store.latencies[node.id], testing: store.testingNodes.contains(node.id))
        return HStack(spacing: 2) {
            Button { choose(node) } label: {
                HStack(spacing: 9) {
                    FlyxRouteFlags(flags: CountryFlag.routeFlags(for: node.name), size: 18)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(CountryFlag.unflaggedName(choices.labels.title(node)))
                            .font(.subheadline.weight(.semibold)).lineLimit(2).truncationMode(.middle)
                        if choices.labels[node.id] != nil {
                            Text(node.endpoint).font(.system(.caption, design: .monospaced))
                                .foregroundStyle(FlyxTheme.textMuted).lineLimit(1).truncationMode(.middle)
                        }
                        HStack(spacing: 5) {
                            Text(node.protocolName.isEmpty ? "HTTPS" : node.protocolName.uppercased())
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(FlyxTheme.textMuted)
                            if selected {
                                Label("当前", systemImage: "checkmark")
                                    .font(.caption.weight(.medium)).foregroundStyle(FlyxTheme.accent)
                            }
                        }
                        if large { latency }
                    }
                    Spacer(minLength: 2)
                    if !large { latency }
                }
                .padding(.leading, 12)
                .padding(.vertical, 10)
                .frame(minHeight: 64)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(busy)
            .accessibilityIdentifier("quickNodes.row.\(node.id)")
            Button { store.toggleFavorite(node) } label: {
                Image(systemName: favorite ? "star.fill" : "star")
                    .foregroundStyle(favorite ? FlyxTheme.amber : FlyxTheme.textMuted)
                    .frame(width: 44, height: 48)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(favorite ? "取消收藏" : "收藏") \(choices.labels.title(node))")
            .accessibilityAddTraits(favorite ? .isSelected : [])
        }
        .buttonStyle(.plain)
        .background(selected ? FlyxTheme.accent.opacity(0.09) : FlyxTheme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .strokeBorder(selected ? FlyxTheme.accent : FlyxTheme.hairline, lineWidth: selected ? 1.2 : 0.6)
            .allowsHitTesting(false))
    }

    private func choose(_ node: ProxyProfile) {
        searching = false
        dismiss()
        guard !store.tunnel.isBusy, choices.allows(node, in: store.config) else {
            store.notice = AppNotice(title: "暂时无法切换", message: "当前状态或节点已变化，请重新选择。")
            return
        }
        if store.displayedProfile?.id == node.id { return }
        if let group = choices.group { store.selectGroupMember(group, member: node.name) }
        else { store.selectNode(node) }
    }
}
