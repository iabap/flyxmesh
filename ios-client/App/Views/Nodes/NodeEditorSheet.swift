import FlyxMeshKit
import SwiftUI
import UIKit

struct NodeEditorSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var node: ProxyProfile
    @State private var port: String
    @State private var error: String?
    private let editing: Bool

    init(node: ProxyProfile?) {
        editing = node != nil
        _node = State(initialValue: node ?? ProxyProfile(host: "", port: 443))
        _port = State(initialValue: String(node?.port ?? 443))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("节点") {
                    TextField("名称（选填）", text: $node.name).flyxListRow()
                    TextField("主机名或 IP 地址", text: $node.host)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .flyxListRow()
                        .accessibilityIdentifier("nodeEditor.host")
                    TextField("端口", text: $port)
                        .keyboardType(.numberPad)
                        .monospacedDigit()
                        .flyxListRow()
                        .accessibilityIdentifier("nodeEditor.port")
                }
                Section("认证") {
                    TextField("用户名", text: $node.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .flyxListRow()
                    SecureField("密码", text: $node.password)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .flyxListRow()
                }
                Section {
                    TextField("TLS SNI（选填）", text: $node.sni)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .flyxListRow()
                    TextField("上游 IP（选填）", text: $node.upstreamIP)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .flyxListRow()
                    Toggle("允许不安全 TLS", isOn: $node.insecure).flyxListRow()
                } header: {
                    Text("高级设置")
                } footer: {
                    if node.insecure { Text("允许不安全 TLS 会跳过服务端证书校验。") }
                }
                if let error { Text(error).font(.footnote).foregroundStyle(FlyxTheme.bad).flyxListRow() }
            }
            .scrollContentBackground(.hidden)
            .background(FlyxTheme.canvas)
            .navigationTitle(editing ? "编辑 HTTPS 节点" : "新增 HTTPS 节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).fontWeight(.semibold)
                        .disabled(node.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("nodeEditor.save")
                }
            }
            .accessibilityIdentifier("nodeEditor.sheet")
        }
    }

    private func save() {
        guard let value = Int(port), (1...65535).contains(value) else {
            error = "端口须在 1–65535 之间。"
            return
        }
        node.port = value
        do {
            try store.saveManualNode(node)
            FlyxFeedback.completed()
            dismiss()
        } catch {
            self.error = "请检查主机名、端口、SNI 和上游 IP。若设置认证，须同时填写用户名和密码。"
        }
    }
}

struct ShareImportSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            FlyxPage {
                FlyxCard {
                    HStack {
                        FlyxSectionTitle("分享链接")
                        Spacer()
                        Button("粘贴") { input = UIPasteboard.general.string ?? "" }
                    }
                    Text("可粘贴多条链接，每行一条。").font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                    TextEditor(text: $input)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 142)
                        .flyxInputSurface()
                        .accessibilityLabel("分享链接")
                        .accessibilityIdentifier("shareImport.input")
                    if let error { Text(error).font(.footnote).foregroundStyle(FlyxTheme.bad) }
                    Button("导入节点", action: importLinks)
                        .buttonStyle(FlyxPrimaryButtonStyle())
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("shareImport.submit")
                }
            }
            .navigationTitle("粘贴分享链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) } }
            .accessibilityIdentifier("shareImport.sheet")
        }
    }

    private func importLinks() {
        do {
            try store.importShare(input)
            FlyxFeedback.completed()
            dismiss()
        } catch {
            self.error = "未找到支持的分享链接。请检查协议和链接格式。"
        }
    }
}
