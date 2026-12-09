import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SubscriptionsView: View {
    @Environment(AppStore.self) private var store
    @State private var address = ""
    @State private var format: SubscriptionFormat?
    @State private var sheet: Sheet?
    @State private var deleting: SubscriptionFeed?
    @State private var includeSecrets = false
    @State private var importingBackup = false
    @State private var exportingBackup = false
    @State private var document: FlyxJSONDocument?

    private enum Sheet: Identifiable {
        case offline, qr, nodeFilter(SubscriptionFeed)
        var id: String {
            switch self {
            case .offline: "offline"
            case .qr: "qr"
            case let .nodeFilter(feed): "filter.\(feed.id)"
            }
        }
    }

    var body: some View {
        FlyxPage {
            quickSubscribe
            if !store.config.feeds.isEmpty || store.config.profiles.contains(where: { $0.feed.isEmpty }) {
                HStack {
                    Text("订阅来源").font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("同一时间仅启用一个").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                }
                .padding(.horizontal, 4)
                manualNodesRow
            }
            if store.config.feeds.isEmpty {
                FlyxCard {
                    FlyxEmpty(title: "暂无订阅", message: "添加链接，或从文件导入已有订阅。", icon: "tray")
                }
            } else {
                ForEach(store.config.feeds) { feed in feedCard(feed) }
            }
            maintenance
        }
        .navigationTitle("订阅")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("离线导入", systemImage: "square.and.arrow.down") { sheet = .offline }
                    .accessibilityIdentifier("subscriptions.offline")
            }
        }
        .onChange(of: store.incomingSubscription, initial: true) {
            if let url = store.incomingSubscription {
                address = url
                format = nil
                store.incomingSubscription = nil
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .offline: OfflineImportSheet()
            case let .nodeFilter(feed): FeedNodeFilterSheet(feed: feed)
            case .qr:
                QRScannerSheet(title: "扫描订阅二维码") { value in
                    guard let url = FlyxFormat.webURL(value) else { return "二维码中没有有效的 HTTP 或 HTTPS 订阅地址。" }
                    address = url.absoluteString
                    return nil
                }
            }
        }
        .fileImporter(isPresented: $importingBackup, allowedContentTypes: [.json]) { result in
            do { try store.restoreBackup(FlyxFormat.readFile(result.get())) }
            catch { store.report(error, title: "导入备份失败") }
        }
        .fileExporter(isPresented: $exportingBackup, document: document, contentType: .json,
                      defaultFilename: "flyxmesh-backup") { result in
            if case let .failure(error) = result { store.report(error, title: "导出备份失败") }
            document = nil
        }
        .confirmationDialog("删除订阅", isPresented: Binding(get: { deleting != nil }, set: {
            if !$0 { deleting = nil }
        }), titleVisibility: .visible, presenting: deleting) { feed in
            Button("删除订阅及节点", role: .destructive) { store.deleteFeed(feed); deleting = nil }
            Button("取消", role: .cancel) {}
        } message: { feed in
            Text("删除「\(feed.name)」及其节点？")
        }
        .accessibilityIdentifier("subscriptions")
    }

    private var quickSubscribe: some View {
        FlyxCard {
            FlyxSectionTitle("快速订阅")
            HStack(spacing: 6) {
                TextField("https:// 订阅地址", text: $address)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(.subheadline, design: .monospaced))
                    .flyxInputSurface()
                    .accessibilityLabel("订阅地址")
                    .accessibilityIdentifier("subscriptions.url")
                    .onSubmit(pull)
                Button { address = UIPasteboard.general.string ?? "" } label: {
                    Image(systemName: "clipboard").frame(width: 38, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("粘贴订阅地址")
                .accessibilityIdentifier("subscriptions.paste")
                Button { sheet = .qr } label: {
                    Image(systemName: "qrcode.viewfinder").frame(width: 38, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("扫描订阅二维码")
                .accessibilityIdentifier("subscriptions.scanQR")
            }
            HStack {
                Text("订阅格式").font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                Spacer()
                FormatPicker(value: $format).labelsHidden().pickerStyle(.menu)
                    .accessibilityIdentifier("subscriptions.format")
            }
            Button(action: pull) {
                if store.isPulling {
                    HStack {
                        ProgressView().tint(FlyxTheme.onAccent).controlSize(.small)
                        Text("正在拉取")
                    }
                } else { Label("拉取订阅", systemImage: "arrow.down.to.line") }
            }
            .buttonStyle(FlyxPrimaryButtonStyle())
            .disabled(store.isPulling || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("subscriptions.pull")
        }
    }

    private var manualNodesRow: some View {
        FlyxCard(spacing: 0, padding: 12) {
            Button { store.activateFeed(nil) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(FlyxTheme.accent)
                    Text("手动节点").font(.subheadline.weight(.semibold))
                    Spacer()
                    activationBadge(store.config.activeFeedID == nil)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(store.config.activeFeedID == nil ? .isSelected : [])
            .accessibilityIdentifier("subscriptions.activate.manual")
        }
    }

    private func activationBadge(_ active: Bool) -> some View {
        FlyxBadge(title: active ? "使用中" : "启用", tone: FlyxTheme.accent,
                  symbol: active ? "checkmark.circle.fill" : "circle")
    }

    private func feedCard(_ feed: SubscriptionFeed) -> some View {
        let count = store.config.profiles.lazy.filter { $0.feed == feed.id }.count
        let excluded = store.config.excludedNodeNames(in: feed).count
        let syncing = store.syncing.contains(feed.id)
        let active = store.config.activeFeedID == feed.id
        return FlyxCard(spacing: 12) {
            HStack(spacing: 9) {
                Button { store.activateFeed(feed) } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(feed.name).font(.headline).lineLimit(2)
                            Text("\(count) 个节点 · \(feed.displayKind)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(FlyxTheme.textMuted)
                        }
                        Spacer(minLength: 3)
                        activationBadge(active)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("subscriptions.activate.\(feed.id)")
                Menu {
                    if active {
                        Button("查看节点", systemImage: "point.3.connected.trianglepath.dotted") { store.showNodes() }
                    }
                    Button("删除订阅", systemImage: "trash", role: .destructive) { deleting = feed }
                } label: {
                    Image(systemName: "ellipsis.circle").font(.body).frame(width: 32, height: 24)
                }
                .accessibilityLabel("订阅操作")
            }
            QuotaDetails(meta: feed.meta)
            if let error = feed.syncError {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.bad)
            }
            if let date = feed.syncedAt {
                Text("\(feed.url == nil ? "导入于" : "同步于") \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
            } else {
                Text("等待同步").font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
            if let summary = feed.syncSummary {
                Text("上次保存 · \(summary)").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                Text("运行状态 · \(applicationStatus(feed, active: active))")
                    .font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
            if let changes = feed.syncNodeChanges {
                DisclosureGroup("查看节点变化（+\(changes.added.count) / -\(changes.removed.count)）") {
                    if !changes.added.isEmpty {
                        Text("新增\n" + changes.added.joined(separator: "\n"))
                    }
                    if !changes.removed.isEmpty {
                        Text("移除\n" + changes.removed.joined(separator: "\n"))
                    }
                }
                .font(.footnote)
            }
            Divider().overlay(FlyxTheme.hairline)
            if feed.url != nil {
                Toggle("自动同步", isOn: Binding(get: {
                    store.config.feeds.first(where: { $0.id == feed.id })?.autoSync ?? feed.autoSync
                }, set: { store.setAutoSync($0, feed: feed) }))
                .font(.subheadline)
                .accessibilityIdentifier("subscriptions.autoSync.\(feed.id)")
            }
            HStack {
                Button {
                    sheet = .nodeFilter(feed)
                } label: {
                    Label(feed.excludeKeywords.isEmpty ? "节点过滤" : "已过滤 \(excluded) 个节点", systemImage: "line.3.horizontal.decrease")
                }
                .accessibilityIdentifier("subscriptions.nodeFilter.\(feed.id)")
                Spacer()
                if feed.url != nil {
                    Button {
                        Task { await store.sync(feed) }
                    } label: {
                        Label(syncing ? "同步中" : "同步", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(syncing)
                    .accessibilityIdentifier("subscriptions.sync.\(feed.id)")
                }
                if active {
                    Button("查看节点") { store.showNodes() }
                        .accessibilityIdentifier("subscriptions.viewNodes.\(feed.id)")
                }
            }
            .font(.subheadline.weight(.medium))
        }
        .accessibilityIdentifier("subscriptions.feed.\(feed.id)")
    }

    private func applicationStatus(_ feed: SubscriptionFeed, active: Bool) -> String {
        guard active else { return "订阅未启用" }
        let snapshot = store.tunnel.snapshot
        if snapshot.state == .starting { return "等待内核启动" }
        if snapshot.state == .failed { return "内核运行异常" }
        guard snapshot.state == .running else { return "启动代理后应用" }
        let requiredFormat: SubscriptionFormat? = switch store.config.engine {
        case .mihomo: .clash
        case .singbox: .singbox
        case .https, .xray: nil
        }
        if store.config.mode != .direct, let requiredFormat,
           !store.hasSubscriptionConfig(feedID: feed.id, format: requiredFormat) {
            return "当前内核没有此订阅配置"
        }
        if snapshot.activeFeedID == feed.id, snapshot.engine == store.config.engine, snapshot.mode == store.config.mode,
           let syncedAt = feed.syncedAt, snapshot.activeFeedSyncedAt == syncedAt {
            return snapshot.mode == .direct ? "当前为直连模式" : "已应用到运行中的内核"
        }
        return snapshot.lastError == nil ? "等待内核确认" : "内核更新未确认"
    }

    private var maintenance: some View {
        FlyxCard {
            FlyxSectionTitle("备份与维护")
            Toggle("包含凭据（完整迁移）", isOn: $includeSecrets)
                .font(.subheadline)
                .accessibilityIdentifier("subscriptions.includeCredentials")
            if includeSecrets {
                Label("备份会明文保存节点凭据和订阅链接，请妥善保管。", systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.amber)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { backupButtons }
                VStack(alignment: .leading, spacing: 8) { backupButtons }
            }
            Divider().overlay(FlyxTheme.hairline)
            DelayTestPicker()
        }
    }

    @ViewBuilder private var backupButtons: some View {
        Button("导出配置备份", systemImage: "square.and.arrow.up") {
            do {
                document = FlyxJSONDocument(try store.backup(includeSecrets: includeSecrets))
                exportingBackup = true
            } catch { store.report(error, title: "创建备份失败") }
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("subscriptions.exportBackup")
        Button("导入配置备份", systemImage: "square.and.arrow.down") { importingBackup = true }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("subscriptions.importBackup")
    }

    private func pull() {
        guard !store.isPulling else { return }
        guard let url = FlyxFormat.webURL(address) else {
            store.report(FlyxMeshError.invalid("请输入完整的 HTTP 或 HTTPS 订阅地址。"), title: "订阅地址无效")
            return
        }
        let input = url.absoluteString
        let draft = address
        let selectedFormat = format
        Task {
            do {
                try await store.pullSubscription(input, format: selectedFormat)
                if address == draft { address = "" }
            } catch {
                if !(error is CancellationError) { store.report(error, title: "拉取订阅失败") }
            }
        }
    }
}

struct FeedNodeFilterSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var input: String
    @State private var error: String?
    let feed: SubscriptionFeed

    init(feed: SubscriptionFeed) {
        self.feed = feed
        _input = State(initialValue: feed.excludeKeywords.joined(separator: "\n"))
    }

    private var keywords: [String] { input.split(whereSeparator: \.isNewline).map(String.init) }

    var body: some View {
        NavigationStack {
            Form {
                Section(feed.name) {
                    TextEditor(text: $input)
                        .font(.system(.subheadline, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 130)
                        .accessibilityLabel("排除关键词")
                    Button("流量 / 到期 / 官网 / 重置", systemImage: "plus.circle") {
                        let current = keywords
                        input = (current + NodeExclusionMatcher.preset.filter { !current.contains($0) }).joined(separator: "\n")
                    }
                    .buttonStyle(.bordered)
                    Button("清空过滤条件") { input = ""; error = nil }
                        .disabled(input.isEmpty)
                }
                Section {
                    Text("每行一个关键词，匹配节点名称且忽略大小写。可使用 /正则表达式/。")
                        .foregroundStyle(.secondary)
                    if let error { Text(error).foregroundStyle(FlyxTheme.bad) }
                }
            }
            .navigationTitle("节点过滤")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try store.setExcludeKeywords(keywords, feed: feed); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }
            }
        }
    }
}

private struct DelayTestPicker: View {
    @Environment(AppStore.self) private var store
    @State private var draft = ""
    @State private var editing = false

    private var selection: DelayTestPreset {
        if editing { return .custom }
        if store.config.delayTestURL.isEmpty || store.config.delayTestURL == DelayTestPreset.gstatic.url?.absoluteString { return .gstatic }
        if store.config.delayTestURL == DelayTestPreset.cloudflare.url?.absoluteString { return .cloudflare }
        return .custom
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("延迟测试地址").font(.subheadline)
                Spacer()
                Picker("延迟测试地址", selection: Binding(get: { selection }, set: choose)) {
                    Text("gstatic 204").tag(DelayTestPreset.gstatic)
                    Text("Cloudflare 204").tag(DelayTestPreset.cloudflare)
                    Text("自定义").tag(DelayTestPreset.custom)
                }.labelsHidden().pickerStyle(.menu)
                .accessibilityIdentifier("subscriptions.delayPreset")
            }
            if selection == .custom {
                TextField("https:// 返回 204 的地址", text: $draft)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .font(.system(.footnote, design: .monospaced))
                    .flyxInputSurface()
                    .accessibilityIdentifier("subscriptions.delayURL")
                    .onSubmit(save)
                Button("保存测速地址", action: save).font(.subheadline.weight(.medium))
            }
        }
        .onChange(of: store.config.delayTestURL, initial: true) {
            if !editing { draft = store.config.delayTestURL }
        }
    }

    private func choose(_ preset: DelayTestPreset) {
        editing = preset == .custom
        if let url = preset.url {
            do { try store.setDelayURL(url.absoluteString) }
            catch { store.report(error, title: "保存测速地址失败") }
        }
    }

    private func save() {
        do { try store.setDelayURL(draft); editing = false }
        catch { store.report(error, title: "保存测速地址失败") }
    }
}
