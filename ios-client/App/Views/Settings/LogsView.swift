import FlyxMeshKit
import SwiftUI
import UIKit

struct LogsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var level: LogLevel?
    @State private var query = ""
    @State private var since: Date?
    @State private var frozen: [LogEntry]?
    @State private var clearing = false
    @State private var preview: LogPreview?

    private var paused: Bool { frozen != nil }
    private var filtering: Bool { since != nil || level != nil || query.contains { !$0.isWhitespace } }

    var body: some View {
        let entries = frozen ?? store.logs
        let result = LogSnapshot(entries, query: query, level: level, since: since)
        FlyxPage {
            FlyxCard(spacing: 9) {
                FlyxSearch(prompt: "搜索日志，空格组合关键词", text: $query)
                    .accessibilityIdentifier("logs.search")
                FlyxFilters(items: [nil, .error, .warning, .info, .debug] as [LogLevel?],
                            selected: level, identifier: "logs.level", label: { item in
                    guard let item else { return "全部 \(result.matched)" }
                    return "\(item.title) \(result.counts[item, default: 0])"
                }) { level = $0 }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 15) { actions(result) }
                    VStack(alignment: .leading, spacing: 6) { actions(result) }
                }
                .font(.subheadline.weight(.medium))
                if let (entry, issue) = result.latestIssue {
                    Divider().overlay(FlyxTheme.hairline)
                    Label {
                        Text("最近异常 · \(issue.rawValue) · \(entry.date, format: .dateTime.hour().minute().second())")
                    } icon: { Image(systemName: "lightbulb") }
                    .font(.caption.weight(.medium)).foregroundStyle(FlyxTheme.amber)
                    Text(issue.advice).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                }
            }
            FlyxCard(spacing: 8) {
                HStack {
                    FlyxSectionTitle("日志记录")
                    Spacer()
                    if paused { FlyxBadge(title: "已暂停", tone: FlyxTheme.amber) }
                    Text("\(result.visible.count) 条").font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                }
                if result.visible.isEmpty {
                    Text(emptyMessage).font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                    if filtering {
                        Button("清除筛选", action: reset).font(.subheadline.weight(.medium))
                            .accessibilityIdentifier("logs.reset")
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(result.visible) { entry in logRow(entry) }
                    }
                }
            }
        }
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(paused ? "继续刷新" : "暂停刷新", systemImage: paused ? "play" : "pause") {
                    frozen = paused ? nil : store.logs
                    FlyxFeedback.tap()
                }
                .accessibilityIdentifier("logs.pause")
                Button("清空", systemImage: "trash", role: .destructive) { clearing = true }
                    .disabled(entries.isEmpty && store.logs.isEmpty)
                    .accessibilityIdentifier("logs.clear")
            }
        }
        .alert("清空全部日志？", isPresented: $clearing) {
            Button("清空日志", role: .destructive) {
                store.clearLogs()
                frozen = nil
                reset()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这会清除本机所有运行日志，包括筛选范围外的记录。")
        }
        .sheet(item: $preview) { report in
            LogPreviewSheet(report: report) { text, details in
                if details {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                } else {
                    UIPasteboard.general.string = text
                }
                FlyxFeedback.completed()
                preview = nil
                store.notice = AppNotice(title: details ? "已复制脱敏记录" : "已复制排查摘要", message: "报告已保存到剪贴板。")
            }
        }
        .task(id: paused || scenePhase != .active) {
            guard !paused, scenePhase == .active else { return }
            while !Task.isCancelled {
                await store.refreshLogs()
                do { try await Task.sleep(for: .seconds(3)) }
                catch { break }
            }
        }
        .accessibilityIdentifier("logs")
    }

    private var emptyMessage: String {
        if since != nil { return "所选时间内还没有匹配的记录。" }
        if filtering { return "没有匹配的日志。可更换关键词或清除筛选。" }
        if paused { return "列表已暂停，继续刷新以查看新日志。" }
        return "暂无日志。连接代理或同步订阅后，运行信息会显示在这里。"
    }

    private func reset() {
        query = ""
        level = nil
        since = nil
    }

    @ViewBuilder
    private func actions(_ result: LogSnapshot) -> some View {
        Button {
            if since == nil {
                frozen = nil
                since = Date()
            } else { since = nil }
        } label: {
            if let since {
                Text("\(since, format: .dateTime.hour().minute().second()) 起 · 重置").monospacedDigit()
            } else {
                Label("从现在看", systemImage: "clock")
            }
        }
        .accessibilityIdentifier("logs.since")
        Button("预览诊断报告", systemImage: "doc.text") {
            preview = LogPreview(summary: store.logReportHeader() + "\n" + result.summary, entries: result.visible)
        }
        .accessibilityIdentifier("logs.copyReport")
    }

    private func logRow(_ entry: LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .foregroundStyle(FlyxTheme.textMuted)
                FlyxBadge(title: entry.level.title, tone: entry.level.tone)
            }
            Text(entry.message)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Divider().overlay(FlyxTheme.hairline)
        }
        .font(.system(.caption, design: .monospaced))
        .monospacedDigit()
        .padding(.vertical, 5)
    }
}

private struct LogPreview: Identifiable {
    let id = UUID()
    let summary: String
    let entries: [LogEntry]

    var details: String {
        let formatter = ISO8601DateFormatter()
        let lines = entries.map { "\(formatter.string(from: $0.date)) [\($0.level.rawValue)] \(LogStore.redact($0.message))" }
        return ([summary, ""] + lines).joined(separator: "\n")
    }
}

private struct LogPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var details = false
    let report: LogPreview
    let copy: (String, Bool) -> Void

    var body: some View {
        let text = details ? report.details : report.summary
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                FlyxSegments("报告范围", [false, true], selection: $details, label: { $0 ? "脱敏记录" : "排查摘要" })
                Text(details ? "包含当前筛选出的日志，可能仍有域名和节点名称。分享前请检查。" :
                        "只包含运行状态、当前筛选统计和异常分类。")
                    .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                ScrollView {
                    Text(text)
                        .textSelection(.enabled)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .id(details)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(FlyxTheme.inset, in: RoundedRectangle(cornerRadius: 12))
                Button(details ? "复制记录" : "复制摘要", systemImage: "document.on.document") {
                    copy(text, details)
                }
                .buttonStyle(FlyxPrimaryButtonStyle())
            }
            .padding(FlyxTheme.pageGutter)
            .background(FlyxTheme.surface)
            .navigationTitle("诊断报告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
