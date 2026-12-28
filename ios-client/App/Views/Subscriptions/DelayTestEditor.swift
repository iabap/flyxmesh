import FlyxMeshKit
import SwiftUI

struct PrivateAddressField: View {
    @Binding var address: String
    @Binding var visible: Bool
    var focused: FocusState<Bool>.Binding
    let name: String
    let fieldID: String
    let revealID: String
    let submit: () -> Void

    var body: some View {
        let prompt = Text("https:// \(name)").foregroundColor(FlyxTheme.textMuted)
        HStack(spacing: 0) {
            Group {
                if visible { TextField(name, text: $address, prompt: prompt) }
                else { SecureField(name, text: $address, prompt: prompt) }
            }
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.system(.subheadline, design: .monospaced))
            .focused(focused)
            .privacySensitive()
            .accessibilityLabel(name)
            .accessibilityIdentifier(fieldID)
            .onSubmit(submit)
            .padding(.leading, 12)
            if !address.isEmpty {
                Button {
                    address = ""
                    visible = false
                } label: {
                    Image(systemName: "xmark.circle.fill").dynamicTypeSize(...DynamicTypeSize.xxLarge).frame(width: 44, height: 44)
                }
                .foregroundStyle(FlyxTheme.textMuted)
                .accessibilityLabel("清除\(name)")
                Button { visible.toggle() } label: {
                    Image(systemName: visible ? "eye.slash" : "eye").dynamicTypeSize(...DynamicTypeSize.xxLarge).frame(width: 44, height: 44)
                }
                .accessibilityLabel(visible ? "隐藏\(name)" : "显示\(name)")
                .accessibilityIdentifier(revealID)
            }
        }
        .frame(minHeight: 46)
        .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(focused.wrappedValue ? FlyxTheme.accent : .clear))
    }
}

struct DelayTestEditor: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var original: String
    @State private var selection: DelayTestPreset
    @State private var custom: String
    @State private var visible = false
    @State private var saveError: String?

    init(saved: String) {
        let preset = (try? DelayTarget(saved).preset) ?? .custom
        _original = State(initialValue: saved)
        _selection = State(initialValue: preset)
        _custom = State(initialValue: preset == .custom ? saved : "")
    }

    private var input: String {
        switch selection {
        case .gstatic: ""
        case .cloudflare: DelayTestPreset.cloudflare.url!.absoluteString
        case .custom: custom.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var body: some View {
        let target = try? DelayTarget(input)
        let stale = store.config.delayTestURL != original
        let initial = try? DelayTarget(original)
        let changed = target?.url != initial?.url || initial == nil
        let empty = selection == .custom && input.isEmpty
        let canSave = changed && !stale && target != nil && !empty
        NavigationStack {
            FlyxPage {
                FlyxCard(spacing: 11) {
                    FlyxSectionTitle("测试服务器")
                    option(.gstatic, "Google gstatic", "www.gstatic.com · 默认")
                    Divider().overlay(FlyxTheme.hairline)
                    option(.cloudflare, "Cloudflare", "cp.cloudflare.com")
                    Divider().overlay(FlyxTheme.hairline)
                    option(.custom, "自定义", nil)
                    if selection == .custom {
                        PrivateAddressField(address: $custom, visible: $visible, focused: $focused,
                                            name: "测速地址", fieldID: "subscriptions.delayURL",
                                            revealID: "subscriptions.delayReveal") { focused = false }
                        if !empty, let target {
                            Label(target.server, systemImage: target.insecure ? "exclamationmark.triangle" : "lock")
                                .font(.caption).foregroundStyle(target.insecure ? FlyxTheme.amber : FlyxTheme.textMuted)
                            if target.insecure { warning("HTTP 请求会明文传输，请优先使用 HTTPS。") }
                            if target.hasQuery { warning("地址含有查询参数。脱敏备份会省略这个地址。") }
                        } else if !empty {
                            warning("请填写不含账号和密码的公网 HTTP 或 HTTPS 地址，最长 2048 字节。")
                        }
                    }
                }
                Text("测速和故障转移需要可信的 HTTP 204 地址。更换后会清除旧的延迟结果。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                if stale {
                    warning("测速地址已变化，点「还原」载入最新设置。")
                } else if let saveError { warning(saveError) }
                let canRestore = stale || selection != (initial?.preset ?? .custom) ||
                    custom != (initial?.preset == .custom || initial == nil ? original : "")
                Button("还原", action: restore)
                    .disabled(!canRestore)
                    .foregroundStyle(canRestore ? FlyxTheme.accent : FlyxTheme.textMuted)
                    .accessibilityIdentifier("subscriptions.delayUndo")
            }
            .navigationTitle("延迟测试地址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try store.setDelayURL(input, expected: original); dismiss() }
                        catch { saveError = error.localizedDescription }
                    }
                    .disabled(!canSave)
                    .foregroundStyle(canSave ? FlyxTheme.accent : FlyxTheme.textMuted)
                    .accessibilityIdentifier("subscriptions.delaySave")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { focused = false }
                }
            }
        }
        .onChange(of: custom) { saveError = nil }
        .onChange(of: scenePhase) { if scenePhase != .active { visible = false } }
    }

    private func option(_ preset: DelayTestPreset, _ title: String, _ detail: String?) -> some View {
        let selected = preset == selection
        return Button {
            visible = false
            focused = false
            saveError = nil
            selection = preset
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(selected ? FlyxTheme.accent : FlyxTheme.textMuted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.semibold))
                    if let detail { Text(detail).font(.caption).foregroundStyle(FlyxTheme.textMuted) }
                }
                Spacer()
            }
            .frame(minHeight: FlyxTheme.touchHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("subscriptions.delay.\(preset.rawValue)")
    }

    private func warning(_ value: String) -> some View {
        Text(value).font(.caption).foregroundStyle(FlyxTheme.amber).fixedSize(horizontal: false, vertical: true)
    }

    private func restore() {
        original = store.config.delayTestURL
        selection = (try? DelayTarget(original).preset) ?? .custom
        custom = selection == .custom ? original : ""
        visible = false
        focused = false
        saveError = nil
    }
}
