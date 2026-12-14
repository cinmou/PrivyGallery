#if !targetEnvironment(macCatalyst)
import AppIntents
import SwiftUI
import WidgetKit

/// iOS 18 控制中心按钮（同时可用于锁屏底部快捷按钮与操作按钮）。
struct QuickEntryControlWidget: ControlWidget {
    let kind = "com.cinmouice.MediaVault.QuickEntryControl"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: kind) {
            ControlWidgetButton(action: ControlCenterSpaceLaunchIntent()) {
                Label("快速打开", systemImage: "photo.on.rectangle.angled")
            }
        }
        .displayName("快捷入口")
        .description("快速打开私影相册。")
    }
}
#endif
