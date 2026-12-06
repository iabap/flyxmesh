import FlyxMeshKit
import SwiftUI
import UIKit

struct LogsView: View {
    @Environment(AppStore.self) private var store
    @State private var level: LogLevel?
    @State private var query = ""
    @State private var clearing = false

    private var shown: [LogEntry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.logs.reversed().filter {
            (level == nil || $0.level == level) && (text.isEmpty || $0.message.localizedCaseInsensitiveContains(text))
        }
    }

    var body: some View {
        FlyxPage {
            FlyxCard(spacing: 9) {
                FlyxSearch(prompt: "搜索日志", text: $query).accessibilityIdentifier("logs.search")
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        FlyxChip(title: "全部", selected: level == nil) { level = nil }
                        ForEach(LogLevel.allCases, id: \.self) { item in
                            FlyxChip(title: item.title, selected: level == item) { level = item }
                        }
                    }
                }.scrollIndicators(.hidden)
                Button("复制脱敏诊断报告", systemImage: "document.on.document") {
                    Task {
                        await store.refreshLogs()
                        let report = store.diagnosticReport()
                        UIPasteboard.general.string = report
                        FlyxFeedback.completed()
                        store.notice = AppNotice(title: "已复制诊断报告", message: "报告已保存到剪贴板。")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("logs.copyReport")
            }
            FlyxCard(spacing: 8) {
                HStack {
                    FlyxSectionTitle("日志记录")
                    Spacer()
                    Text("\(shown.count) 条").font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
                }
                if shown.isEmpty {
                    Text(store.logs.isEmpty ? "暂无日志" : "没有匹配的日志")
                        .font(.footnote).foregroundStyle(FlyxTheme.textMuted)
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(shown) { entry in logRow(entry) }
                    }
                }
            }
        }
        .navigationTitle("运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", systemImage: "trash", role: .destructive) { clearing = true }
                    .disabled(store.logs.isEmpty)
                    .accessibilityIdentifier("logs.clear")
            }
        }
        .confirmationDialog("清空日志？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) { store.clearLogs() }
            Button("取消", role: .cancel) {}
        }
        .task {
            while !Task.isCancelled {
                await store.refreshLogs()
                do { try await Task.sleep(for: .seconds(3)) }
                catch { break }
            }
        }
        .accessibilityIdentifier("logs")
    }

    private func logRow(_ entry: LogEntry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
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
