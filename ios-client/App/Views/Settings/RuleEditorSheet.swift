import FlyxMeshKit
import SwiftUI

struct RuleEditorSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var rule: CustomRule
    @State private var error: String?
    @State private var pin = false
    @State private var directory: RuleTargetDirectory?
    private let editing: Bool
    private let placement: RulePlacement

    init(rule: CustomRule?, rules: [CustomRule], editing: Bool? = nil) {
        self.editing = editing ?? (rule != nil)
        placement = RulePlacement(rules: rules, editingID: self.editing ? rule?.id : nil)
        _rule = State(initialValue: rule ?? CustomRule(type: .domainSuffix, value: "", action: .proxy))
    }

    private struct TargetRequest: Equatable {
        let config: AppConfig
        let favorites: Set<String>
    }

    private var targetField: some View {
        NavigationLink {
            if let directory {
                RuleTargetPicker(directory: directory, selected: $rule.target)
            } else {
                ProgressView("正在读取出口…")
            }
        } label: {
            LabeledContent("代理出口") {
                VStack(alignment: .trailing, spacing: 4) {
                    if let name = rule.target {
                        FlyxRouteLabel(name: name).lineLimit(2).multilineTextAlignment(.trailing)
                        if let directory, !directory.contains(name) {
                            Text("当前不可用").font(.caption).foregroundStyle(FlyxTheme.amber)
                        }
                    } else { Text("默认主代理") }
                }
                .foregroundStyle(FlyxTheme.textMuted)
            }
        }
        .flyxListRow()
        .accessibilityIdentifier("ruleEditor.target")
    }

    @ViewBuilder private var priority: some View {
        let other = placement.equivalent(type: rule.type, value: rule.value)
        if let index = placement.index, index > 0 || other != nil {
            Section {
                if index > 0 {
                    Toggle("置于首位", isOn: $pin).flyxListRow()
                        .accessibilityIdentifier("ruleEditor.pin")
                }
                if let other {
                    let message = !rule.enabled ? "当前规则已停用，已有相同条件的规则 #\(other + 1)。" :
                        !pin && other < index ? "相同条件的规则 #\(other + 1) 会优先匹配。" :
                        "保存后，这条规则会优先于现有的 #\(other + 1)。"
                    Label(message, systemImage: "arrow.up.arrow.down")
                        .font(.subheadline)
                        .foregroundStyle(FlyxTheme.amber)
                        .flyxListRow()
                        .accessibilityIdentifier("ruleEditor.duplicate")
                }
            } header: {
                Text("保存位置 · #\(pin ? 1 : index + 1)")
            }
        }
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
                        targetField
                    }
                    Toggle("启用", isOn: $rule.enabled).flyxListRow()
                } footer: {
                    if rule.action == .proxy {
                        if let name = rule.target, let directory, !directory.contains(name) {
                            Text("保留原目标名称。当前来源或内核找不到该目标时会使用默认主代理。")
                        } else if store.config.engine == .https {
                            Text("仅显示当前来源兼容的 HTTPS 出口。")
                        }
                    }
                }
                priority
                if let error {
                    Section { Text(error).foregroundStyle(FlyxTheme.bad).flyxListRow() }
                }
            }
            .onChange(of: rule) { error = nil }
            .scrollDismissesKeyboard(.interactively)
            .scrollContentBackground(.hidden)
            .background(FlyxTheme.canvas)
            .navigationTitle(editing ? "编辑规则" : "新增规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try store.saveRule(rule, editing: editing, pin: pin); FlyxFeedback.completed(); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                    .fontWeight(.semibold)
                    .disabled(placement.index == nil || rule.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("ruleEditor.save")
                }
            }
            .accessibilityIdentifier("ruleEditor.sheet")
        }
        .task(id: TargetRequest(config: store.config, favorites: store.favoriteKeys)) {
            directory = nil
            let config = store.config
            let keys = store.favoriteKeys
            let result = await Task.detached(priority: .userInitiated) {
                RuleTargetDirectory(config: config, favoriteKeys: keys)
            }.value
            if !Task.isCancelled { directory = result }
        }
    }
}
