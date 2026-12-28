import FlyxMeshKit
import SwiftUI

struct RuleCheckSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var input = ""
    @State private var result: RuleCheck?
    @State private var invalid = false
    @FocusState private var focused: Bool
    let edit: (CustomRule) -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .trailing)) : AnyLayout(HStackLayout())
                        layout {
                            FlyxSearch(prompt: "域名、IP 或网址", text: $input, focus: $focused)
                                .keyboardType(.URL)
                                .accessibilityIdentifier("ruleCheck.input")
                                .onSubmit(check)
                            Button("检查", action: check)
                                .buttonStyle(.borderless)
                                .font(.subheadline.weight(.semibold))
                                .fixedSize()
                                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .accessibilityIdentifier("ruleCheck.submit")
                        }
                        if invalid {
                            Text("请输入单个域名、IP 或不含账号密码的 HTTP(S) 网址。")
                                .font(.caption).foregroundStyle(FlyxTheme.bad)
                        }
                        if let result {
                            if result.host.count > 20 || typeSize.isAccessibilitySize {
                                Text(result.host).font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(FlyxTheme.textMuted)
                            }
                            summary(result)
                        }
                    }
                    .padding(.vertical, 4)
                    .flyxListRow()
                } footer: {
                    Text("只检查本机自定义规则中的域名和网段，不查询 DNS，也不访问目标。")
                }
                if let result, !result.matches.isEmpty {
                    let first = result.firstEnabled?.index
                    Section("匹配项 · \(result.matches.count)") {
                        ForEach(result.matches) { hit in
                            Button { edit(hit.rule) } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(spacing: 7) {
                                            Text("#\(hit.index + 1)  \(hit.rule.type.title)")
                                                .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                                            FlyxBadge(title: !hit.rule.enabled ? "已停用" : hit.rule.action.title,
                                                      tone: hit.rule.enabled ? hit.rule.action.tone : FlyxTheme.textMuted)
                                        }
                                        Text(hit.rule.value).font(.system(.subheadline, design: .monospaced).weight(.medium))
                                        if let target = hit.rule.target {
                                            Text("目标 · \(target)").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                                        }
                                    }
                                    .multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                    Image(systemName: "pencil").font(.body).foregroundStyle(FlyxTheme.accent)
                                }
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("编辑规则")
                            .listRowSeparatorTint(FlyxTheme.hairline)
                            .listRowBackground(first == hit.index ? FlyxTheme.accent.opacity(0.10) : FlyxTheme.surface)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(FlyxTheme.canvas)
            .navigationTitle("试匹配")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭", action: dismiss.callAsFunction) }
            }
            .onAppear { focused = true }
            .onChange(of: input) {
                invalid = false
                if result?.host != input { result = nil }
            }
            .onChange(of: store.config.customRules) { if result != nil { check() } }
        }
    }

    @ViewBuilder private func summary(_ result: RuleCheck) -> some View {
        if let first = result.firstEnabled {
            Label("首条启用规则 #\(first.index + 1) · \(first.rule.action.title)", systemImage: "scope")
                .font(.headline).foregroundStyle(first.rule.action.tone)
        } else {
            Text(result.matches.isEmpty ? "没有匹配的自定义规则" : "匹配的规则均已停用").font(.headline)
        }
        if result.local {
            Text("本地地址受局域网保护，实际连接优先直连。").font(.caption).foregroundStyle(FlyxTheme.amber)
        } else if store.config.mode != .rule {
            Text("当前为\(store.config.mode.title)模式，切换为规则模式后才按列表分流。")
                .font(.caption).foregroundStyle(FlyxTheme.amber)
        } else {
            Text(result.firstEnabled == nil ? "后续由订阅规则或兜底策略决定。" : "实际连接还受绕过列表和内核策略影响。")
                .font(.caption).foregroundStyle(FlyxTheme.textMuted)
        }
    }

    private func check() {
        do {
            let value = try RuleCheck(input, rules: store.config.customRules)
            input = value.host
            result = value
            invalid = false
            focused = false
        } catch {
            result = nil
            invalid = true
        }
    }
}
