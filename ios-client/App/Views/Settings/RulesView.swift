import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct RulesView: View {
    @Environment(AppStore.self) private var store
    @State private var section: RuleSection = .custom
    @State private var editingMode: EditMode = .inactive
    @State private var selectedFeedID: String?
    @State private var sheet: Sheet?
    private let focus: RouteDecision?

    init(focus: RouteDecision? = nil) {
        self.focus = focus
        _section = State(initialValue: focus?.layer == .feed ? .feed : .custom)
        _selectedFeedID = State(initialValue: focus?.layer == .feed ? focus?.feedID : nil)
    }

    private enum RuleSection: String, CaseIterable {
        case custom = "自定义规则"
        case feed = "订阅规则"
    }

    private enum Sheet: Identifiable {
        case editor(CustomRule?), override(FeedRule), batch, check
        var id: String {
            switch self {
            case let .editor(rule): "editor.\(rule?.id ?? "new")"
            case let .override(rule): "override.\(rule.signature)"
            case .batch: "batch"
            case .check: "check"
            }
        }
    }

    var body: some View {
        ScrollViewReader { scroll in
            rulesList
                .task {
                    if let id = focus?.ruleID { scroll.scrollTo(id, anchor: .center) }
                }
        }
    }

    private var rulesList: some View {
        let config = store.config
        let selectedFeed = config.feeds.first { $0.id == selectedFeedID } ?? config.activeFeed ?? config.feeds.first
        return List {
            Section {
                FlyxSegments("规则来源", RuleSection.allCases, selection: $section, label: \.rawValue)
                    .accessibilityIdentifier("rules.section")
                    .flyxListRow()

                Picker("兜底策略", selection: Binding(get: { store.config.ruleFallback }, set: store.setFallback)) {
                    ForEach(RuleFallback.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .flyxListRow()
                .accessibilityIdentifier("rules.fallback")
            } footer: {
                Label("本地地址、私有网段与 .local 域名始终直连。", systemImage: "checkmark.shield")
                    .foregroundStyle(FlyxTheme.textMuted)
            }

            switch section {
            case .custom:
                RuleRows(directory: RuleDirectory(custom: config.customRules), custom: config.customRules,
                         feed: nil, editing: editingMode.isEditing, focus: focus, sheet: $sheet)
            case .feed:
                if let feed = selectedFeed {
                    Section {
                        if config.feeds.count > 1 {
                            Picker("规则来源", selection: Binding(get: { feed.id }, set: { selectedFeedID = $0 })) {
                                ForEach(config.feeds) { item in
                                    Text(item.name + (item.id == config.activeFeedID ? " · 当前" : "")).tag(item.id)
                                }
                            }.flyxListRow()
                        } else {
                            Label(feed.name, systemImage: "tray").flyxListRow()
                        }
                    } footer: {
                        if config.activeFeedID != feed.id {
                            Label("当前为预览。启用该订阅后可调整规则。", systemImage: "eye")
                        }
                    }
                    RuleRows(directory: RuleDirectory(custom: config.customRules, subscription: feed.rules,
                                                      disabled: config.disabledFeedRuleSignatures(in: feed)),
                             custom: config.customRules, feed: feed, editing: false, focus: focus, sheet: $sheet)
                        .id(feed.id)
                } else {
                    FlyxEmpty(title: "还没有订阅", message: "导入订阅后可在这里查看规则。", icon: "tray").flyxListRow()
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.interactively)
        .flyxScrollBottomMargin()
        .scrollContentBackground(.hidden)
        .background(FlyxTheme.canvas)
        .environment(\.editMode, $editingMode)
        .navigationTitle("分流规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if section == .custom {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if store.config.customRules.count > 1 || editingMode.isEditing {
                        Button(editingMode.isEditing ? "完成" : "排序") {
                            withAnimation { editingMode = editingMode.isEditing ? .inactive : .active }
                        }
                        .accessibilityIdentifier("rules.reorder")
                    }
                    Menu {
                        Button("新增规则", systemImage: "plus") { sheet = .editor(nil) }
                            .accessibilityIdentifier("rules.add")
                        Button("批量导入与导出", systemImage: "arrow.up.arrow.down") { sheet = .batch }
                            .accessibilityIdentifier("rules.batch")
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("规则操作")
                }
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case let .editor(rule): RuleEditorSheet(rule: rule, rules: store.config.customRules)
            case let .override(rule):
                RuleEditorSheet(rule: CustomRule(type: rule.type, value: rule.value, action: rule.action, target: rule.target),
                                rules: store.config.customRules, editing: false)
            case .batch: RulesBatchSheet()
            case .check: RuleCheckSheet { sheet = .editor($0) }
            }
        }
        .onChange(of: section) { editingMode = .inactive }
        .accessibilityIdentifier("rules")
    }

    private struct RuleRows: View {
        @Environment(AppStore.self) private var store
        let directory: RuleDirectory
        let custom: [CustomRule]
        let feed: SubscriptionFeed?
        let editing: Bool
        let focus: RouteDecision?
        @Binding var sheet: Sheet?
        @State private var search: String
        @State private var filter = RuleDirectory.Filter.all
        @State private var exact: RouteDecision?
        @State private var deleting: CustomRule?
        @FocusState private var searchFocused: Bool

        init(directory: RuleDirectory, custom: [CustomRule], feed: SubscriptionFeed?, editing: Bool,
             focus: RouteDecision?, sheet: Binding<Sheet?>) {
            self.directory = directory
            self.custom = custom
            self.feed = feed
            self.editing = editing
            self.focus = focus
            _sheet = sheet
            let reference = focus?.layer == .feed && feed != nil && focus?.feedID == feed?.id ? focus : nil
            _search = State(initialValue: reference?.ruleValue ?? "")
            _exact = State(initialValue: reference)
        }

        var body: some View {
            let selection = directory.select(query: search, filter: filter, exact: exact)
            if directory.rows.isEmpty {
                empty
            } else {
                if !editing {
                    Section {
                        VStack(spacing: 6) {
                            FlyxSearch(prompt: "匹配项、动作或出口，空格组合", text: $search, focus: $searchFocused)
                                .accessibilityIdentifier(feed == nil ? "rules.customSearch" : "rules.feedSearch")
                                .onChange(of: search) { exact = nil }
                            filters(selection)
                        }
                        .padding(.top, 4)
                        .flyxListRow()
                    }
                }
                Section {
                    if selection.rows.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("没有匹配的规则").font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                            Button("清除筛选", action: resetFilters)
                        }.flyxListRow()
                    } else if let feed {
                        ForEach(selection.rows) { row in
                            subscriptionRow(row, feed: feed).flyxListRow()
                        }
                    } else {
                        ForEach(selection.rows) { row in
                            customRow(row, rule: custom[row.index])
                        }
                        .onMove { source, destination in
                            guard editing, selection.rows.count == custom.count else { return }
                            var ids = custom.map(\.id)
                            ids.move(fromOffsets: source, toOffset: destination)
                            store.reorderRules(ids)
                        }
                        .moveDisabled(!editing)
                    }
                } header: {
                    sectionHeader(count: selection.rows.count)
                } footer: {
                    if filter == .overridden {
                        Text("匹配类型和值相同时，编号靠前且已启用的自定义规则优先。")
                    }
                }
                .onChange(of: editing) { if editing { resetFilters() } }
                .alert("删除这条规则？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                       presenting: deleting) { rule in
                    Button("删除", role: .destructive) { store.deleteRule(rule.id) }
                    Button("取消", role: .cancel) {}
                } message: { rule in
                    Text("\(rule.type.title) · \(rule.value)")
                }
            }
        }

        @ViewBuilder private func sectionHeader(count: Int) -> some View {
            let title = editing ? "拖动调整优先级" : feed == nil ? "规则顺序" : "订阅规则"
            let label = Text("\(title)  \(count) / \(directory.rows.count)").monospacedDigit()
            if feed == nil && !editing {
                let check = Button("试匹配", systemImage: "scope") { sheet = .check }
                    .buttonStyle(.borderless)
                    .font(.subheadline.weight(.medium))
                    .fixedSize()
                    .accessibilityIdentifier("rules.check")
                ViewThatFits(in: .horizontal) {
                    HStack { label.fixedSize(); Spacer(); check }
                    HStack { label.fixedSize(); Spacer(); check.labelStyle(.titleOnly) }
                    VStack(alignment: .leading, spacing: 6) { label; check }
                }
            } else {
                label
            }
        }

        private var empty: some View {
            Section {
                if feed == nil {
                    FlyxEmpty(title: "暂无自定义规则", message: "添加域名或网段，设置代理、直连或拒绝。", icon: "arrow.triangle.branch")
                        .padding(.vertical, 5).flyxListRow()
                    Button("新增规则") { sheet = .editor(nil) }.flyxListRow().accessibilityIdentifier("rules.addEmpty")
                } else {
                    Text("此订阅没有可用规则。").font(.subheadline).foregroundStyle(FlyxTheme.textMuted).flyxListRow()
                }
            }
        }

        private func filters(_ selection: RuleDirectory.Selection) -> some View {
            let options = RuleDirectory.Filter.allCases.filter {
                $0 == .all || filter == $0 || selection.counts[$0, default: 0] > 0
            }
            return FlyxFilters(items: options, selected: filter, identifier: "rules.filter",
                               label: { "\($0.rawValue) \(selection.counts[$0, default: 0])" }) { item in
                searchFocused = false
                filter = filter == item ? .all : item
            }
        }

        private func resetFilters() {
            searchFocused = false
            search = ""
            exact = nil
            filter = .all
        }

        private func move(_ rule: CustomRule, first: Bool) {
            var ids = custom.map(\.id).filter { $0 != rule.id }
            ids.insert(rule.id, at: first ? 0 : ids.endIndex)
            store.reorderRules(ids)
        }

        private func customRow(_ row: RuleDirectory.Row, rule: CustomRule) -> some View {
            HStack(spacing: 8) {
                if editing {
                    RuleLabel(row: row)
                } else {
                    Button { sheet = .editor(rule) } label: {
                        RuleLabel(row: row).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Toggle("启用规则", isOn: Binding(get: { rule.enabled }, set: { store.toggleRule(rule.id, enabled: $0) }))
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("启用规则 \(rule.value)")
                        .accessibilityIdentifier("rules.enabled.\(rule.id)")
                }
            }
            .flyxListRow()
            .listRowBackground(rule.id == focus?.ruleID ? FlyxTheme.accent.opacity(0.14) : FlyxTheme.surface)
            .id(rule.id)
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                if row.index > 0 {
                    Button("置顶", systemImage: "arrow.up.to.line") { move(rule, first: true) }.tint(FlyxTheme.accent)
                }
                if row.index + 1 < custom.count {
                    Button("移至末尾", systemImage: "arrow.down.to.line") { move(rule, first: false) }.tint(FlyxTheme.textMuted)
                }
            }
            .swipeActions(allowsFullSwipe: false) {
                Button("删除", systemImage: "trash", role: .destructive) { deleting = rule }
                Button("编辑", systemImage: "pencil") { sheet = .editor(rule) }.tint(FlyxTheme.accent)
            }
        }

        private func subscriptionRow(_ row: RuleDirectory.Row, feed: SubscriptionFeed) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                RuleLabel(row: row)
                if feed.id == store.config.activeFeedID {
                    HStack(spacing: 22) {
                        Button(row.enabled ? "停用" : "恢复") {
                            store.setFeedRuleDisabled(row.enabled, rule: row.rule, feedID: feed.id)
                        }
                        Button(row.overriddenBy == nil ? "覆写" : "编辑覆写") {
                            if var existing = row.editableOverride {
                                existing.enabled = true
                                sheet = .editor(existing)
                            } else {
                                sheet = .override(row.rule)
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.subheadline.weight(.medium))
                }
            }
        }
    }
}

private struct RuleLabel: View {
    let row: RuleDirectory.Row

    var body: some View {
        let rule = row.rule
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    Text("#\(row.index + 1)").monospacedDigit()
                    Text(rule.type.title)
                    FlyxBadge(title: rule.action.title, tone: rule.action.tone)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text("#\(row.index + 1) · \(rule.type.title)").monospacedDigit()
                    FlyxBadge(title: rule.action.title, tone: rule.action.tone)
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(FlyxTheme.textMuted)
            Text(rule.value)
                .font(.system(.subheadline, design: .monospaced).weight(.medium))
                .foregroundStyle(row.enabled ? FlyxTheme.textPrimary : FlyxTheme.textMuted)
                .lineLimit(3).multilineTextAlignment(.leading)
            if let target = rule.target, !target.isEmpty, rule.action == .proxy {
                Label(target, systemImage: "arrow.turn.down.right")
                    .font(.caption).foregroundStyle(FlyxTheme.textMuted).lineLimit(2)
            }
            if !row.enabled {
                Label("已停用", systemImage: "pause.circle").font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
            if let index = row.overriddenBy {
                Text("自定义规则 #\(index + 1) 优先").font(.caption).foregroundStyle(FlyxTheme.amber)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

private struct RulesBatchSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var error: String?
    @State private var importing = false
    @State private var exporting = false
    @State private var document: FlyxJSONDocument?

    var body: some View {
        NavigationStack {
            FlyxPage {
                FlyxCard {
                    FlyxSectionTitle("导入规则")
                    Text("粘贴 JSON 数组，或每行一条规则，格式为 类型,值,动作。")
                        .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                    Text("domain_suffix,example.com,proxy")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(FlyxTheme.textMuted)
                    TextEditor(text: $text)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 132)
                        .flyxInputSurface()
                        .accessibilityLabel("批量规则内容")
                        .accessibilityIdentifier("rulesBatch.input")
                    HStack {
                        Button("粘贴") { text = UIPasteboard.general.string ?? "" }
                        Spacer()
                        Button("读取文件", systemImage: "folder") { importing = true }
                    }.font(.subheadline)
                    if let error { Text(error).font(.caption).foregroundStyle(FlyxTheme.bad) }
                    Button("导入规则") {
                        do {
                            let count = try store.importRules(text)
                            store.notice = AppNotice(title: "已导入规则", message: "已追加 \(count) 条自定义规则。")
                            dismiss()
                        } catch { self.error = LogStore.redact(error.localizedDescription) }
                    }
                    .buttonStyle(FlyxPrimaryButtonStyle())
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("rulesBatch.import")
                }
                FlyxCard {
                    FlyxSectionTitle("导出规则")
                    HStack {
                        Button("复制 JSON") {
                            do { UIPasteboard.general.string = try store.exportRules(); FlyxFeedback.tap() }
                            catch { self.error = LogStore.redact(error.localizedDescription) }
                        }
                        Button("保存 JSON", systemImage: "square.and.arrow.up") {
                            do {
                                document = FlyxJSONDocument(Data(try store.exportRules().utf8))
                                exporting = true
                            } catch { self.error = LogStore.redact(error.localizedDescription) }
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.config.customRules.isEmpty)
                }
            }
            .navigationTitle("批量导入与导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭", action: dismiss.callAsFunction) } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .plainText]) { result in
                do {
                    let data = try FlyxFormat.readFile(result.get(), maxBytes: 1 << 20)
                    guard let value = String(data: data, encoding: .utf8) else {
                        throw FlyxMeshError.invalid("请选择 UTF-8 编码的规则文件。")
                    }
                    text = value
                    error = nil
                } catch { self.error = LogStore.redact(error.localizedDescription) }
            }
            .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                          defaultFilename: "flyxmesh-rules") { result in
                if case let .failure(error) = result { self.error = LogStore.redact(error.localizedDescription) }
                document = nil
            }
            .accessibilityIdentifier("rulesBatch.sheet")
        }
    }
}
