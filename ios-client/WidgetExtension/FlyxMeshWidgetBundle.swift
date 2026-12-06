import SwiftUI
import WidgetKit

@main
struct FlyxMeshWidgetBundle: WidgetBundle {
    var body: some Widget {
        FlyxMeshStatusWidget()
        FlyxMeshLiveActivity()
        if #available(iOS 18.0, *) {
            FlyxMeshToggleControl()
            FlyxMeshModeControl()
            FlyxMeshQuickActionControl()
        }
    }
}
