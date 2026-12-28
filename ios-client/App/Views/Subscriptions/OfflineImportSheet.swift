import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LocalImportReceipt: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let receipt = store.importReceipt {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(FlyxTheme.good)
                VStack(alignment: .leading, spacing: 3) {
                    Text(receipt.title).font(.subheadline.weight(.semibold))
                    Text(receipt.message).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                Button { store.importReceipt = nil } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .foregroundStyle(FlyxTheme.textMuted)
                .accessibilityLabel("关闭导入提示")
            }
            .padding(.leading, 14).padding(.vertical, 7)
            .background(FlyxTheme.good.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, FlyxTheme.pageGutter).padding(.vertical, 5)
            .background(FlyxTheme.canvas)
            .task(id: receipt.id) {
                if UIAccessibility.isVoiceOverRunning {
                    UIAccessibility.post(notification: .announcement, argument: "\(receipt.title)。\(receipt.message)")
                    return
                }
                try? await Task.sleep(for: .seconds(typeSize.isAccessibilitySize ? 10 : 5))
                guard !Task.isCancelled, store.importReceipt?.id == receipt.id else { return }
                store.importReceipt = nil
            }
        }
    }
}

struct LocalImportSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var name = ""
    @State private var text: String
    @State private var format: SubscriptionFormat?
    @State private var importing = false
    @State private var editing = false
    @State private var activate = false
    @State private var error: String?
    @State private var plan: LocalImportPlan?
    @State private var checking = false
    @State private var saving = false
    @State private var started = false
    @State private var job: Task<Void, Never>?
    @FocusState private var writing: Bool
    let offline: Bool

    init(offline: Bool, input: String = "") {
        self.offline = offline
        _text = State(initialValue: input)
    }

    private var prefix: String { offline ? "offlineImport" : "shareImport" }
    private var title: String { offline ? "离线导入" : "粘贴分享链接" }
    private var hasText: Bool { !text.isEmpty }
    private var canEdit: Bool { text.utf8.count <= 96 * 1024 }

    var body: some View {
        NavigationStack {
            FlyxPage {
                if let plan {
                    preview(plan)
                } else {
                    document
                }
            }
            .id(plan == nil)
            .navigationTitle(plan == nil ? title : "导入预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: dismiss.callAsFunction).disabled(saving)
                }
                if plan != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("返回编辑") { plan = nil; error = nil }.disabled(saving)
                    }
                }
            }
            .interactiveDismissDisabled(saving)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                switch result {
                case .success(let url): inspect(file: url)
                case .failure(let failure):
                    if (failure as? CocoaError)?.code != .userCancelled { error = "无法读取文件，请重新选择。" }
                }
            }
            .onAppear {
                if !started && hasText { inspect() }
                started = true
            }
            .onChange(of: phase) { if phase != .active { conceal() } }
            .onDisappear { job?.cancel() }
            .accessibilityIdentifier(prefix + ".sheet")
        }
    }

    private var document: some View {
        FlyxCard(spacing: 13) {
            HStack {
                FlyxSectionTitle(offline ? "订阅内容" : "分享链接")
                Spacer(minLength: 4)
                if offline { FormatPicker(value: $format).labelsHidden().pickerStyle(.menu) }
            }
            if offline {
                TextField("名称（选填）", text: $name)
                    .autocorrectionDisabled()
                    .flyxInputSurface()
                    .accessibilityIdentifier("offlineImport.name")
            }
            if editing {
                TextEditor(text: $text)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($writing)
                    .scrollContentBackground(.hidden)
                    .frame(height: 144)
                    .flyxInputSurface()
                    .privacySensitive()
                    .accessibilityLabel(offline ? "订阅内容" : "分享链接")
                    .accessibilityIdentifier(prefix + ".input")
            } else {
                VStack(spacing: 9) {
                    Image(systemName: hasText ? "lock.doc" : offline ? "doc.badge.plus" : "link")
                        .font(.system(size: 25, weight: .medium))
                        .foregroundStyle(FlyxTheme.accent)
                    Text(hasText ? "内容已隐藏" : offline ? "粘贴内容或选择文件" : "从剪贴板导入")
                        .font(.headline)
                    Text(hasText ? "已读取 \(bytes) · 仅在本机解析" :
                            offline ? "支持 FLYX、Clash、sing-box 和分享链接" : "可粘贴 Base64 或多条链接，每行一条")
                        .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(16)
                .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityElement(children: .combine)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) { inputActions }
                VStack(alignment: .leading, spacing: 4) { inputActions }
            }
            .font(.subheadline.weight(.medium))
            if hasText {
                Button(action: { inspect() }) {
                    Label(checking ? "正在读取…" : "预览导入", systemImage: "doc.text.magnifyingglass")
                }
                .buttonStyle(FlyxPrimaryButtonStyle())
                .accessibilityIdentifier(prefix + ".preview")
            } else {
                Button(action: paste) { Label("从剪贴板粘贴", systemImage: "doc.on.clipboard") }
                    .buttonStyle(FlyxPrimaryButtonStyle())
                    .accessibilityIdentifier(prefix + ".paste")
            }
            if checking { ProgressView().frame(maxWidth: .infinity) }
            if let error { note(error, warning: true) }
            note("仅在本机解析，确认前不会写入配置。")
        }
        .disabled(checking)
    }

    @ViewBuilder private var inputActions: some View {
        if offline {
            Button { importing = true } label: { Label("选择文件", systemImage: "folder") }
                .accessibilityIdentifier("offlineImport.file")
                .frame(minHeight: 40)
        }
        if editing || canEdit {
            Button {
                if editing { conceal() } else { editing = true; writing = true }
            } label: {
                Label(editing ? "隐藏" : hasText ? "查看原文" : "手动输入", systemImage: editing ? "eye.slash" : hasText ? "eye" : "pencil")
            }
            .frame(minHeight: 40)
        }
        if hasText {
            Button("清空") { text = ""; error = nil; conceal() }.foregroundStyle(FlyxTheme.textMuted)
                .frame(minHeight: 40)
        }
    }

    private var bytes: String { ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count), countStyle: .file) }

    @ViewBuilder private func preview(_ result: LocalImportPlan) -> some View {
        let stale = !result.isCurrent(in: store.config)
        let skipped = result.repeated + result.existing + result.invalid + result.subscriptionLinks
        let headline = result.alreadyImported ? "这份配置已导入" : result.canSave ? "可导入" : "没有新节点"
        FlyxCard(spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                FlyxSectionTitle(headline)
                Spacer(minLength: 4)
                if !textSize.isAccessibilitySize {
                    FlyxBadge(title: result.format?.title ?? "手动节点", tone: FlyxTheme.accent)
                }
            }
            if let feed = result.subscription?.feed {
                Text(feed.name).font(.headline).lineLimit(3).privacySensitive()
            }
            if !result.alreadyImported {
                if textSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 12) { metrics(result, skipped: skipped) }
                } else {
                    HStack(spacing: 8) { metrics(result, skipped: skipped) }
                }
                if !result.protocols.isEmpty {
                    Text(result.protocols).font(.footnote.weight(.medium)).foregroundStyle(FlyxTheme.textMuted)
                }
                if result.existing + result.repeated + result.invalid > 0 {
                    Divider()
                    if result.existing > 0 { count("已有节点", result.existing) }
                    if result.repeated > 0 { count("内容中重复", result.repeated) }
                    if result.invalid > 0 { count("无法识别", result.invalid) }
                }
            }
            if result.alreadyImported { note("已保留原订阅和当前选择，无需重复保存。") }
            if result.renamed && !result.alreadyImported { note("同名订阅已存在，已为这份配置添加序号。") }
            if result.subscriptionLinks > 0 {
                note("\(result.subscriptionLinks) 条链接像是订阅地址，请到「订阅」页添加。", warning: true)
            }
            if result.insecure > 0 && result.canSave {
                note("\(result.insecure) 个节点跳过证书校验。请确认配置来源可信。", warning: true)
            }
            if !offline && result.existing > 0 { note("已跳过已有节点，保留本机编辑。") }
        }
        FlyxCard(spacing: 13) {
            if stale {
                note("配置已变化，请重新预览后确认。", warning: true)
            } else if result.canSave {
                FlyxSectionTitle(offline ? "保存到订阅" : "保存到手动节点")
                if result.count > result.compatible {
                    note("\(result.count - result.compatible) 个节点暂不支持 \(result.engine.title)，仍会一并保存。", warning: true)
                }
                if result.canActivate {
                    Toggle("设为当前来源", isOn: $activate).tint(FlyxTheme.accent)
                    note(activate ? "保存后切换来源，运行中的代理将更新。" : "仅保存，保留当前来源和线路。")
                } else if result.compatible == 0 {
                    note("仅保存配置，不切换当前来源。")
                }
            }
            if let error { note(error, warning: true) }
            Button(saving ? "正在保存…" : stale ? "重新预览" : !result.canSave ? "完成" :
                    offline ? "导入订阅" : "导入 \(result.count) 个节点") {
                if stale { plan = nil; inspect() }
                else if result.canSave { save(result) }
                else { dismiss() }
            }
            .buttonStyle(FlyxPrimaryButtonStyle())
            .accessibilityIdentifier(prefix + ".submit")
        }
        .disabled(saving)
    }

    @ViewBuilder private func metrics(_ result: LocalImportPlan, skipped: Int) -> some View {
        metric(offline ? "节点" : "新增", result.count, tone: FlyxTheme.accent)
        if let feed = result.subscription?.feed {
            metric("策略组", feed.groups.count)
            metric("规则", feed.rules.count)
        } else {
            metric("当前支持", result.compatible)
            metric("已跳过", skipped)
        }
    }

    private func metric(_ label: String, _ value: Int, tone: Color = FlyxTheme.textPrimary) -> some View {
        let vertical = textSize.isAccessibilitySize
        return (vertical ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading, spacing: 3))) {
            Text("\(value)").font(.system(.title2, design: .rounded).weight(.semibold))
                .monospacedDigit().foregroundStyle(tone).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore).accessibilityLabel("\(label) \(value)")
    }

    private func count(_ title: String, _ value: Int) -> some View {
        HStack {
            Text(title).foregroundStyle(FlyxTheme.textMuted)
            Spacer()
            Text("\(value)").monospacedDigit()
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    private func note(_ message: String, warning: Bool = false) -> some View {
        Label(message, systemImage: warning ? "exclamationmark.triangle" : "info.circle")
            .font(.footnote).foregroundStyle(warning ? FlyxTheme.amber : FlyxTheme.textMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func conceal() {
        writing = false
        editing = false
    }

    private func paste() {
        guard let input = UIPasteboard.general.string, !input.isEmpty else { error = "剪贴板没有可读取的文字。"; return }
        text = input
        inspect()
    }

    private func inspect(file: URL? = nil) {
        guard !checking, !saving else { return }
        conceal()
        checking = true
        error = nil
        job = Task {
            defer { checking = false }
            do {
                if let file {
                    let document = try await Task.detached(priority: .userInitiated) {
                        let data = try FlyxFormat.readFile(file)
                        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                            throw FlyxMeshError.invalid("请选择包含订阅内容的 UTF-8 文件。")
                        }
                        return text
                    }.value
                    try Task.checkCancellation()
                    text = document
                }
                let result = try await store.previewLocalImport(text, offline: offline, format: format, name: name)
                try Task.checkCancellation()
                activate = result.activateInitially
                plan = result
            } catch is CancellationError {
            } catch let FlyxMeshError.invalid(reason) { self.error = reason }
            catch { self.error = "无法读取内容，请核对文件和订阅格式。" }
        }
    }

    private func save(_ result: LocalImportPlan) {
        guard !saving else { return }
        saving = true
        error = nil
        job = Task {
            defer { saving = false }
            do {
                try await store.saveLocalImport(result, activate: activate)
                dismiss()
            } catch is CancellationError {
            } catch {
                self.error = result.isCurrent(in: store.config)
                    ? "未能保存，请检查配置、当前内核和存储空间。原内容已保留。"
                    : "配置已变化，请重新预览。"
            }
        }
    }
}
