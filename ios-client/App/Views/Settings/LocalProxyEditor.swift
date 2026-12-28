import FlyxMeshKit
import SwiftUI

struct LocalProxyEditor: View {
    private enum Field: Hashable { case http, socks, bypass }

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focus: Field?
    @State private var original: ProxySettings
    @State private var draft: LocalProxyDraft
    @State private var saveError: String?

    init(settings: ProxySettings) {
        _original = State(initialValue: settings)
        _draft = State(initialValue: LocalProxyDraft(settings: settings))
    }

    private var baseline: LocalProxyDraft { LocalProxyDraft(settings: original) }
    private var running: Bool { store.tunnel.runtimeExists }
    private var stale: Bool { original != store.config.settings }

    var body: some View {
        let validated = Result { try draft.applying(to: original, running: running) }
        let portValidation = Result { try draft.validatingPorts(in: original, running: running) }
        let target = try? validated.get()
        let canSave = !stale && target != nil && target != original
        NavigationStack {
            FlyxPage {
                FlyxCard(spacing: 12) {
                    FlyxSectionTitle("监听端口")
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 13)) :
                        AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        port("HTTP", text: $draft.http, field: .http)
                        port("SOCKS5", text: $draft.socks, field: .socks)
                    }
                    if case .failure(let error) = portValidation { issue(error.localizedDescription) }
                    if running {
                        Label("断开连接后可修改端口。", systemImage: "lock")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    } else {
                        Text("SOCKS5 端口仅供 Xray 使用。端口被占用时，请以运行详情显示的地址为准。")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                        Button("恢复默认端口") {
                            draft.http = "7890"
                            draft.socks = "7891"
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(draft.http == "7890" && draft.socks == "7891" ? FlyxTheme.textMuted : FlyxTheme.accent)
                        .disabled(draft.http == "7890" && draft.socks == "7891")
                        .frame(minHeight: FlyxTheme.touchHeight, alignment: .leading)
                        .accessibilityIdentifier("more.resetPorts")
                    }
                }
                FlyxCard(spacing: 10) {
                    HStack {
                        FlyxSectionTitle("绕过列表")
                        Spacer()
                        Button("清空") { draft.bypass = "" }
                            .disabled(draft.bypass.isEmpty)
                            .foregroundStyle(draft.bypass.isEmpty ? FlyxTheme.textMuted : FlyxTheme.accent)
                            .font(.subheadline.weight(.medium))
                    }
                    TextField("每行一项，例如 *.example.com", text: $draft.bypass, axis: .vertical)
                        .focused($focus, equals: .bypass)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .lineLimit(3...7)
                        .flyxInputSurface()
                        .accessibilityLabel("代理绕过列表")
                        .accessibilityIdentifier("more.bypass")
                    if let target {
                        let count = target.proxyBypass.split(separator: ";").count
                        Text(count > 0 ? "去重后 \(count) 项。匹配的地址优先直连。" : "支持域名、IP 和网段。局域网保护始终开启。")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    } else if case .success = portValidation, case .failure(let error) = validated {
                        issue(error.localizedDescription)
                    }
                }
                if stale {
                    issue("本地代理设置已变化，请重新打开。")
                } else if let saveError {
                    issue(saveError)
                }
                Button("还原本次编辑") {
                    draft = baseline
                    saveError = nil
                    focus = nil
                }
                .font(.subheadline.weight(.medium))
                .disabled(draft == baseline)
                .foregroundStyle(draft == baseline ? FlyxTheme.textMuted : FlyxTheme.accent)
                .accessibilityIdentifier("more.undoProxy")
            }
            .navigationTitle("本地代理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save)
                        .foregroundStyle(canSave ? FlyxTheme.accent : FlyxTheme.textMuted)
                        .disabled(!canSave)
                        .accessibilityIdentifier("more.savePort")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Button("还原") {
                        switch focus {
                        case .http: draft.http = baseline.http
                        case .socks: draft.socks = baseline.socks
                        case .bypass: draft.bypass = baseline.bypass
                        case nil: break
                        }
                    }
                    Spacer()
                    Button("完成") { focus = nil }
                }
            }
            .onChange(of: draft) { saveError = nil }
        }
        .interactiveDismissDisabled(draft != baseline)
    }

    private func port(_ name: String, text: Binding<String>, field: Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.caption.weight(.medium)).foregroundStyle(FlyxTheme.textMuted)
            TextField(name, text: text)
                .focused($focus, equals: field)
                .keyboardType(.numberPad)
                .font(.system(.body, design: .monospaced))
                .monospacedDigit()
                .flyxInputSurface()
                .disabled(running)
                .accessibilityLabel("\(name) 端口")
                .accessibilityIdentifier(field == .http ? "more.port" : "more.socksPort")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func issue(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.subheadline).foregroundStyle(FlyxTheme.bad)
    }

    private func save() {
        do {
            try store.setLocalProxy(draft, expected: original)
            FlyxFeedback.completed()
            dismiss()
        } catch {
            saveError = error.localizedDescription
            FlyxFeedback.completed(false)
        }
    }
}
