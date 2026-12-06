import SwiftUI
import WidgetKit

struct FlyxMeshStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FlyxMeshStatus", provider: StatusProvider()) { entry in
            StatusView(entry: entry)
        }
        .configurationDisplayName("FlyxMesh")
        .description("查看代理状态、当前节点和订阅流量，在主屏幕快速连接。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

private struct StatusEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetStore.Snapshot?
    let config: WidgetStore.Config

    var connected: Bool { snapshot?.state == .running }
    var busy: Bool { snapshot?.state == .starting || snapshot?.state == .stopping }

    var status: String {
        switch snapshot?.state {
        case .running: "已连接"
        case .starting: "连接中"
        case .stopping: "断开中"
        default: "未连接"
        }
    }

    var nodeName: String {
        if connected, let name = snapshot?.activeNodeName { return name }
        if let feed = config.activeFeed, let name = config.selectedGroup,
           config.hasGroup(name, in: feed) { return name }
        return config.activeProfile?.name ?? "未选择节点"
    }

    var engineAndMode: String {
        let engine = connected ? snapshot?.engine ?? config.engine : config.engine
        let mode = connected ? snapshot?.mode ?? config.mode : config.mode
        return "\(WidgetStore.engineShortTitle(engine)) · \(WidgetStore.modeTitle(mode))"
    }

    var sample: WidgetStore.Snapshot.Sample? {
        guard connected, let latest = snapshot?.samples.last, date.timeIntervalSince(latest.date) < 15 else { return nil }
        return latest
    }

    var quota: (usedFraction: Double, remainingGB: Double)? {
        let feed = connected ? snapshot?.activeFeedID.flatMap { id in config.feeds.first { $0.id == id } } : config.activeFeed
        let meta = feed?.meta
        guard let meta, let total = meta.totalBytes, total > 0 else { return nil }
        let used = Double(max(0, meta.uploadBytes ?? 0)) + Double(max(0, meta.downloadBytes ?? 0))
        return (min(1, used / Double(total)), max(0, Double(total) - used) / 1_000_000_000)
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
        completion(Timeline(entries: [entry], policy: .after(entry.date.addingTimeInterval(5 * 60))))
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

    private var accent: Color { adaptive(0x2855B3, 0xA6BCFF) }
    private var green: Color { adaptive(0x18714A, 0x84D7AC) }
    private var surface: Color { adaptive(0xFCFCFD, 0x232831) }
    private var statusColor: Color { entry.connected ? green : .secondary }

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                circular
            case .accessoryRectangular:
                rectangular
            case .systemMedium:
                medium
            default:
                small
            }
        }
        .containerBackground(for: .widget) {
            if family == .accessoryCircular || family == .accessoryRectangular { Color.clear }
            else { surface }
        }
    }

    private var small: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                FlyxBrandMark(color: accent).frame(width: 26, height: 26)
                Spacer(minLength: 0)
                statusPill
            }
            Spacer(minLength: 0)
            nodeName
            engineCapsule
            Spacer(minLength: 0)
            #if targetEnvironment(simulator)
            toggleLabel
            #else
            toggleButton
            #endif
        }
        #if targetEnvironment(simulator)
        .widgetURL(ToggleProxyIntent.simulatorURL)
        #endif
    }

    private var medium: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    FlyxBrandMark(color: accent).frame(width: 24, height: 24)
                    Text("FlyxMesh").font(.subheadline.weight(.bold))
                }
                statusPill
                nodeName
                engineCapsule
                Spacer(minLength: 0)
                #if targetEnvironment(simulator)
                Link(destination: ToggleProxyIntent.simulatorURL) { toggleLabel }
                    .buttonStyle(.plain)
                #else
                toggleButton
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                rate("arrow.up", bytes: entry.sample?.uploadedBytes, tone: green)
                rate("arrow.down", bytes: entry.sample?.downloadedBytes, tone: accent)
                Spacer(minLength: 1)
                if let quota = entry.quota {
                    Text("剩余 \(quota.remainingGB, format: .number.precision(.fractionLength(0...1))) GB")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    ProgressView(value: quota.usedFraction)
                        .progressViewStyle(.linear)
                        .tint(accent)
                        .accessibilityLabel("已用订阅流量")
                } else {
                    Label("规则分流 · LAN 保护", systemImage: "checkmark.shield")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private var circular: some View {
        ZStack {
            AccessoryWidgetBackground()
            Circle().trim(from: 0, to: entry.connected ? 1 : 0.25)
                .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(3)
                .widgetAccentable()
            Image(systemName: entry.connected ? "checkmark.shield" : "shield")
                .font(.system(size: 23, weight: .medium))
            FlyxBrandMark(color: .primary).frame(width: 10, height: 10)
                .offset(y: entry.connected ? 13 : 0)
        }
        .accessibilityLabel("FlyxMesh · \(entry.status)")
    }

    private var rectangular: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("FlyxMesh · \(entry.status)", systemImage: entry.connected ? "checkmark.shield" : "shield")
                .font(.caption.weight(.bold))
                .widgetAccentable()
            nodeName
            Text(entry.engineAndMode).font(.caption2)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusPill: some View {
        HStack(spacing: 4) {
            Circle().fill(statusColor).frame(width: 5, height: 5)
            Text(entry.status).font(.caption2.weight(.semibold))
        }
        .foregroundStyle(statusColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(statusColor.opacity(0.12), in: Capsule())
    }

    private var nodeName: some View {
        Text(entry.nodeName)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var engineCapsule: some View {
        Text(entry.engineAndMode)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .foregroundStyle(accent)
            .background(accent.opacity(0.10), in: Capsule())
    }

    #if !targetEnvironment(simulator)
    private var toggleButton: some View {
        Group {
            #if compiler(>=6.4)
            if #available(iOS 27, *) {
                Button(intent: BackgroundToggleProxyIntent()) { toggleLabel }
            } else {
                Button(intent: ToggleProxyIntent()) { toggleLabel }
            }
            #else
            Button(intent: ToggleProxyIntent()) { toggleLabel }
            #endif
        }
        .buttonStyle(.plain)
        .disabled(entry.busy)
    }
    #endif

    private var toggleLabel: some View {
        let tone = entry.connected ? green : accent
        return Label(entry.connected ? "断开" : "连接", systemImage: "power")
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
            .foregroundStyle(tone)
            .background(tone.opacity(0.14), in: Capsule())
    }

    private func rate(_ symbol: String, bytes: Int64?, tone: Color) -> some View {
        let value = bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) + "/s" } ?? "—"
        return Label {
            Text(value).font(.caption.monospacedDigit().weight(.semibold)).lineLimit(1)
        } icon: {
            Image(systemName: symbol).font(.caption2.weight(.bold)).foregroundStyle(tone)
        }
    }

    private func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        let value = colorScheme == .dark ? dark : light
        return Color(red: Double(value >> 16) / 255,
                     green: Double((value >> 8) & 255) / 255,
                     blue: Double(value & 255) / 255)
    }
}
