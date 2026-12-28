import FlyxMeshKit
import SwiftUI

struct RuleTargetPicker: View {
    typealias Filter = RuleTargetDirectory.Filter

    let directory: RuleTargetDirectory
    @Binding var selected: String?
    @State private var search = ""
    @State private var filter: Filter = .all
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    private func choose(_ name: String?) {
        focused = false
        selected = name
        FlyxFeedback.tap()
        dismiss()
    }

    var body: some View {
        let active = directory.filters.contains(filter) ? filter : .all
        let matches = directory.select(search, filter: active, preferred: selected)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                FlyxSearch(prompt: "搜索节点、组名或协议", text: $search, focus: $focused)
                    .accessibilityIdentifier("ruleTarget.search")
                if directory.filters.count > 1 {
                    FlyxFilters(items: directory.filters, selected: active, identifier: "ruleTarget.filter",
                                label: { "\($0.rawValue) \(matches.counts[$0, default: 0])" }) {
                        focused = false
                        filter = $0
                    }
                }
                if !typeSize.isAccessibilitySize { defaultTarget }
            }
            .padding(.horizontal, FlyxTheme.pageGutter)
            .padding(.vertical, 8)
            Divider()
            List {
                if typeSize.isAccessibilitySize { defaultTarget.flyxListRow() }
                if let selected, !directory.contains(selected) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("原目标当前不可用").font(.caption.weight(.medium)).foregroundStyle(FlyxTheme.amber)
                        FlyxRouteLabel(name: selected).font(.subheadline)
                        Text("返回可保留原目标名称，也可在此改用其他出口。")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    }
                    .flyxListRow()
                }
                if matches.entries.isEmpty {
                    let filtered = active != .all || !search.isEmpty
                    VStack(alignment: .leading, spacing: 8) {
                        FlyxEmpty(title: filtered ? "没有匹配的出口" : "当前来源没有可指定的出口",
                                  message: filtered ? "尝试减少关键词，或查看全部出口。" : "可先使用默认主代理，或回到订阅页更新来源。",
                                  icon: "magnifyingglass")
                        if filtered {
                            Button("清除筛选") { focused = false; search = ""; filter = .all }
                                .buttonStyle(.bordered)
                        }
                    }
                    .flyxListRow()
                } else {
                    Section {
                        ForEach(matches.entries) { entry in
                            targetRow(entry).flyxListRow()
                        }
                    } header: {
                        Text(directory.filters.count > 1 ? directory.source : "\(directory.source) · \(matches.entries.count)")
                            .textCase(nil).lineLimit(2).monospacedDigit()
                    }
                }
            }
            .id(active.rawValue + "\n" + search)
            .listStyle(.plain)
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
        }
        .background(FlyxTheme.canvas)
        .navigationTitle("选择代理出口")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if focused {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("收起键盘", systemImage: "keyboard.chevron.compact.down") { focused = false }
                }
            }
        }
    }

    private var defaultTarget: some View {
        Button { choose(nil) } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch").foregroundStyle(FlyxTheme.accent)
                Text("默认主代理").font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                if selected == nil { checkmark }
            }
            .frame(minHeight: FlyxTheme.touchHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == nil ? .isSelected : [])
        .accessibilityIdentifier("ruleTarget.default")
    }

    private var checkmark: some View {
        Image(systemName: "checkmark").font(.subheadline.bold()).foregroundStyle(FlyxTheme.accent)
            .accessibilityHidden(true)
    }

    private func targetRow(_ entry: RuleTargetDirectory.Entry) -> some View {
        Button { choose(entry.name) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if entry.isGroup {
                            Image(systemName: "square.stack.3d.up").font(.footnote).foregroundStyle(FlyxTheme.accent)
                                .accessibilityHidden(true)
                        }
                        Group {
                            if entry.isGroup { Text(entry.name) }
                            else { FlyxRouteLabel(name: entry.name) }
                        }
                        .font(.subheadline.weight(selected == entry.name ? .semibold : .medium))
                        .multilineTextAlignment(.leading)
                        if entry.favorite {
                            Image(systemName: "star.fill").font(.caption).foregroundStyle(FlyxTheme.amber)
                                .accessibilityLabel("已收藏")
                        }
                    }
                    Text(entry.detail).font(.caption).foregroundStyle(FlyxTheme.textMuted)
                }
                Spacer(minLength: 4)
                if selected == entry.name { checkmark }
            }
            .frame(minHeight: FlyxTheme.touchHeight)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == entry.name ? .isSelected : [])
    }
}
