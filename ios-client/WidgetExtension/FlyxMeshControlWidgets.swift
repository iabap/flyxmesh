import SwiftUI
import WidgetKit

@available(iOS 18.0, *)
struct FlyxMeshToggleControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "io.flyxmesh.ios.control.toggle", provider: ValueProvider()) { value in
            ControlWidgetToggle(isOn: value.isConnected, action: ToggleProxyControlIntent()) {
                Label("FlyxMesh", systemImage: value.isConnected ? "bolt.shield.fill" : "shield")
                    .controlWidgetActionHint(value.isConnected ? "断开连接" : "连接代理")
            } valueLabel: { _ in
                Text(value.label)
            }
            .tint(.blue)
        }
        .displayName("FlyxMesh 连接")
        .description("连接或断开代理。")
    }

    struct Value {
        let isConnected: Bool
        let label: String
    }

    struct ValueProvider: ControlValueProvider {
        let previewValue = Value(isConnected: true, label: "FlyxMesh")

        func currentValue() async throws -> Value {
            let (snapshot, _) = WidgetStore.load()
            let connected = snapshot?.effectiveState() == .running
            let name = snapshot?.activeNodeName.map(WidgetStore.flaggedNodeName)
            return Value(isConnected: connected, label: connected ? name ?? "已连接" : "未连接")
        }
    }
}

@available(iOS 18.0, *)
struct FlyxMeshModeControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: "io.flyxmesh.ios.control.mode", provider: ValueProvider()) { value in
            ControlWidgetButton(action: ModeControlIntent(action: value.action)) {
                Label(value.mode.longTitle, systemImage: value.mode.symbol)
                    .controlWidgetActionHint("切换分流模式")
            }
            .tint(.blue)
        }
        .displayName("FlyxMesh 分流")
        .description("循环切换或设为指定的分流模式。")
    }

    struct Value {
        let action: ModeControlAction
        let mode: WidgetRoutingMode
    }

    struct ValueProvider: AppIntentControlValueProvider {
        func previewValue(configuration: ModeControlConfigurationIntent) -> Value {
            Value(action: configuration.action, mode: .rule)
        }

        func currentValue(configuration: ModeControlConfigurationIntent) async throws -> Value {
            let (snapshot, config) = WidgetStore.load()
            let mode = snapshot?.effectiveState() == .running ? snapshot?.mode ?? config.mode : config.mode
            return Value(action: configuration.action, mode: WidgetRoutingMode(rawValue: mode) ?? .rule)
        }
    }
}

@available(iOS 18.0, *)
struct FlyxMeshQuickActionControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: "io.flyxmesh.ios.control.quick",
                                      intent: QuickActionControlConfigurationIntent.self) { configuration in
            let destination = configuration.destination
            ControlWidgetButton(action: QuickActionControlIntent(destination: destination)) {
                Label(destination.title, systemImage: destination.symbol)
                    .controlWidgetActionHint(destination.title)
            }
            .tint(.blue)
        }
        .displayName("FlyxMesh 快捷入口")
        .description("打开概览、节点或连通检测。")
    }
}
