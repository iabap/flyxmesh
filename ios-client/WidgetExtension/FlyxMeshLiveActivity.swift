import ActivityKit
import SwiftUI
import WidgetKit

struct FlyxMeshLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FlyxMeshActivityAttributes.self) { context in
            banner(context.state)
                .activityBackgroundTint(Color(red: 0.09, green: 0.12, blue: 0.18))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 4) {
                        brand
                        node(state)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 4) {
                        timer(state)
                        Text("↑ \(WidgetTraffic.rate(state.upBytesPerSec))")
                        Text("↓ \(WidgetTraffic.rate(state.downBytesPerSec))")
                    }
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.widgetMint)
                    .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    modePicker(state)
                }
            } compactLeading: {
                HStack(spacing: 3) {
                    FlyxBrandMark(color: .widgetMint).frame(width: 19, height: 19)
                    if state.connected {
                        Text(WidgetStore.nodeFlag(state.nodeName)).font(.caption2)
                    }
                }
                .accessibilityLabel(state.connected ? "FlyxMesh 已连接" : "FlyxMesh 未连接")
            } compactTrailing: {
                Text("↓ \(WidgetTraffic.rate(state.downBytesPerSec))")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.widgetMint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
            } minimal: {
                FlyxBrandMark(color: .widgetMint).frame(width: 18, height: 18)
                    .accessibilityLabel("FlyxMesh")
            }
            .keylineTint(.widgetMint)
        }
    }

    private func banner(_ state: FlyxMeshActivityAttributes.ContentState) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                brand
                Spacer()
                timer(state)
            }
            HStack(spacing: 12) {
                node(state).frame(maxWidth: .infinity, alignment: .leading)
                WidgetTraffic(upload: state.upBytesPerSec, download: state.downBytesPerSec,
                              totalUp: state.totalUpBytes, totalDown: state.totalDownBytes, accent: .widgetMint)
            }
            modePicker(state)
        }
        .padding(13)
        .environment(\.colorScheme, .dark)
    }

    private var brand: some View {
        HStack(spacing: 5) {
            FlyxBrandMark(color: .widgetMint).frame(width: 19, height: 19)
            Text("FlyxMesh").font(.subheadline.weight(.bold))
        }
    }

    private func node(_ state: FlyxMeshActivityAttributes.ContentState) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(WidgetStore.flaggedNodeName(state.nodeName)).font(.caption.weight(.semibold)).lineLimit(1)
            Text(state.engineTitle)
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .foregroundStyle(Color.widgetMint)
                .background(Color.widgetMint.opacity(0.12), in: Capsule())
        }
    }

    @ViewBuilder
    private func timer(_ state: FlyxMeshActivityAttributes.ContentState) -> some View {
        if let startedAt = state.startedAt {
            Text(startedAt, style: .timer)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
                .accessibilityLabel("连接时长")
        }
    }

    private func modePicker(_ state: FlyxMeshActivityAttributes.ContentState) -> some View {
        WidgetModePicker(selected: WidgetRoutingMode(rawValue: state.mode) ?? .rule, accent: .widgetMint)
    }
}
