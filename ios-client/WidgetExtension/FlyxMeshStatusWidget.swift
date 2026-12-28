import SwiftUI
import WidgetKit

struct FlyxMeshStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FlyxMeshStatus", provider: StatusProvider()) { entry in
            StatusView(entry: entry)
        }
        .configurationDisplayName("FlyxMesh")
        .description("查看连接和流量，在主屏幕连接代理或切换分流模式。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

private struct StatusEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetStore.Snapshot?
    let config: WidgetStore.Config

    var effectiveState: WidgetStore.Snapshot.State {
        snapshot?.effectiveState(at: date) ?? .stopped
    }
    var connected: Bool { effectiveState == .running }
    var busy: Bool { effectiveState == .starting || effectiveState == .stopping }

    var status: String {
        switch effectiveState {
        case .running: "已连接"
        case .starting: "连接中"
        case .stopping: "断开中"
        default: "未连接"
        }
    }

    var nodeName: String {
        let name = connected ? snapshot?.activeNodeName ?? config.activeNodeName : config.activeNodeName
        return name ?? "未选择节点"
    }

    var engine: String {
        WidgetStore.engineShortTitle(connected ? snapshot?.engine ?? config.engine : config.engine)
    }

    var mode: WidgetRoutingMode {
        let raw = connected ? snapshot?.mode ?? config.mode : config.mode
        return WidgetRoutingMode(rawValue: raw) ?? .rule
    }
    var modeTitle: String { WidgetStore.modeTitle(mode.rawValue) }

    var startedAt: Date? { connected ? snapshot?.startedAt : nil }
    var sample: WidgetStore.Snapshot.Sample? { connected ? snapshot?.samples.last : nil }
    var totals: WidgetStore.Snapshot.Totals? { connected ? snapshot?.totals : nil }

    var quota: (usedFraction: Double, remaining: Int64)? {
        let feed = connected ? snapshot?.activeFeedID.flatMap { id in config.feeds.first { $0.id == id } } : config.activeFeed
        let meta = feed?.meta
        guard let meta, let total = meta.totalBytes, total > 0,
              meta.uploadBytes != nil || meta.downloadBytes != nil else { return nil }
        let afterDownload = max(0, total - max(0, meta.downloadBytes ?? 0))
        let remaining = max(0, afterDownload - max(0, meta.uploadBytes ?? 0))
        return (1 - Double(remaining) / Double(total), remaining)
    }
}

private struct StatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> StatusEntry {
        StatusEntry(date: .now, snapshot: nil, config: WidgetStore.Config())
    }

    func getSnapshot(in context: Context, completion: @escaping (StatusEntry) -> Void) {
        completion(current())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<StatusEntry>) -> Void) {
        let entry = current()
        let interval: TimeInterval = (entry.connected || entry.busy) ? 3 * 60 : 15 * 60
        completion(Timeline(entries: [entry], policy: .after(entry.date.addingTimeInterval(interval))))
    }

    private func current() -> StatusEntry {
        let (snapshot, config) = WidgetStore.load()
        return StatusEntry(date: .now, snapshot: snapshot, config: config)
    }
}

private struct StatusView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme

    let entry: StatusEntry

    private var accent: Color { colorScheme == .dark ? Color(red: 0.65, green: 0.74, blue: 1) : .widgetCobalt }
    private var green: Color { colorScheme == .dark ? .widgetMint : Color(red: 0.09, green: 0.44, blue: 0.29) }
    private var statusColor: Color { entry.connected ? green : .secondary }

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular: circular
            case .accessoryRectangular: rectangular
            case .systemMedium: medium
            default: small
            }
        }
        .containerBackground(for: .widget) {
            if family == .accessoryCircular || family == .accessoryRectangular {
                Color.clear
            } else {
                colorScheme == .dark ? Color(red: 0.14, green: 0.16, blue: 0.19) : Color(red: 0.99, green: 0.99, blue: 1)
            }
        }
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                FlyxBrandMark(color: accent).frame(width: 23, height: 23)
                Spacer(minLength: 0)
                statusPill(withTimer: true)
            }
            Spacer(minLength: 0)
            nodeName
            Button(intent: CycleRoutingModeIntent()) {
                badge("\(entry.engine) · \(entry.modeTitle)", symbol: entry.mode.symbol)
            }
            .buttonStyle(.plain)
            .accessibilityHint("循环切换规则、全局、直连")
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                toggleButton(compact: entry.connected)
                if entry.connected {
                    Button(intent: RefreshWidgetIntent()) {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("↑ \(WidgetTraffic.rate(entry.sample?.uploadedBytes))")
                            Text("↓ \(WidgetTraffic.rate(entry.sample?.downloadedBytes))")
                        }
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("刷新流量")
                }
            }
        }
        #if targetEnvironment(simulator)
        .widgetURL(ToggleProxyIntent.simulatorURL)
        #endif
    }

    private var medium: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                FlyxBrandMark(color: accent).frame(width: 23, height: 23)
                Text("FlyxMesh").font(.subheadline.weight(.bold))
                Spacer(minLength: 0)
                connectionTimer
                statusPill()
                toggleButton(compact: true)
            }
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    nodeName
                    badge(entry.engine)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(spacing: 3) {
                    if entry.connected {
                        Button(intent: RefreshWidgetIntent()) {
                            WidgetTraffic(
                                upload: entry.sample?.uploadedBytes, download: entry.sample?.downloadedBytes,
                                totalUp: entry.totals?.uploadedBytes, totalDown: entry.totals?.downloadedBytes,
                                accent: accent
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("刷新流量")
                    }
                    if let quota = entry.quota {
                        HStack(spacing: 4) {
                            Text(quota.remaining == 0 ? "流量已用尽" : "剩余 \(WidgetTraffic.amount(quota.remaining))")
                                .font(.system(size: 9, weight: .medium))
                                .lineLimit(1)
                            ProgressView(value: quota.usedFraction)
                                .tint(quota.remaining == 0 ? .red : quota.usedFraction >= 0.9 ? .orange : accent)
                                .accessibilityLabel("已用订阅流量")
                        }
                        .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .frame(maxHeight: .infinity)
            WidgetModePicker(selected: entry.mode, accent: accent)
        }
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: entry.connected ? "checkmark.shield" : "shield")
                    .font(.system(size: 15, weight: .medium))
                    .widgetAccentable()
                Text(entry.modeTitle).font(.system(size: 10, weight: .semibold))
                FlyxRouteLabel(name: entry.nodeName, size: 8)
                    .font(.system(size: 8))
                    .lineLimit(1)
            }
            .padding(6)
        }
        .accessibilityLabel("FlyxMesh · \(entry.status) · \(entry.nodeName) · \(entry.modeTitle)")
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("FlyxMesh · \(entry.status)", systemImage: entry.connected ? "checkmark.shield" : "shield")
                .font(.caption.weight(.bold))
                .widgetAccentable()
            nodeName
            Text("\(entry.engine) · \(entry.modeTitle)").font(.caption2)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var connectionTimer: some View {
        if let startedAt = entry.startedAt {
            Text(startedAt, style: .timer)
                .font(.caption2.monospacedDigit())
                .multilineTextAlignment(.center)
                .frame(minWidth: 28, idealWidth: 34, maxWidth: 42)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityLabel("连接时长")
        }
    }

    private func statusPill(withTimer: Bool = false) -> some View {
        HStack(spacing: 3) {
            Circle().fill(statusColor).frame(width: 4, height: 4)
            Text(entry.status).font(.caption2.weight(.semibold)).fixedSize()
            if withTimer { connectionTimer }
        }
        .foregroundStyle(statusColor)
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background(statusColor.opacity(0.12), in: Capsule())
    }

    private var nodeName: some View {
        FlyxRouteLabel(name: entry.nodeName)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func badge(_ title: String, symbol: String? = nil) -> some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol) }
            Text(title)
        }
        .font(.caption2.weight(.medium))
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .foregroundStyle(accent)
        .background(accent.opacity(0.10), in: Capsule())
    }

    private func toggleButton(compact: Bool) -> some View {
        Group {
            #if targetEnvironment(simulator)
            if family == .systemSmall {
                toggleLabel(compact: compact)
            } else {
                Link(destination: ToggleProxyIntent.simulatorURL) { toggleLabel(compact: compact) }
            }
            #elseif compiler(>=6.4)
            if #available(iOS 27, *) {
                Button(intent: BackgroundToggleProxyIntent()) { toggleLabel(compact: compact) }
            } else {
                Button(intent: ToggleProxyIntent()) { toggleLabel(compact: compact) }
            }
            #else
            Button(intent: ToggleProxyIntent()) { toggleLabel(compact: compact) }
            #endif
        }
        .buttonStyle(.plain)
        .disabled(entry.busy)
        .accessibilityLabel(entry.connected ? "断开代理" : "连接代理")
    }

    private func toggleLabel(compact: Bool) -> some View {
        let tone = entry.connected ? green : accent
        return HStack(spacing: 4) {
            Image(systemName: "power")
            if !compact { Text(entry.connected ? "断开" : "连接") }
        }
        .font(.caption.weight(.semibold))
        .frame(minWidth: 24, maxWidth: compact ? 28 : .infinity)
        .padding(.vertical, 4)
        .foregroundStyle(tone)
        .background(tone.opacity(0.14), in: Capsule())
    }
}

extension Color {
    static var widgetCobalt: Self { Color(red: 0.145, green: 0.337, blue: 0.776) }
    static var widgetMint: Self { Color(red: 0.518, green: 0.843, blue: 0.675) }
}

struct WidgetModePicker: View {
    let selected: WidgetRoutingMode
    let accent: Color

    var body: some View {
        HStack(spacing: 4) {
            ForEach(WidgetRoutingMode.allCases, id: \.self) { mode in
                Button(intent: SetRoutingModeIntent(mode: mode)) {
                    Label(WidgetStore.modeTitle(mode.rawValue), systemImage: mode.symbol)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(selected == mode ? Color.white : .primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(selected == mode ? Color.widgetCobalt : accent.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected == mode ? .isSelected : [])
            }
        }
    }
}

struct WidgetTraffic: View {
    let upload: Int64?
    let download: Int64?
    let totalUp: Int64?
    let totalDown: Int64?
    let accent: Color

    var body: some View {
        HStack(spacing: 6) {
            metric("↓", rate: download, total: totalDown)
            metric("↑", rate: upload, total: totalUp)
        }
    }

    private func metric(_ arrow: String, rate: Int64?, total: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("\(arrow) \(Self.rate(rate))")
                .font(.caption2.monospacedDigit().weight(.bold))
                .foregroundStyle(accent)
            Text("\(arrow) \(Self.amount(total))")
                .font(.system(size: 9, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func rate(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "0 KB/s" }
        return amount(bytes) + "/s"
    }

    static func amount(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }
}
