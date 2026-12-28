import FlyxMeshKit
import SwiftUI

struct NodeChangesSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let feedID: String

    var body: some View {
        NavigationStack {
            Group {
                if let feed = store.config.feeds.first(where: { $0.id == feedID }) {
                    let changes = feed.syncNodeChanges ?? SubscriptionNodeChanges()
                    let active = store.config.activeFeedID == feedID
                    let added = Set(changes.added)
                    let count = active ? store.config.activeProfiles.lazy.filter { added.contains($0.name) }.count : 0
                    NodeChangeList(feed: feed, directory: NodeChangeDirectory(changes), active: active, availableCount: count) {
                        guard feedID == store.config.activeFeedID else { return }
                        dismiss()
                        store.requestedAddedFeedID = feedID
                        store.showNodes()
                    }
                } else {
                    FlyxEmpty(title: "订阅已移除", message: "请返回订阅列表。", icon: "tray")
                }
            }
            .background(FlyxTheme.canvas)
            .navigationTitle("节点变化")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("关闭", action: dismiss.callAsFunction) }
            }
        }
    }
}

private struct NodeChangeList: View {
    let feed: SubscriptionFeed
    let directory: NodeChangeDirectory
    let active: Bool
    let availableCount: Int
    let showAdded: () -> Void
    @State private var query = ""
    @State private var filter: NodeChangeDirectory.Filter = .all
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let matches = directory.select(query, filter: filter)
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(feed.name).font(.headline)
                    if let date = feed.syncedAt {
                        Text("上次同步 · \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    }
                    if availableCount > 0 {
                        Button(action: showAdded) {
                            Label("查看当前内核的新增节点 · \(availableCount)", systemImage: "arrow.right.circle")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(FlyxTheme.accent)
                                .frame(minHeight: FlyxTheme.touchHeight, alignment: .leading)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityHint("仅显示当前内核中的新增节点，不会切换线路。")
                        .accessibilityIdentifier("changes.nodes")
                    } else if feed.syncNodeChanges?.added.isEmpty == false {
                        Text(active ? "当前内核或节点过滤条件下没有新增节点。" : "启用此订阅后，可在节点页筛选新增线路。")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    }
                }
                .flyxListRow()
            } footer: {
                Text("对比上次成功同步前后所有内核的节点名称。同名节点的配置更新不计入变化。")
            }
            if !directory.rows.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        FlyxSearch(prompt: "搜索节点名称，空格组合", text: $query, focus: $focused)
                            .accessibilityIdentifier("changes.search")
                        FlyxFilters(items: NodeChangeDirectory.Filter.allCases, selected: filter, identifier: "changes.filter",
                                    label: { "\($0.rawValue) \(matches.counts[$0, default: 0])" }) { value in
                            focused = false
                            filter = value == filter ? .all : value
                        }
                    }
                    .flyxListRow()
                }
            }
            Section {
                if directory.rows.isEmpty {
                    Text("上次同步节点名单无变化").foregroundStyle(FlyxTheme.textMuted).flyxListRow()
                } else if matches.rows.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("没有匹配的节点变化").foregroundStyle(FlyxTheme.textMuted)
                        Button("清除筛选") { focused = false; query = ""; filter = .all }
                    }.flyxListRow()
                } else {
                    ForEach(matches.rows) { row in
                        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 10))
                        layout {
                            FlyxBadge(title: row.kind.rawValue, tone: row.kind == .added ? FlyxTheme.good : FlyxTheme.bad)
                            FlyxRouteLabel(name: row.name, size: 16)
                                .font(.subheadline.weight(.medium)).textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .flyxListRow()
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }
}
