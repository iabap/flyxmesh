import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct OfflineImportSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var text = ""
    @State private var format: SubscriptionFormat?
    @State private var importing = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            FlyxPage {
                FlyxCard {
                    HStack {
                        FlyxSectionTitle("订阅内容")
                        Spacer()
                        FormatPicker(value: $format).labelsHidden().pickerStyle(.menu)
                    }
                    TextField("名称（选填）", text: $name)
                        .flyxInputSurface()
                        .accessibilityIdentifier("offlineImport.name")
                    TextEditor(text: $text)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 170)
                        .flyxInputSurface()
                        .accessibilityLabel("订阅内容")
                        .accessibilityIdentifier("offlineImport.body")
                    HStack {
                        Button("从剪贴板粘贴") { text = UIPasteboard.general.string ?? "" }
                        Spacer()
                        Button("从文件读取", systemImage: "folder") { importing = true }
                            .accessibilityIdentifier("offlineImport.file")
                    }
                    .font(.subheadline)
                    if let error {
                        Text(error).font(.footnote).foregroundStyle(FlyxTheme.bad)
                    }
                    Button("导入订阅") { apply(Data(text.utf8)) }
                        .buttonStyle(FlyxPrimaryButtonStyle())
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("offlineImport.submit")
                }
            }
            .navigationTitle("离线导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                do {
                    let bytes = try FlyxFormat.readFile(result.get())
                    guard let decoded = String(data: bytes, encoding: .utf8) else {
                        throw FlyxMeshError.invalid("请选择 UTF-8 编码的订阅文件。")
                    }
                    text = decoded
                    error = nil
                } catch { self.error = LogStore.redact(error.localizedDescription) }
            }
            .accessibilityIdentifier("offlineImport.sheet")
        }
    }

    private func apply(_ data: Data) {
        do {
            try store.importOffline(data, format: format, name: name)
            dismiss()
        } catch { self.error = LogStore.redact(error.localizedDescription) }
    }
}
