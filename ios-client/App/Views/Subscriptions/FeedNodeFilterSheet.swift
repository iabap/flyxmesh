import FlyxMeshKit
import SwiftUI

struct FeedNodeFilterSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @State private var preview: NodeFilterPreview?
    @State private var issue: String?
    @State private var saveError: String?
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    let feed: SubscriptionFeed

    init(feed: SubscriptionFeed) {
        self.feed = feed
        _input = State(initialValue: feed.excludeKeywords.joined(separator: "\n"))
    }

    private struct Request: Equatable {
        let input: String
        let config: AppConfig
    }

    private var keywords: [String] {
        input.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func change(_ value: String) {
        guard value != input else { return }
        input = value
        preview = nil
        issue = nil
        saveError = nil
    }

    private func toggle(_ word: String) {
        focused = false
        let current = keywords
        change((current.contains(word) ? current.filter { $0 != word } : current + [word]).joined(separator: "\n"))
    }

    var body: some View {
        let request = Request(input: input, config: store.config)
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(feed.name).font(.subheadline.weight(.medium))
                        TextEditor(text: Binding(get: { input }, set: change))
                            .focused($focused)
                            .font(.system(.subheadline, design: .monospaced))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .scrollContentBackground(.hidden)
                            .padding(6)
                            .frame(minHeight: 104)
                            .background(FlyxTheme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(alignment: .topLeading) {
                                if input.isEmpty {
                                    Text("例如 到期 或 /测试|备用/")
                                        .font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                                        .padding(.top, 14).padding(.horizontal, 11)
                                        .allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                            .accessibilityLabel("排除关键词")
                            .accessibilityIdentifier("feedFilter.input")
                        let minWidth: CGFloat = typeSize.isAccessibilitySize ? 128 : 62
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth), spacing: 3)], spacing: 0) {
                            ForEach(NodeExclusionMatcher.preset, id: \.self) { keyword in
                                FlyxChip(title: keyword, selected: keywords.contains(keyword)) { toggle(keyword) }
                            }
                        }
                        HStack(spacing: 18) {
                            Button("还原") { focused = false; change(feed.excludeKeywords.joined(separator: "\n")) }
                                .disabled(input == feed.excludeKeywords.joined(separator: "\n"))
                            Button("清空") { focused = false; change("") }.disabled(input.isEmpty)
                            if focused {
                                Spacer(minLength: 0)
                                Button("收起键盘", systemImage: "keyboard.chevron.compact.down") { focused = false }
                                    .labelStyle(.iconOnly)
                                    .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                                    .accessibilityIdentifier("feedFilter.dismissKeyboard")
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderless)
                        .tint(FlyxTheme.accent)
                    }
                    .flyxListRow()
                } footer: {
                    Text("每行一个关键词，匹配节点名称并忽略大小写。支持 /正则表达式/。")
                }
                Section {
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.subheadline).foregroundStyle(FlyxTheme.bad).flyxListRow()
                    } else if let preview {
                        results(preview)
                    } else {
                        ProgressView("正在预览…").font(.subheadline).flyxListRow()
                    }
                } header: {
                    Text("过滤预览")
                } footer: {
                    Text("按此订阅已保存在本机的节点名称统计。过滤会隐藏节点，清空并保存即可恢复。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(FlyxTheme.canvas)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("节点过滤")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let preview, preview.blocked == nil else { return }
                        do {
                            if preview.keywords != feed.excludeKeywords {
                                try store.setExcludeKeywords(preview.keywords, feed: feed)
                                FlyxFeedback.completed()
                            }
                            dismiss()
                        } catch { saveError = error.localizedDescription }
                    }
                    .disabled(preview == nil || preview?.blocked != nil)
                    .accessibilityIdentifier("feedFilter.save")
                }
            }
            .alert("未保存节点过滤", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(saveError ?? "") }
            .task(id: request) {
                preview = nil
                issue = nil
                let lines = keywords
                let id = feed.id
                do {
                    try await Task.sleep(for: .milliseconds(240))
                    let result = try await Task.detached(priority: .userInitiated) {
                        try NodeFilterPreview(config: request.config, feedID: id, input: lines)
                    }.value
                    guard !Task.isCancelled else { return }
                    preview = result
                } catch {
                    if !Task.isCancelled { issue = error.localizedDescription }
                }
            }
        }
    }

    @ViewBuilder private func results(_ value: NodeFilterPreview) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            metric("隐藏", value.hidden, color: value.hidden > 0 ? FlyxTheme.amber : FlyxTheme.textPrimary)
            metric("保留", value.total - value.hidden, color: FlyxTheme.textPrimary)
            metric("恢复", value.restored, color: value.restored > 0 ? FlyxTheme.good : FlyxTheme.textPrimary)
        }.flyxListRow()
        if let blocked = value.blocked {
            Label(blocked, systemImage: "exclamationmark.triangle")
                .font(.subheadline).foregroundStyle(FlyxTheme.bad).flyxListRow()
        } else if value.total > 0 && value.hidden == value.total {
            Label("保存后，这个订阅将没有可用节点。", systemImage: "exclamationmark.triangle")
                .font(.subheadline).foregroundStyle(FlyxTheme.amber).flyxListRow()
        } else if let selected = value.selected {
            Label("当前选择「\(selected)」将被隐藏。", systemImage: "exclamationmark.triangle")
                .font(.subheadline).foregroundStyle(FlyxTheme.amber).flyxListRow()
        }
        examples(value.hiddenExamples, count: value.hidden, title: "将隐藏", color: FlyxTheme.amber)
        examples(value.restoredExamples, count: value.restored, title: "将恢复", color: FlyxTheme.good)
    }

    private func metric(_ label: String, _ count: Int, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.caption).foregroundStyle(FlyxTheme.textMuted)
            Text("\(count)").font(.subheadline.weight(.semibold).monospacedDigit()).foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func examples(_ names: [String], count: Int, title: String, color: Color) -> some View {
        if !names.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(count > names.count ? "\(title) · 前 \(names.count) 个" : title)
                    .font(.caption.weight(.medium)).foregroundStyle(color)
                ForEach(names, id: \.self) { name in
                    FlyxRouteLabel(name: name).font(.subheadline)
                }
            }.flyxListRow()
        }
    }
}
