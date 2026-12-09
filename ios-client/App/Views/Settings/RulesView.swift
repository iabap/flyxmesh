import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct RulesView: View {
    @Environment(AppStore.self) private var store
    @State private var section: RuleSection = .custom
    @State private var editingMode: EditMode = .inactive
    @State private var search = ""
    @State private var sheet: Sheet?
    private let focus: RouteDecision?

    init(focus: RouteDecision? = nil) {
        self.focus = focus
        _section = State(initialValue: focus?.layer == .feed ? .feed : .custom)
        _search = State(initialValue: focus?.layer == .feed ? focus?.ruleValue ?? "" : "")
    }

    private enum RuleSection: String, CaseIterable {
        case custom = "自定义规则"
        case feed = "订阅规则"
    }

    private enum Sheet: Identifiable {
        case editor(CustomRule?), override(FeedRule), batch
        var id: String {
            switch self {
            case let .editor(rule): "editor.\(rule?.id ?? "new")"
            case let .override(rule): "override.\(rule.signature)"
            case .batch: "batch"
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
        List {
            Section {
                Picker("规则来源", selection: $section) {
                    ForEach(RuleSection.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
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
                customRules
            case .feed:
                feedRules
            }
        }
        .listStyle(.insetGrouped)
        .flyxScrollBottomMargin()
        .scrollContentBackground(.hidden)
        .background(FlyxTheme.canvas)
        .environment(\.editMode, $editingMode)
        .navigationTitle("分流规则")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if section == .custom {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !store.config.customRules.isEmpty {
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
            case let .editor(rule): RuleEditorSheet(rule: rule)
            case let .override(rule):
                RuleEditorSheet(rule: CustomRule(type: rule.type, value: rule.value, action: rule.action, target: rule.target),
                                editing: false)
            case .batch: RulesBatchSheet()
            }
        }
        .onChange(of: section) { editingMode = .inactive }
        .accessibilityIdentifier("rules")
    }

    private var customRules: some View {
        Section {
            if store.config.customRules.isEmpty {
                FlyxEmpty(title: "暂无自定义规则", message: "添加域名或网段，设置代理、直连或拒绝。", icon: "arrow.triangle.branch")
                    .padding(.vertical, 5)
                    .flyxListRow()
                Button("新增规则") { sheet = .editor(nil) }
                    .flyxListRow()
                    .accessibilityIdentifier("rules.addEmpty")
            }
            ForEach(store.config.customRules) { rule in
                HStack(spacing: 8) {
                    Button { sheet = .editor(rule) } label: {
                        RuleLabel(type: rule.type, value: rule.value, action: rule.action, target: rule.target)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(editingMode.isEditing)
                    Toggle("启用规则", isOn: Binding(get: {
                        store.config.customRules.first(where: { $0.id == rule.id })?.enabled ?? rule.enabled
                    }, set: { store.toggleRule(rule.id, enabled: $0) }))
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("启用规则 \(rule.value)")
                    .accessibilityIdentifier("rules.enabled.\(rule.id)")
                }
                .flyxListRow()
                .listRowBackground(rule.id == focus?.ruleID ? FlyxTheme.accent.opacity(0.14) : FlyxTheme.surface)
                .id(rule.id)
                .swipeActions(allowsFullSwipe: false) {
                    Button("删除", systemImage: "trash", role: .destructive) { store.deleteRule(rule.id) }
                    Button("编辑", systemImage: "pencil") { sheet = .editor(rule) }.tint(FlyxTheme.accent)
                }
            }
            .onMove { source, destination in
                var ids = store.config.customRules.map(\.id)
                ids.move(fromOffsets: source, toOffset: destination)
                store.reorderRules(ids)
            }
        } header: {
            Text("按列表顺序匹配")
        }
    }

    @ViewBuilder private var feedRules: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let disabled = store.config.disabledFeedRuleSignatures
        let overrides = store.config.customRules.filter(\.enabled).reduce(into: [String: CustomRule]()) { rules, rule in
            let signature = FeedRule.signature(type: rule.type, value: rule.value)
            if rules[signature] == nil { rules[signature] = rule }
        }
        Section {
            FlyxSearch(prompt: "搜索订阅规则", text: $search)
                .flyxListRow()
                .accessibilityIdentifier("rules.feedSearch")
        }
        let groups = store.config.feeds.compactMap { feed -> (SubscriptionFeed, [FeedRule])? in
            if let focus, focus.layer == .feed, query == focus.ruleValue {
                guard feed.id == focus.feedID else { return nil }
                let matches = feed.rules.filter {
                    $0.type == focus.ruleType && $0.value == focus.ruleValue
                }
                return matches.isEmpty ? nil : (feed, matches)
            }
            let rules = feed.rules.filter {
                query.isEmpty || $0.value.localizedCaseInsensitiveContains(query) ||
                    $0.type.title.localizedCaseInsensitiveContains(query) ||
                    $0.target?.localizedCaseInsensitiveContains(query) == true
            }
            return rules.isEmpty ? nil : (feed, rules)
        }
        if groups.isEmpty {
            Section {
                Text(query.isEmpty ? "订阅中没有可用规则。" : "没有匹配的订阅规则。")
                    .font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                    .flyxListRow()
            }
        }
        ForEach(groups, id: \.0.id) { feed, rules in
            Section(feed.name) {
                ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in
                    feedRuleRow(rule, disabled: disabled.contains(rule.signature), override: overrides[rule.signature])
                        .flyxListRow()
                }
            }
        }
    }

    private func feedRuleRow(_ rule: FeedRule, disabled: Bool, override: CustomRule?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            RuleLabel(type: rule.type, value: rule.value, action: rule.action, target: rule.target)
            if disabled { Text("已停用").foregroundStyle(FlyxTheme.textMuted).font(.caption) }
            if override != nil { Text("已被自定义规则覆写").foregroundStyle(FlyxTheme.accent).font(.caption) }
            HStack(spacing: 16) {
                Button(disabled ? "恢复" : "停用") { store.setFeedRuleDisabled(!disabled, rule: rule) }
                Button("覆写") { sheet = override.map { .editor($0) } ?? .override(rule) }
            }
            .buttonStyle(.borderless)
            .font(.subheadline.weight(.medium))
        }
        .padding(.vertical, 3)
    }
}

private struct RuleLabel: View {
    let type: RuleType
    let value: String
    let action: RuleAction
    var target: String?

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(value).font(.system(.subheadline, design: .monospaced)).lineLimit(2)
                Text([type.title, target].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(FlyxTheme.textMuted).lineLimit(1)
            }
            Spacer(minLength: 4)
            FlyxBadge(title: action.title, tone: action.tone)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct RuleEditorSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var rule: CustomRule
    @State private var error: String?
    private let editing: Bool

    init(rule: CustomRule?, editing: Bool? = nil) {
        self.editing = editing ?? (rule != nil)
        _rule = State(initialValue: rule ?? CustomRule(type: .domainSuffix, value: "", action: .proxy))
    }

    private var targets: [String] {
        let groups = store.config.activeFeed.map { store.config.groups(for: store.config.engine, feed: $0).map(\.name) } ?? []
        var seen = Set<String>()
        return (groups + store.config.activeProfiles.map(\.name)).filter { seen.insert($0).inserted }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("匹配类型", selection: $rule.type) {
                        ForEach(RuleType.allCases.filter { $0 != .processName || rule.type == .processName }, id: \.self) {
                            Text($0.title).tag($0)
                        }
                    }
                    .flyxListRow()
                    TextField(rule.type == .ipCIDR ? "203.0.113.0/24" : "example.com", text: $rule.value)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .font(.system(.subheadline, design: .monospaced))
                        .flyxListRow()
                        .accessibilityLabel("匹配值")
                        .accessibilityIdentifier("ruleEditor.value")
                    Picker("处理方式", selection: $rule.action) {
                        ForEach(RuleAction.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.flyxListRow()
                    if rule.action == .proxy {
                        Picker("目标策略组/出口", selection: $rule.target) {
                            Text("默认主代理").tag(nil as String?)
                            if let target = rule.target, !targets.contains(target) {
                                Text("\(target)（当前不可用）").tag(Optional(target))
                            }
                            ForEach(targets, id: \.self) { Text($0).tag(Optional($0)) }
                        }
                        .flyxListRow()
                        .accessibilityIdentifier("ruleEditor.target")
                    }
                    Toggle("启用", isOn: $rule.enabled).flyxListRow()
                } footer: {
                    if rule.action == .proxy, store.config.engine == .https {
                        Text("HTTPS 模式仅支持选择兼容的 HTTPS 出口。策略组或不可用出口将使用默认主代理。")
                    }
                    if let error { Text(error).foregroundStyle(FlyxTheme.bad) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(FlyxTheme.canvas)
            .navigationTitle(editing ? "编辑规则" : "新增规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try store.saveRule(rule); FlyxFeedback.completed(); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                    .fontWeight(.semibold)
                    .disabled(rule.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("ruleEditor.save")
                }
            }
            .accessibilityIdentifier("ruleEditor.sheet")
        }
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
