import Charts
import FlyxMeshKit
import SwiftUI

struct TrafficChart: View {
    let samples: [TrafficSample]
    let running: Bool

    private var display: [TrafficSample] { Array(samples.suffix(60)) }

    private var domain: ClosedRange<Double> {
        0...max(1024, Double(display.map { max($0.uploadedBytes, $0.downloadedBytes) }.max() ?? 0) * 1.15)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    FlyxSectionTitle("实时流量")
                    Spacer(minLength: 12)
                    if running { rates }
                }
                VStack(alignment: .leading, spacing: 6) {
                    FlyxSectionTitle("实时流量")
                    if running {
                        rate("下载", bytes: display.last?.downloadedBytes, color: FlyxTheme.accent)
                        rate("上传", bytes: display.last?.uploadedBytes, color: FlyxTheme.good)
                    }
                }
            }
            if running { chart }
            else {
                Text("连接后显示实时速率")
                    .font(.caption)
                    .foregroundStyle(FlyxTheme.textMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(FlyxTheme.pageGutter)
        .flyxCardSurface()
    }

    private var rates: some View {
        HStack(spacing: 10) {
            rate("下载", bytes: display.last?.downloadedBytes, color: FlyxTheme.accent)
            rate("上传", bytes: display.last?.uploadedBytes, color: FlyxTheme.good)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var chart: some View {
        ZStack {
            Chart(display) { sample in
                AreaMark(x: .value("时间", sample.date), y: .value("速率", sample.downloadedBytes),
                         series: .value("方向", "下载"), stacking: .unstacked)
                    .foregroundStyle(FlyxTheme.accent.opacity(0.12))
                AreaMark(x: .value("时间", sample.date), y: .value("速率", sample.uploadedBytes),
                         series: .value("方向", "上传"), stacking: .unstacked)
                    .foregroundStyle(FlyxTheme.good.opacity(0.13))
                LineMark(x: .value("时间", sample.date), y: .value("速率", sample.downloadedBytes),
                         series: .value("方向", "下载"))
                    .foregroundStyle(FlyxTheme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 1.75))
                LineMark(x: .value("时间", sample.date), y: .value("速率", sample.uploadedBytes),
                         series: .value("方向", "上传"))
                    .foregroundStyle(FlyxTheme.good)
                    .lineStyle(StrokeStyle(lineWidth: 1.4))
            }
            .chartYScale(domain: domain)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { item in
                    AxisGridLine().foregroundStyle(FlyxTheme.hairline)
                    AxisValueLabel {
                        if display.count >= 2, let count = item.as(Double.self), count > 0 {
                            Text(FlyxFormat.rate(Int64(count)))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(FlyxTheme.textMuted)
                        }
                    }
                }
            }
            .accessibilityLabel("最近一分钟上传和下载速率")
            if display.count < 2 {
                Text("等待流量数据")
                    .font(.caption2)
                    .padding(6)
                    .background(FlyxTheme.inset)
                    .foregroundStyle(FlyxTheme.textMuted)
            }
        }
        .frame(height: 76)
    }

    private func rate(_ title: String, bytes: Int64?, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(title)
            Text(bytes.map(FlyxFormat.rate) ?? "—")
                .monospacedDigit()
                .fontWeight(.semibold)
                .foregroundStyle(FlyxTheme.textPrimary)
        }
        .font(.caption2)
        .foregroundStyle(FlyxTheme.textMuted)
        .accessibilityElement(children: .combine)
    }
}
