import ActivityKit
import FlyxMeshKit
import Foundation
#if !targetEnvironment(simulator)
import NetworkExtension
#endif

@MainActor
final class LiveActivityManager {
    static let preferenceKey = "liveActivityEnabled"

    private var lastState: FlyxMeshActivityAttributes.ContentState?
    private var lastUpdate = ContinuousClock.now
    private var requestedSession: Date?

    func synchronize(_ snapshot: TunnelSnapshot, enabled: Bool) async {
        let activities = Activity<FlyxMeshActivityAttributes>.activities
        if !enabled || snapshot.state == .stopped || snapshot.state == .failed {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            lastState = nil
            requestedSession = nil
            return
        }

        guard snapshot.state == .running, let startedAt = snapshot.startedAt else { return }
        let content = snapshot.activityContent
        let now = ContinuousClock.now
        let mustUpdate = lastState.map {
            $0.startedAt != content.state.startedAt || $0.mode != content.state.mode ||
                $0.nodeName != content.state.nodeName || $0.engineTitle != content.state.engineTitle
        } ?? true
        guard mustUpdate || lastUpdate.duration(to: now) >= .seconds(2) else { return }
        lastUpdate = now
        lastState = content.state

        if !activities.isEmpty {
            requestedSession = startedAt
            for activity in activities {
                await activity.updateTraffic(content, sampledAt: snapshot.updatedAt)
            }
        } else if requestedSession != startedAt, Self.requestActivity(content) {
            requestedSession = startedAt
        }
    }

    private static func requestActivity(_ content: ActivityContent<FlyxMeshActivityAttributes.ContentState>) -> Bool {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        do {
            _ = try Activity.request(attributes: FlyxMeshActivityAttributes(), content: content)
            return true
        } catch {
            // Authorization or foreground status can change while making the request.
            return false
        }
    }

    #if !targetEnvironment(simulator)
    static func startFromConnectionIntent(_ session: NETunnelProviderSession) async {
        guard UserDefaults.standard.object(forKey: preferenceKey) as? Bool != false,
              ActivityAuthorizationInfo().areActivitiesEnabled, let shared = try? SharedStore() else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        repeat {
            guard !Task.isCancelled, Activity<FlyxMeshActivityAttributes>.activities.isEmpty else { return }
            if session.status == .connected, let snapshot = try? shared.loadSnapshot(), snapshot.state == .running {
                if UserDefaults.standard.object(forKey: preferenceKey) as? Bool != false {
                    _ = requestActivity(snapshot.activityContent)
                }
                return
            }
            if session.status == .disconnecting { return }
            try? await Task.sleep(for: .milliseconds(250))
        } while ContinuousClock.now < deadline
    }
    #endif
}
