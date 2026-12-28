import FlyxMeshKit
import SwiftUI

struct BackupReviewSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var syncNewFeeds = true
    @State private var errorMessage: String?
    let plan: BackupPlan
    let completed: (AppNotice) -> Void

    private var before: BackupPlan.Snapshot { plan.before }
    private var after: BackupPlan.Snapshot { plan.after }
    private var stacked: Bool { typeSize >= .xxLarge }
    private var isCurrent: Bool { plan.isCurrent(store.config, isRunning: store.tunnel.runtimeExists) }

    var body: some View {
        NavigationStack {
            FlyxPage {
                VStack(alignment: .leading, spacing: 6) {
                    FlyxSectionTitle(plan.includesSecrets ? "完整备份" : "脱敏备份")
                    if let date = plan.exportedAt {
                        Text("导出于 \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    }
                    Text(plan.includesSecrets ? "按备份恢复设置和自定义规则。订阅按地址合并，手动节点按 ID 合并。" : "仅恢复设置和自定义规则，保留本机订阅和节点。")
                        .font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
                }
                if before.rules > 0 && after.rules == 0 {
                    Label("将清空当前 \(before.rules) 条自定义规则。", systemImage: "exclamationmark.triangle")
                        .font(.subheadline.weight(.medium)).foregroundStyle(FlyxTheme.bad)
                }
                if plan.delayChanged && after.insecure {
                    Label("测速将使用明文 HTTP，请确认备份来源可信。", systemImage: "lock.open")
                        .font(.subheadline.weight(.medium)).foregroundStyle(FlyxTheme.amber)
                }
                comparison
                details
                if plan.summary.feedsAdded > 0 {
                    FlyxCard(spacing: 6) {
                        Toggle("导入后同步新增订阅", isOn: $syncNewFeeds)
                            .font(.subheadline.weight(.medium))
                            .accessibilityIdentifier("backup.syncNewFeeds")
                        Text(syncNewFeeds ? "确认后会访问这 \(plan.summary.feedsAdded) 个新订阅，后续按备份中的计划同步。"
                            : "将暂停新增订阅的自动同步。可稍后在订阅列表手动同步或重新开启。")
                            .font(.caption).foregroundStyle(FlyxTheme.textMuted)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if !isCurrent {
                        Text("本机配置或运行状态已变化，请重新选择备份。")
                            .font(.caption).foregroundStyle(FlyxTheme.bad)
                    }
                    Button("确认导入", action: apply)
                        .buttonStyle(FlyxPrimaryButtonStyle())
                        .disabled(!isCurrent)
                        .accessibilityIdentifier("backup.confirm")
                }
                .padding(.horizontal, FlyxTheme.pageGutter)
                .padding(.vertical, 10)
                .background(.regularMaterial)
            }
            .navigationTitle("核对配置备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: dismiss.callAsFunction) }
            }
            .alert("未导入备份", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) {}
            } message: { Text(errorMessage ?? "") }
        }
    }

    private var comparison: some View {
        FlyxCard(spacing: 0, padding: 14) {
            if !stacked {
                HStack(spacing: 6) {
                    Text("配置项").frame(maxWidth: .infinity, alignment: .leading)
                    Text("当前").frame(maxWidth: .infinity, alignment: .trailing)
                    Text("导入后").frame(maxWidth: .infinity, alignment: .trailing)
                }
                .font(.caption.weight(.medium)).foregroundStyle(FlyxTheme.textMuted)
                .padding(.bottom, 9)
                .accessibilityHidden(true)
                Divider()
            }
            row("代理内核", before.engine.shortTitle, after.engine.shortTitle)
            Divider()
            row("分流模式", before.mode.title, after.mode.title)
            if before.fallback != after.fallback {
                Divider()
                row("兜底策略", before.fallback.title, after.fallback.title)
            }
            Divider()
            row("自定义规则", "\(before.rules)", "\(after.rules)", changed: plan.rulesChanged)
            Divider()
            row("手动节点", "\(before.manual)", "\(after.manual)", changed: plan.manualChanged)
            Divider()
            row("订阅", "\(before.feeds)", "\(after.feeds)", changed: plan.feedsChanged)
            if plan.delayChanged {
                Divider()
                row("测速地址", before.delayLabel, after.delayLabel, changed: true)
            }
            if before.autoFailover != after.autoFailover {
                Divider()
                row("自动故障转移", before.autoFailover ? "开启" : "关闭", after.autoFailover ? "开启" : "关闭")
            }
            if before.interruptOnSwitch != after.interruptOnSwitch {
                Divider()
                row("切换断开旧连接", before.interruptOnSwitch ? "开启" : "关闭", after.interruptOnSwitch ? "开启" : "关闭")
            }
            if plan.bypassChanged {
                Divider()
                row("绕过名单", "\(before.bypass)", "\(after.bypass)", changed: true)
            }
            if before.httpPort != after.httpPort || before.socksPort != after.socksPort {
                Divider()
                row("HTTP 端口", "\(before.httpPort)", "\(after.httpPort)")
                Divider()
                row("SOCKS 端口", "\(before.socksPort)", "\(after.socksPort)")
            }
        }
    }

    private func row(_ title: String, _ current: String, _ result: String, changed: Bool = false) -> some View {
        let updated = changed || current != result
        let sameLabel = changed && current == result
        return VStack(alignment: .leading, spacing: 4) {
            if stacked { Text(title).font(.caption).foregroundStyle(FlyxTheme.textMuted) }
            HStack(spacing: 6) {
                if !stacked { Text(title).fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading) }
                Text(current).foregroundStyle(FlyxTheme.textMuted)
                    .frame(maxWidth: .infinity, alignment: stacked ? .leading : .trailing)
                if stacked { Image(systemName: "arrow.right").font(.caption).foregroundStyle(FlyxTheme.textMuted) }
                VStack(alignment: .trailing, spacing: 2) {
                    Text(result).fontWeight(updated ? .semibold : .regular)
                    if sameLabel { Text("内容将更新").font(.caption) }
                }
                .multilineTextAlignment(.trailing)
                .foregroundStyle(updated ? FlyxTheme.accent : FlyxTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .font(.subheadline).monospacedDigit()
        .padding(.vertical, 9)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title)，当前 \(current)，导入后 \(result)\(sameLabel ? "，内容将更新" : "")")
    }

    private var details: some View {
        let summary = plan.summary
        let added = after.manual - before.manual
        return VStack(alignment: .leading, spacing: 6) {
            if summary.profiles > 0 {
                Text("手动节点新增 \(added) 个，合并已有 \(summary.profiles - added) 个。")
            }
            if summary.feedsAdded > 0 || summary.feedsExisting > 0 {
                Text("订阅新增 \(summary.feedsAdded) 个，合并已有 \(summary.feedsExisting) 个。")
            }
            if summary.skippedOfflineFeeds > 0 {
                Text("跳过本机没有的 \(summary.skippedOfflineFeeds) 个离线订阅。").foregroundStyle(FlyxTheme.amber)
            }
            if plan.hasDesktopDNS { Text("桌面端的订阅 DNS 设置不会导入。") }
            if plan.running {
                Text(summary.portsKeptRunning ? "保留运行中的端口，VPN 将重新加载配置。" : "运行中的 VPN 将重新加载配置。")
            }
        }
        .font(.subheadline).foregroundStyle(FlyxTheme.textMuted)
    }

    private func apply() {
        do {
            completed(try store.restoreBackup(plan, syncNewFeeds: syncNewFeeds))
            FlyxFeedback.completed()
            dismiss()
        } catch {
            errorMessage = LogStore.redact(error.localizedDescription)
        }
    }
}

private extension BackupPlan.Snapshot {
    var delayLabel: String {
        switch delayPreset {
        case .gstatic: "gstatic"
        case .cloudflare: "Cloudflare"
        case .custom: insecure ? "自定义 HTTP" : "自定义 HTTPS"
        case nil: "无效地址"
        }
    }
}
