import FlyxMeshKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SubscriptionsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var expandedFeedID: String?
    @State private var search = ""
    @State private var filter: SubscriptionDirectory.Filter = .all
    @State private var order: SubscriptionDirectory.Order = .standard
    @State private var adding = false
    @State private var address = ""
    @State private var addressVisible = false
    @FocusState private var addressFocused: Bool
    @FocusState private var searchFocused: Bool
    @State private var format: SubscriptionFormat?
    @State private var sheet: Sheet?
    @State private var deleting: SubscriptionFeed?
    @State private var includeSecrets = false
    @State private var importingBackup = false
    @State private var reviewingBackup = false
    @State private var backupResult: AppNotice?
    @State private var exportingBackup = false
    @State private var exportTask: Task<Void, Never>?
    @State private var backupFilename = "flyxmesh-backup"
    @State private var document: FlyxJSONDocument?

    private enum Sheet: Identifiable {
        case offline, qr, delayURL, nodeFilter(SubscriptionFeed), changes(String), backup(BackupPlan)
        var id: String {
            switch self {
            case .offline: "offline"
            case .qr: "qr"
            case .delayURL: "delayURL"
            case .backup: "backup"
            case let .nodeFilter(feed): "filter.\(feed.id)"
            case let .changes(id): "changes.\(id)"
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            subscriptionPage
                .task(id: store.requestedBackup) {
                    guard store.requestedBackup, store.tab == .subscriptions else { return }
                    searchFocused = false
                    resetPrivateChoices()
                    proxy.scrollTo("subscriptions.maintenance", anchor: .top)
                    store.requestedBackup = false
                }
        }
    }

    private var subscriptionPage: some View {
        FlyxPage {
            if store.config.feeds.isEmpty {
                quickSubscribe
            }
            if !store.config.feeds.isEmpty || store.config.profiles.contains(where: { $0.feed.isEmpty }) {
                HStack {
                    Text("订阅来源").font(.subheadline.weight(.semibold))
                    Spacer()
                    if store.config.feeds.isEmpty {
                        Text("同一时间仅启用一个").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    } else {
                        Button(adding ? "收起" : "添加订阅", systemImage: adding ? "chevron.up" : "plus") {
                            adding.toggle()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FlyxTheme.accent)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("subscriptions.add")
                    }
                }
                .padding(.horizontal, 4)
                if adding && !store.config.feeds.isEmpty { quickSubscribe }
                TimelineView(.everyMinute) { context in
                    let list = SubscriptionDirectory(store.config.feeds, activeID: store.config.activeFeedID,
                                                     query: search, filter: filter, order: order, now: context.date)
                    VStack(alignment: .leading, spacing: 9) {
                        if store.config.feeds.count >= 4 || !search.isEmpty {
                            FlyxSearch(prompt: "搜索名称、域名或格式", text: $search, focus: $searchFocused)
                                .accessibilityIdentifier("subscriptions.search")
                        }
                        if store.config.feeds.count > 1 || filter != .all {
                            sourceFilters(list)
                        }
                        sources(list)
                    }
                }
            }
            if store.config.feeds.isEmpty {
                FlyxCard {
                    FlyxEmpty(title: "暂无订阅", message: "添加链接，或从文件导入已有订阅。", icon: "tray")
                }
            }
            maintenance.id("subscriptions.maintenance")
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: scenePhase) { if scenePhase != .active { resetPrivateChoices() } }
        .onChange(of: adding) { if !adding { addressVisible = false } }
        .onChange(of: sheet?.id) { if sheet != nil { resetPrivateChoices() } }
        .onDisappear { resetPrivateChoices() }
        .onChange(of: store.config.feeds.map(\.id)) { previous, current in
            if current.isEmpty || !Set(current).isSubset(of: previous) {
                resetSources()
                order = .standard
            }
            if let id = expandedFeedID, !current.contains(id) { expandedFeedID = nil }
        }
        .navigationTitle("订阅")
        .safeAreaInset(edge: .top, spacing: 0) { LocalImportReceipt() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("离线导入", systemImage: "square.and.arrow.down") { sheet = .offline }
                    .accessibilityIdentifier("subscriptions.offline")
            }
        }
        .onChange(of: store.incomingSubscription, initial: true) {
            if let url = store.incomingSubscription {
                adding = true
                addressVisible = false
                address = url
                format = nil
                store.incomingSubscription = nil
            }
        }
        .sheet(item: $sheet, onDismiss: {
            if let backupResult {
                store.notice = backupResult
                self.backupResult = nil
            }
        }) { item in
            switch item {
            case .offline: LocalImportSheet(offline: true)
            case .delayURL: DelayTestEditor(saved: store.config.delayTestURL)
            case let .backup(plan): BackupReviewSheet(plan: plan) { backupResult = $0 }
            case let .nodeFilter(feed): FeedNodeFilterSheet(feed: feed)
            case let .changes(id): NodeChangesSheet(feedID: id)
            case .qr:
                QRScannerSheet(title: "扫描订阅二维码") { value in
                    guard SubscriptionPreview(value, format: format, feeds: []) != nil else {
                        return "二维码中没有有效的 HTTP 或 HTTPS 订阅地址。"
                    }
                    addressVisible = false
                    address = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    return nil
                }
            }
        }
        .fileImporter(isPresented: $importingBackup, allowedContentTypes: [.json]) { result in
            if case .failure(let error) = result, (error as? CocoaError)?.code == .userCancelled { return }
            guard case let .success(url) = result else {
                store.report(FlyxMeshError.invalid("无法打开所选文件。"), title: "预览备份失败")
                return
            }
            reviewingBackup = true
            Task {
                defer { reviewingBackup = false }
                do { sheet = .backup(try await store.previewBackup(url)) }
                catch { store.report(error, title: "预览备份失败") }
            }
        }
        .fileExporter(isPresented: $exportingBackup, document: document, contentType: .json,
                      defaultFilename: backupFilename) { result in
            if case let .failure(error) = result, (error as? CocoaError)?.code != .userCancelled {
                store.report(FlyxMeshError.invalid("无法写入备份，请检查存储空间或选择其他位置。"), title: "导出备份失败")
            }
            document = nil
        }
        .onChange(of: exportingBackup) { if !exportingBackup { document = nil } }
        .confirmationDialog("删除订阅", isPresented: Binding(get: { deleting != nil }, set: {
            if !$0 { deleting = nil }
        }), titleVisibility: .visible, presenting: deleting) { feed in
            Button("删除订阅及节点", role: .destructive) { store.deleteFeed(feed); deleting = nil }
            Button("取消", role: .cancel) {}
        } message: { feed in
            let count = store.nodesPerFeed[feed.id, default: 0]
            let detail = count > 0 ? "\(count) 个节点" : "节点"
            let active = store.config.activeFeedID == feed.id ? "这是当前来源，删除后将切换到手动节点。" : ""
            Text("将删除「\(feed.name)」及其\(detail)和本地缓存。\(active)")
        }
        .accessibilityIdentifier("subscriptions")
    }

    private var quickSubscribe: some View {
        let preview = SubscriptionPreview(address, format: format, feeds: store.config.feeds)
        let updating = preview?.existingID != nil
        return FlyxCard(spacing: 10) {
            HStack(spacing: 4) {
                FlyxSectionTitle("快速订阅")
                Spacer(minLength: 4)
                Button {
                    guard let link = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !link.isEmpty else { return }
                    addressVisible = false
                    address = link
                } label: {
                    Image(systemName: "clipboard").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("粘贴订阅地址")
                .accessibilityIdentifier("subscriptions.paste")
                Button { sheet = .qr } label: {
                    Image(systemName: "qrcode.viewfinder").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("扫描订阅二维码")
                .accessibilityIdentifier("subscriptions.scanQR")
            }
            addressField
            if let preview {
                Label(preview.host, systemImage: preview.secure ? "lock.fill" : "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(preview.secure ? FlyxTheme.textMuted : FlyxTheme.amber)
                    .textSelection(.enabled)
                if !preview.secure {
                    Text("HTTP 明文传输，请确认网络和订阅来源可信。")
                        .font(.caption).foregroundStyle(FlyxTheme.amber)
                }
                if updating {
                    Text("已添加此链接，将更新已有订阅。").font(.caption).foregroundStyle(FlyxTheme.textMuted)
                } else if !store.config.hasNoSources || store.tunnel.runtimeExists {
                    Text("拉取后保留当前来源，可在订阅列表中启用。")
                        .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                }
            } else if !address.isEmpty && (!addressFocused || address.contains("://")) {
                Text("请填写不含用户名和密码的完整 HTTP(S) 链接。")
                    .font(.caption).foregroundStyle(FlyxTheme.bad)
            }
            HStack {
                Text("订阅格式").font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                Spacer()
                FormatPicker(value: $format).labelsHidden().pickerStyle(.menu)
                    .accessibilityIdentifier("subscriptions.format")
            }
            Button {
                if store.isPulling { store.cancelPull() } else { pull() }
            } label: {
                if store.isPulling {
                    HStack {
                        ProgressView().tint(FlyxTheme.onAccent).controlSize(.small)
                        Text("取消下载")
                    }
                } else { Label(updating ? "更新订阅" : "拉取订阅", systemImage: updating ? "arrow.triangle.2.circlepath" : "arrow.down.to.line") }
            }
            .buttonStyle(FlyxPrimaryButtonStyle())
            .disabled(!store.isPulling && (preview == nil || preview?.existingID.map(store.syncing.contains) == true))
            .accessibilityIdentifier("subscriptions.pull")
        }
    }

    private var addressField: some View {
        PrivateAddressField(address: $address, visible: $addressVisible, focused: $addressFocused,
                            name: "订阅地址", fieldID: "subscriptions.url", revealID: "subscriptions.reveal", submit: pull)
    }

    private func resetSources() {
        search = ""
        filter = .all
    }

    @ViewBuilder private func sourceFilters(_ list: SubscriptionDirectory) -> some View {
        let options = SubscriptionDirectory.Filter.allCases.filter { item in
            item == .all || item == filter || list.counts[item, default: 0] > 0
        }
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        layout {
            FlyxFilters(items: options, selected: filter, identifier: "subscriptions.filter",
                        label: { "\($0.rawValue) \(list.counts[$0, default: 0])" }) { item in
                searchFocused = false
                filter = filter == item ? .all : item
            }
            Menu {
                Picker("订阅排序", selection: $order) {
                    ForEach(SubscriptionDirectory.Order.allCases, id: \.self) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
            } label: {
                Label(order == .standard ? "排序" : order.rawValue, systemImage: "arrow.up.arrow.down")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(FlyxTheme.accent)
                    .fixedSize()
                    .frame(minHeight: FlyxTheme.touchHeight)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("订阅排序")
            .accessibilityValue(order.rawValue)
            .accessibilityIdentifier("subscriptions.order")
        }
        if filter == .attention || filter == .expiring || filter == .low {
            Text(filter == .expiring ? "已到期或将在 7 天内到期" : filter == .low ? "剩余流量不超过总配额的 10%" :
                    "同步异常、7 天内到期（含已到期）或剩余流量不超过 10%")
                .font(.caption)
                .foregroundStyle(FlyxTheme.textMuted)
        }
    }

    private func sources(_ list: SubscriptionDirectory) -> some View {
        let manual = list.showsManual
        let feeds = list.feeds
        let counts = store.nodesPerFeed
        return FlyxCard(spacing: 0, padding: 0) {
            if manual {
                let active = store.config.activeFeedID == nil
                Button {
                    if active { store.showNodes() } else { store.activateFeed(nil) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .foregroundStyle(FlyxTheme.accent)
                        Text("手动节点").font(.subheadline.weight(.semibold))
                        Text("\(counts["", default: 0])").font(.caption.monospacedDigit())
                            .foregroundStyle(FlyxTheme.textMuted)
                        Spacer()
                        activationBadge(active)
                    }
                    .frame(minHeight: 52)
                    .padding(.horizontal, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!active && store.tunnel.isBusy)
                .accessibilityHint(active ? "查看节点" : "切换到手动节点")
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("subscriptions.activate.manual")
            }
            ForEach(feeds) { feed in
                if manual || feeds.first?.id != feed.id { Divider().padding(.horizontal, 14) }
                feedRow(feed, count: counts[feed.id, default: 0])
            }
            if !manual && feeds.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    FlyxEmpty(title: "没有匹配的订阅", message: "试试其他名称、域名或筛选条件。", icon: "magnifyingglass")
                    Button("清除筛选", action: resetSources)
                }
                .padding(16)
            }
        }
    }

    private func activationBadge(_ active: Bool) -> some View {
        FlyxBadge(title: active ? "使用中" : "启用", tone: active ? FlyxTheme.good : FlyxTheme.accent,
                  symbol: active ? "checkmark.circle.fill" : "circle")
    }

    private func feedRow(_ feed: SubscriptionFeed, count: Int) -> some View {
        let active = store.config.activeFeedID == feed.id
        let expanded = expandedFeedID == feed.id
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                                : AnyLayout(HStackLayout(spacing: 4))
        return VStack(alignment: .leading, spacing: 6) {
            layout {
                Button {
                    expandedFeedID = expanded ? nil : feed.id
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(feed.name).font(.subheadline.weight(.semibold))
                                .lineLimit(expanded || typeSize.isAccessibilitySize ? nil : 2)
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.caption2.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
                        }
                        feedSummary(feed, count: count)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(expanded ? "收起订阅详情" : "展开订阅详情、自动同步和节点过滤")
                .accessibilityIdentifier("subscriptions.details.\(feed.id)")
                HStack(spacing: 8) {
                    if feed.url != nil {
                        SubscriptionRefreshButton(feed: feed, compact: true)
                            .accessibilityIdentifier("subscriptions.sync.\(feed.id)")
                    }
                    Button {
                        if active { store.showNodes() } else { store.activateFeed(feed) }
                    } label: {
                        activationBadge(active)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!active && store.tunnel.isBusy)
                    .accessibilityLabel(active ? "\(feed.name)使用中" : "启用\(feed.name)")
                    .accessibilityHint(active ? "查看节点" : "切换当前使用的订阅")
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier("subscriptions.activate.\(feed.id)")
                }
            }
            QuotaDetails(meta: feed.meta, compact: !expanded)
            SubscriptionSyncNotice(feed: feed, expanded: expanded)
            if expanded {
                feedDetails(feed, active: active)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityIdentifier("subscriptions.feed.\(feed.id)")
    }

    private func feedSummary(_ feed: SubscriptionFeed, count: Int) -> some View {
        HStack(spacing: 5) {
            Text("\(count) 个节点")
            if let date = feed.syncedAt {
                Text("·")
                if Calendar.current.isDateInToday(date) {
                    Text(date, format: .dateTime.hour().minute())
                } else {
                    Text(date, format: .dateTime.month(.defaultDigits).day())
                }
            } else if feed.url != nil {
                Text("· 等待同步")
            }
            if let changes = feed.syncNodeChanges, expandedFeedID != feed.id {
                Text("·")
                Text("+\(changes.added.count) / −\(changes.removed.count)")
                    .foregroundStyle(FlyxTheme.accent)
            } else {
                Text("· \(feed.displayKind)")
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(FlyxTheme.textMuted)
    }

    private func feedDetails(_ feed: SubscriptionFeed, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if let date = feed.syncedAt {
                Text("\(feed.displayKind) · \(feed.url == nil ? "导入于" : "上次成功") \(date.formatted(date: .abbreviated, time: .shortened))")
            }
            if let changes = feed.syncNodeChanges, !changes.added.isEmpty || !changes.removed.isEmpty {
                Button { sheet = .changes(feed.id) } label: {
                    HStack {
                        Text("节点变化").font(.subheadline.weight(.medium))
                        Spacer()
                        Text("+\(changes.added.count)").foregroundStyle(FlyxTheme.good)
                        Text("−\(changes.removed.count)").foregroundStyle(FlyxTheme.bad)
                        Image(systemName: "chevron.right").font(.caption.weight(.medium))
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(FlyxTheme.accent)
                .accessibilityLabel("查看节点变化，新增 \(changes.added.count)，移除 \(changes.removed.count)")
                .accessibilityIdentifier("subscriptions.changes.\(feed.id)")
            }
            if let summary = feed.syncDetail {
                Text("上次保存 · \(summary)")
            }
            Text("运行状态 · \(applicationStatus(feed, active: active))")
            if let meta = feed.meta {
                if let down = meta.downloadBytes, let up = meta.uploadBytes {
                    Text("下载 \(FlyxFormat.bytes(max(0, down))) · 上传 \(FlyxFormat.bytes(max(0, up)))")
                }
                ForEach(Array((meta.notices ?? []).enumerated()), id: \.offset) { _, notice in
                    Text(notice)
                }
            }
            if feed.url != nil {
                Toggle("自动同步", isOn: Binding(get: {
                    store.config.feeds.first(where: { $0.id == feed.id })?.autoSync ?? feed.autoSync
                }, set: { store.setAutoSync($0, feed: feed) }))
                .font(.subheadline)
                .foregroundStyle(FlyxTheme.textPrimary)
                .accessibilityIdentifier("subscriptions.autoSync.\(feed.id)")
            }
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                      : AnyLayout(HStackLayout())
            layout {
                feedActions(feed, active: active)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(FlyxTheme.accent)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(FlyxTheme.textMuted)
    }

    @ViewBuilder private func feedActions(_ feed: SubscriptionFeed, active: Bool) -> some View {
        Button {
            sheet = .nodeFilter(feed)
        } label: {
            Label(feed.excludeKeywords.isEmpty ? "节点过滤" : "已过滤 \(store.excludedCount(in: feed)) 个节点", systemImage: "line.3.horizontal.decrease")
        }
        .accessibilityIdentifier("subscriptions.nodeFilter.\(feed.id)")
        if active {
            Button("查看节点") { store.showNodes() }
                .accessibilityIdentifier("subscriptions.viewNodes.\(feed.id)")
        }
        if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
        Button(role: .destructive) { deleting = feed } label: {
            Label("删除订阅", systemImage: "trash")
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(FlyxTheme.bad)
    }

    private func applicationStatus(_ feed: SubscriptionFeed, active: Bool) -> String {
        guard active else { return "订阅未启用" }
        let snapshot = store.tunnel.connectionStatus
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
            Text("导入前可核对设置、规则和订阅的变化。脱敏备份仍包含自定义规则和绕过名单，分享前请检查内容。")
                .font(.caption)
                .foregroundStyle(FlyxTheme.textMuted)
            Toggle("仅本次包含凭据", isOn: $includeSecrets)
                .font(.subheadline)
                .disabled(exportTask != nil || reviewingBackup)
                .accessibilityIdentifier("subscriptions.includeCredentials")
            if includeSecrets {
                Label("备份会明文保存节点凭据、订阅链接和测速地址，请妥善保管。", systemImage: "lock.trianglebadge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.amber)
            }
            if !includeSecrets, store.config.delayTestURL.contains("?") {
                Text("脱敏备份将省略带参数的测速地址。").font(.caption).foregroundStyle(FlyxTheme.textMuted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { backupButtons }
                VStack(alignment: .leading, spacing: 8) { backupButtons }
            }
            Divider().overlay(FlyxTheme.hairline)
            Button { sheet = .delayURL } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("延迟测试地址").font(.subheadline.weight(.medium))
                        let target = try? DelayTarget(store.config.delayTestURL)
                        Text(target?.label ?? "地址无效，请重新设置")
                            .font(.caption).foregroundStyle(target == nil || target?.insecure == true ? FlyxTheme.amber : FlyxTheme.textMuted)
                            .lineLimit(2)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(FlyxTheme.textMuted)
                }
                .frame(minHeight: FlyxTheme.touchHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("subscriptions.delayPreset")
        }
    }

    private func resetPrivateChoices() {
        addressVisible = false
        includeSecrets = false
        exportTask?.cancel()
        exportTask = nil
    }

    private func exportBackup() {
        let full = includeSecrets
        includeSecrets = false
        exportTask = Task {
            defer { if !Task.isCancelled { exportTask = nil } }
            do {
                let data = try await store.backup(includeSecrets: full)
                guard !Task.isCancelled else { return }
                backupFilename = full ? "flyxmesh-full-backup" : "flyxmesh-backup"
                document = FlyxJSONDocument(data)
                exportingBackup = true
            } catch {
                if !Task.isCancelled { store.report(error, title: "创建备份失败") }
            }
        }
    }

    @ViewBuilder private var backupButtons: some View {
        Button(exportTask != nil ? "正在创建…" : includeSecrets ? "导出完整备份" : "导出脱敏备份",
               systemImage: "square.and.arrow.up", action: exportBackup)
            .buttonStyle(.bordered)
            .disabled(exportTask != nil || reviewingBackup)
            .accessibilityIdentifier("subscriptions.exportBackup")
        Button(reviewingBackup ? "正在核对…" : "导入配置备份", systemImage: "square.and.arrow.down") {
            includeSecrets = false
            importingBackup = true
        }
        .buttonStyle(.bordered)
        .disabled(exportTask != nil || reviewingBackup)
        .accessibilityIdentifier("subscriptions.importBackup")
    }

    private func pull() {
        guard !store.isPulling else { return }
        guard SubscriptionPreview(address, format: format, feeds: store.config.feeds) != nil else {
            store.report(FlyxMeshError.invalid("请输入完整的 HTTP 或 HTTPS 订阅地址。"), title: "订阅地址无效")
            return
        }
        addressFocused = false
        addressVisible = false
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let draft = address
        let selectedFormat = format
        Task {
            do {
                try await store.pullSubscription(input, format: selectedFormat)
                if address == draft && format == selectedFormat {
                    address = ""
                    adding = false
                    format = nil
                    resetSources()
                    order = .standard
                }
            } catch {
                if !(error is CancellationError) { store.report(error, title: "拉取订阅失败") }
            }
        }
    }
}
