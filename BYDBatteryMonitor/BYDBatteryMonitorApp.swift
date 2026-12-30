import SwiftUI

@main
struct BYDBatteryMonitorApp: App {
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                BYDBatteryBLEManager.shared.handleScenePhase(
                    isActive: true,
                    isRiding: RidingManager.shared.isRecording
                )
                ChargingAndCareManager.shared.refreshNotificationAuthStatus()
            } else if newPhase == .background {
                BYDBatteryBLEManager.shared.handleScenePhase(
                    isActive: false,
                    isRiding: RidingManager.shared.isRecording
                )
            }
        }
    }
}
