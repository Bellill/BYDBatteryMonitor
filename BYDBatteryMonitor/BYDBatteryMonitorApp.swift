import SwiftUI

@main
struct BYDBatteryMonitorApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var didEnterBackground: Bool = false

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                // 仅当真正从后台回到前台时才重新调度蓝牙会话，避免下拉通知栏/控制中心重置正在进行的分块读取
                if didEnterBackground {
                    didEnterBackground = false
                    BYDBatteryBLEManager.shared.handleScenePhase(
                        isActive: true,
                        isRiding: RidingManager.shared.isRecording
                    )
                }
                ChargingAndCareManager.shared.refreshNotificationAuthStatus()

            case .background:
                didEnterBackground = true
                BYDBatteryBLEManager.shared.handleScenePhase(
                    isActive: false,
                    isRiding: RidingManager.shared.isRecording
                )

            case .inactive:
                break

            @unknown default:
                break
            }
        }
    }
}
