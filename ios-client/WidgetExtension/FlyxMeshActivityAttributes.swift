import ActivityKit
import Foundation

struct FlyxMeshActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        let connected: Bool
        let nodeName: String
        let engineTitle: String
        let mode: String
        let upBytesPerSec: Int64
        let downBytesPerSec: Int64
        let totalUpBytes: Int64
        let totalDownBytes: Int64
        let startedAt: Date?
    }
}
