#if canImport(ActivityKit)
import ActivityKit
import FlyxMeshKit
import Foundation

extension TunnelSnapshot {
    var activityContent: ActivityContent<FlyxMeshActivityAttributes.ContentState> {
        let sample = samples.last
        let state = FlyxMeshActivityAttributes.ContentState(
            connected: self.state == .running,
            nodeName: String((activeNodeName ?? "未选择节点").prefix(80)),
            engineTitle: engine.shortTitle,
            mode: mode.rawValue,
            upBytesPerSec: sample?.uploadedBytes ?? 0,
            downBytesPerSec: sample?.downloadedBytes ?? 0,
            totalUpBytes: totals.uploadedBytes,
            totalDownBytes: totals.downloadedBytes,
            startedAt: startedAt
        )
        return ActivityContent(state: state, staleDate: updatedAt.addingTimeInterval(10))
    }
}

extension Activity where Attributes == FlyxMeshActivityAttributes {
    func updateTraffic(_ content: ActivityContent<ContentState>, sampledAt: Date) async {
        if #available(iOS 17.2, *) {
            await update(content, timestamp: sampledAt)
        } else {
            await update(content)
        }
    }
}
#endif
