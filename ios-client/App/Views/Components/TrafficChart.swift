import Charts
import FlyxMeshKit
import SwiftUI
import UIKit

struct TrafficChart: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var expanded = false
    @State private var direction: Direction?
    @State private var review: Review?

    private struct Review {
        let samples: [TrafficSample]
        let index: Int
        var sample: TrafficSample { samples[index] }
    }

    private enum Direction: String, CaseIterable {
        case down = "下载", up = "上传"

        var color: Color { self == .down ? FlyxTheme.accent : FlyxTheme.good }
        var icon: String { self == .down ? "arrow.down" : "arrow.up" }
        func rate(_ sample: TrafficSample) -> Int64 {
            self == .down ? sample.downloadedBytes : sample.uploadedBytes
        }
    }

    var body: some View {
        if !store.tunnel.runtimeExists, let usage = store.tunnel.lastUsage {
            LastUsageView(usage: usage) { store.tunnel.clearLastUsage(usage) }
        } else {
            traffic
        }
    }

    private var traffic: some View {
        let samples = review?.samples ?? (store.tunnel.hasLiveUsage ? TrafficSample.chartWindow(in: store.tunnel.samples) : [])
        let selection = review?.sample
        return FlyxCard(spacing: 6) {
            let header = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout())
            header {
                FlyxSectionTitle(selection == nil ? "实时流量" : "流量回看")
                if !typeSize.isAccessibilitySize { Spacer() }
                if let selection {
                    Button {
                        review = nil
                    } label: {
                        HStack(spacing: 6) {
                            Text(time(selection))
                            Image(systemName: "arrow.uturn.backward.circle.fill")
                            Text("实时")
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(FlyxTheme.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        .padding(.vertical, typeSize.isAccessibilitySize ? 0 : -10)
                    }
                    .accessibilityLabel("返回实时速率")
                    .accessibilityValue(time(selection))
                } else if store.tunnel.isRunning, let first = samples.first, let last = samples.last, samples.count > 1 {
                    Text("近 \(Int(last.date.timeIntervalSince(first.date).rounded())) 秒")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(FlyxTheme.textMuted)
                }
            }
            .frame(minHeight: 24)
            if store.tunnel.isRunning {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                layout {
                    ForEach(Direction.allCases, id: \.self) { item in
                        metric(item, sample: selection ?? samples.last, peak: review?.samples.map(item.rate).max())
                    }
                }
                if samples.count >= 2 {
                    chart(samples, selection: selection)
                } else {
                    placeholder("等待流量数据")
                }
            } else {
                placeholder("连接后显示实时速率和本次用量")
            }
        }
        .onChange(of: store.tunnel.connectionStatus) {
            review = nil
            direction = nil
        }
        .onDisappear { review = nil }
    }

    private func time(_ sample: TrafficSample) -> String {
        sample.date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
    }

    private func placeholder(_ title: String) -> some View {
        Label(title, systemImage: "waveform.path.ecg")
            .font(.footnote)
            .foregroundStyle(FlyxTheme.textMuted)
    }

    private func metric(_ item: Direction, sample: TrafficSample?, peak: Int64?) -> some View {
        let focused = direction == item
        let detail: String
        if let peak {
            detail = "峰值 \(FlyxFormat.rate(peak))"
        } else if !store.tunnel.hasLiveUsage {
            detail = "本次 —"
        } else {
            let totals = store.tunnel.totals
            detail = "本次 \(FlyxFormat.bytes(item == .down ? totals.downloadedBytes : totals.uploadedBytes))"
        }
        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { direction = focused ? nil : item }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: item.icon)
                    Text(item.rawValue)
                    if focused { Image(systemName: "checkmark") }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(item.color)
                Text(sample.map { FlyxFormat.rate(item.rate($0)) } ?? "—")
                    .font(.system(.title3, design: .rounded, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(detail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(FlyxTheme.textMuted)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(item.color.opacity(focused ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(focused ? .isSelected : [])
        .accessibilityHint(focused ? "显示上传和下载曲线" : "只看\(item.rawValue)曲线")
    }

    private func chart(_ samples: [TrafficSample], selection: TrafficSample?) -> some View {
        let series = direction.map { [$0] } ?? Direction.allCases
        let peak = series.map { item in samples.map(item.rate).max() ?? 0 }.max() ?? 0
        let current = selection ?? samples[samples.count - 1]
        let summary = series.map { "\($0.rawValue) \(FlyxFormat.rate($0.rate(current)))" }.joined(separator: "，")
        return Chart {
            ForEach(series, id: \.self) { item in
                ForEach(samples) { sample in
                    AreaMark(x: .value("时间", sample.date), y: .value("速率", item.rate(sample)),
                             series: .value("方向", item.rawValue), stacking: .unstacked)
                        .foregroundStyle(.linearGradient(colors: [item.color.opacity(0.22), item.color.opacity(0.01)],
                                                        startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("时间", sample.date), y: .value("速率", item.rate(sample)),
                             series: .value("方向", item.rawValue))
                        .foregroundStyle(item.color)
                        .lineStyle(StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                }
                if let selection {
                    PointMark(x: .value("时间", selection.date), y: .value("速率", item.rate(selection)))
                        .foregroundStyle(item.color)
                        .symbolSize(34)
                }
            }
            if let selection {
                RuleMark(x: .value("时间", selection.date))
                    .foregroundStyle(FlyxTheme.textMuted)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartXScale(domain: samples[0].date...samples[samples.count - 1].date,
                     range: .plotDimension(startPadding: 0, endPadding: 0))
        .chartYScale(domain: 0...max(1024, Double(peak) * 1.12))
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { item in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.65, dash: [3, 3])).foregroundStyle(FlyxTheme.hairline)
                AxisValueLabel {
                    if let count = item.as(Double.self), count > 0, count < Double(Int64.max) {
                        Text(FlyxFormat.rate(Int64(count)))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(FlyxTheme.textMuted)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear.preference(key: TrafficPlotBounds.self, value: proxy.plotFrame.map { geometry[$0] } ?? .zero)
            }
        }
        .allowsHitTesting(false)
        .overlayPreferenceValue(TrafficPlotBounds.self) { bounds in
            TrafficGestureSurface { x, toggle in
                guard bounds.width > 0, let first = samples.first, let last = samples.last else { return }
                let position = min(1, max(0, (x - bounds.minX) / bounds.width))
                let date = first.date.addingTimeInterval(last.date.timeIntervalSince(first.date) * position)
                guard let index = samples.indices.min(by: {
                    abs(samples[$0].date.timeIntervalSince(date)) < abs(samples[$1].date.timeIntervalSince(date))
                }) else { return }
                if selection?.date != samples[index].date {
                    review = Review(samples: samples, index: index)
                } else if toggle {
                    review = nil
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("最近\(direction?.rawValue ?? "上传和下载")速率")
        .accessibilityValue("\(selection == nil ? "实时" : "回看") \(time(current))，\(summary)")
        .accessibilityHint("上下轻扫可逐点回看，轻点两下切换实时速率和回看")
        .accessibilityAdjustableAction { change in
            let last = samples.count - 1
            let index = review?.index ?? last
            switch change {
            case .increment: review = index == last ? nil : Review(samples: samples, index: index + 1)
            case .decrement: review = Review(samples: samples, index: max(0, index - 1))
            @unknown default: break
            }
        }
        .accessibilityAction { review = selection == nil ? Review(samples: samples, index: samples.count - 1) : nil }
        .frame(height: expanded ? 116 : 78)
    }
}

private struct LastUsageView: View {
    let usage: SessionUsage
    let clear: () -> Void

    private var stamp: String {
        var format = Date.FormatStyle.dateTime.hour(.twoDigits(amPM: .omitted)).minute().second()
        if !Calendar.current.isDateInToday(usage.measuredAt) {
            format = format.month(.twoDigits).day(.twoDigits)
        }
        return "统计至 " + usage.measuredAt.formatted(format)
    }

    private var duration: String {
        let s = usage.seconds
        return String(format: "%02ld:%02ld:%02ld", s / 3600, s / 60 % 60, s % 60)
    }

    var body: some View {
        FlyxCard(spacing: 12) {
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        FlyxSectionTitle("上次连接")
                        Spacer()
                        measured
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 6) {
                        FlyxSectionTitle("上次连接")
                        measured
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: clear) {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(FlyxTheme.textMuted)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("清除上次连接用量")
                .padding(.trailing, -10)
                .padding(.vertical, -8)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) { values(inRows: false) }
                VStack(alignment: .leading, spacing: 10) { values(inRows: true) }
            }
            GeometryReader { area in
                ZStack(alignment: .leading) {
                    usage.totals.uploadedBytes > 0 ? FlyxTheme.good : FlyxTheme.inset
                    FlyxTheme.accent.frame(width: area.size.width * usage.downloadFraction)
                }
                .clipShape(Capsule())
            }
            .frame(height: 5)
            .accessibilityHidden(true)
            Text("仅统计本机用量，订阅计费以服务商为准。")
                .font(.caption)
                .foregroundStyle(FlyxTheme.textMuted)
        }
    }

    private var measured: some View {
        Text(stamp).font(.caption.monospacedDigit()).foregroundStyle(FlyxTheme.textMuted)
    }

    @ViewBuilder private func values(inRows: Bool) -> some View {
        field("下载", FlyxFormat.bytes(usage.totals.downloadedBytes), FlyxTheme.accent, inRows)
        if !inRows { Spacer(minLength: 0) }
        field("上传", FlyxFormat.bytes(usage.totals.uploadedBytes), FlyxTheme.good, inRows)
        if !inRows { Spacer(minLength: 0) }
        field("统计时长", duration, FlyxTheme.textMuted, inRows)
    }

    private func field(_ title: String, _ value: String, _ color: Color, _ inRow: Bool) -> some View {
        let label = Text(title).font(.caption.weight(.semibold)).foregroundStyle(color)
        let amount = Text(value)
            .font(.system(.headline, design: .rounded, weight: .semibold)).monospacedDigit()
        return Group {
            if inRow {
                ViewThatFits(in: .horizontal) {
                    HStack { label; Spacer(); amount }
                    VStack(alignment: .leading, spacing: 3) { label; amount }
                }
            } else {
                VStack(alignment: .leading, spacing: 3) { label; amount }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct TrafficPlotBounds: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}

/// Decide the direction before recognizing a drag so the enclosing ScrollView keeps vertical pans.
private struct TrafficGestureSurface: UIViewRepresentable {
    let select: (CGFloat, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(select: select) }

    func makeUIView(context: Context) -> UIView {
        let surface = UIView()
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = false
        surface.addGestureRecognizer(pan)
        surface.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:))))
        return surface
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.select = select
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var select: (CGFloat, Bool) -> Void

        init(select: @escaping (CGFloat, Bool) -> Void) { self.select = select }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y) * 1.25
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            otherGestureRecognizer.view is UIScrollView
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard [.began, .changed, .ended].contains(gesture.state) else { return }
            select(gesture.location(in: gesture.view).x, false)
        }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            select(gesture.location(in: gesture.view).x, true)
        }
    }
}
