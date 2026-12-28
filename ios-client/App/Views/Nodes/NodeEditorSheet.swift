import FlyxMeshKit
import SwiftUI
import UIKit

struct NodeEditorSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focus: NodeDraft.Field?
    @State private var draft: NodeDraft
    @State private var touched: Set<NodeDraft.Field> = []
    @State private var attempts = 0
    @State private var showPassword = false
    @State private var saveError: String?
    @State private var prompt: Prompt?
    private enum Prompt: String, Identifiable {
        case discard, reload
        var id: String { rawValue }
    }

    init(node: ProxyProfile?) {
        _draft = State(initialValue: NodeDraft(node))
    }

    private var subscription: Bool { !(draft.original?.feed.isEmpty ?? true) }
    private var title: String {
        if subscription { return "另存为手动节点" }
        return draft.original == nil ? "新增 HTTPS 节点" : "编辑 HTTPS 节点"
    }

    var body: some View {
        let stale = !draft.isCurrent(in: store.config)
        let issues = draft.issues
        NavigationStack {
            ScrollViewReader { reader in
                fields(issues)
                    .onChange(of: attempts) {
                        guard attempts > 0, let first = NodeDraft.Field.allCases.first(where: { issues[$0] != nil }) else { return }
                        // A Form only creates on-screen cells. Reveal the invalid
                        // row first so its field can receive keyboard focus.
                        reader.scrollTo(first, anchor: .center)
                        Task { @MainActor in
                            await Task.yield()
                            focus = first
                        }
                    }
                    .onChange(of: focus) { _, next in
                        if verticalSize == .compact, let next { reader.scrollTo(next, anchor: .center) }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { _ in
                        // On rotation the keyboard can change height without a
                        // second didShow. Reveal the entire row, including errors.
                        if let focus, verticalSize == .compact || (attempts > 0 && issues[focus] != nil) {
                            reader.scrollTo(focus, anchor: .center)
                        }
                    }
            }
            .safeAreaInset(edge: .top) {
                if stale { conflict }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        showPassword = false
                        if draft.dirty { prompt = .discard } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(draft.saveCopy ? "另存" : "保存", action: save).fontWeight(.semibold)
                        .disabled(stale || (draft.original != nil && !draft.dirty && !draft.saveCopy))
                        .accessibilityIdentifier("nodeEditor.save")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    if focus == .port {
                        Spacer()
                        Button("完成") { focus = nil }
                    }
                }
            }
            .interactiveDismissDisabled(draft.dirty)
            .onChange(of: scenePhase) { if scenePhase != .active { showPassword = false } }
            .onChange(of: focus) { old, _ in if let old { touched.insert(old) } }
            .onChange(of: draft.node.password) { if draft.node.password.isEmpty { showPassword = false } }
            .onChange(of: stale) { if stale { showPassword = false } }
            .alert(item: $prompt) { action in
                Alert(title: Text(action == .reload ? "重新加载节点？" : "放弃未保存的修改？"),
                      message: Text(action == .reload ? "将用最新保存的配置替换当前草稿。" : "关闭后将丢失本次填写的内容。"),
                      primaryButton: .destructive(Text(action == .reload ? "重新加载" : "放弃修改")) {
                          if action == .reload { reload() } else { dismiss() }
                      }, secondaryButton: .cancel(Text("继续编辑")))
            }
            .alert("节点未保存", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(saveError ?? "") }
            .accessibilityIdentifier("nodeEditor.sheet")
        }
    }

    private func fields(_ issues: [NodeDraft.Field: String]) -> some View {
        Form {
            Section("服务器") {
                fieldLayout {
                    caption("名称")
                    TextField("留空时使用服务器地址", text: $draft.node.name)
                        .accessibilityLabel("名称")
                        .accessibilityIdentifier("nodeEditor.name")
                }
                .flyxListRow()
                field(.host, "服务器地址", "主机名或 IP 地址", $draft.node.host, issues, keyboard: .URL)
                field(.port, "端口", "1–65535", $draft.port, issues, keyboard: .numberPad)
            }
            Section("代理认证 · 按需填写") {
                field(.username, "用户名", "用户名", $draft.node.username, issues)
                field(.password, "密码", "密码", $draft.node.password, issues)
            }
            Section {
                field(.sni, "服务端名称 (SNI)", "默认使用服务器地址", $draft.node.sni, issues, keyboard: .URL)
                field(.upstreamIP, "固定 IP", "仅覆盖连接地址", $draft.node.upstreamIP, issues, keyboard: .asciiCapable)
                Toggle("跳过 TLS 证书验证", isOn: $draft.node.insecure).flyxListRow()
            } header: {
                Text("TLS 与固定地址")
            } footer: {
                if draft.node.insecure {
                    Text("第三方可能冒充服务器获取代理凭据。建议使用受信任的证书。")
                        .foregroundStyle(FlyxTheme.amber)
                }
            }
            if subscription {
                Section {
                    Label("保留 HTTPS 节点设置，原订阅和当前线路保持不变。", systemImage: "doc.on.doc")
                        .font(.subheadline).foregroundStyle(FlyxTheme.textMuted).flyxListRow()
                }
            } else if let original = draft.original, NodeDraft.canCopy(original) {
                Section {
                    Toggle("保存为手动副本", isOn: $draft.saveCopy).flyxListRow()
                        .accessibilityIdentifier("nodeEditor.copy")
                } footer: {
                    if draft.saveCopy { Text("原节点保持不变，副本会添加到手动节点列表。") }
                }
            } else if draft.original == nil && store.config.activeFeedID != nil {
                Section {
                    Text("将保存到手动节点，当前订阅保持不变。")
                        .font(.subheadline).foregroundStyle(FlyxTheme.textMuted).flyxListRow()
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollContentBackground(.hidden)
        .background(FlyxTheme.canvas)
    }

    private var inline: Bool { verticalSize == .compact && typeSize < .xxLarge }

    private var fieldLayout: AnyLayout {
        inline ? AnyLayout(HStackLayout(alignment: .center, spacing: 12))
               : AnyLayout(VStackLayout(alignment: .leading, spacing: 5))
    }

    private func caption(_ title: String) -> some View {
        Text(title).font(.caption.weight(.medium)).foregroundStyle(FlyxTheme.textMuted)
            .frame(width: inline ? 136 : nil, alignment: .leading).accessibilityHidden(true)
    }

    private func field(_ key: NodeDraft.Field, _ title: String, _ placeholder: String, _ value: Binding<String>,
                       _ issues: [NodeDraft.Field: String], keyboard: UIKeyboardType = .default) -> some View {
        let message = (attempts > 0 || touched.contains(key)) ? issues[key] : nil
        return VStack(alignment: .leading, spacing: 5) {
            fieldLayout {
                caption(title)
                HStack(spacing: 8) {
                    Group {
                        if key == .password && !showPassword {
                            SecureField(placeholder, text: value)
                        } else {
                            TextField(placeholder, text: value)
                        }
                    }
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .keyboardType(keyboard)
                    .focused($focus, equals: key)
                    .accessibilityLabel(title)
                    .accessibilityHint(message ?? "")
                    .accessibilityIdentifier("nodeEditor." + key.rawValue)
                    if key == .password && !value.wrappedValue.isEmpty {
                        Button {
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                                .frame(minWidth: FlyxTheme.touchHeight, minHeight: FlyxTheme.touchHeight)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(showPassword ? "隐藏密码" : "显示密码")
                    }
                }
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(FlyxTheme.bad)
                    .padding(.leading, inline ? 148 : 0)
            }
        }
        .flyxListRow()
        .id(key)
    }

    private var latest: ProxyProfile? {
        store.config.profiles.first { $0.id == draft.original?.id && $0.feed == draft.original?.feed && $0.protocolName == "https" }
    }

    private var conflict: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(latest == nil ? "节点已移除。草稿仍在这里，无法写回原节点。" : "节点已更新。加载最新内容会替换当前草稿。")
                .font(.subheadline).foregroundStyle(FlyxTheme.amber)
            if latest != nil {
                Button("加载最新内容") {
                    showPassword = false
                    if draft.dirty { prompt = .reload } else { reload() }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, FlyxTheme.pageGutter).padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private func reload() {
        guard let latest else { return }
        focus = nil
        draft = NodeDraft(latest)
        attempts = 0
        touched = []
    }

    private func save() {
        if !draft.issues.isEmpty {
            attempts += 1
            return
        }
        showPassword = false
        do {
            try store.saveManualNode(draft)
            FlyxFeedback.completed()
            dismiss()
        } catch let FlyxMeshError.invalid(message) {
            saveError = message
        } catch {
            saveError = "保存失败，请检查当前配置和存储空间后重试。"
        }
    }
}
