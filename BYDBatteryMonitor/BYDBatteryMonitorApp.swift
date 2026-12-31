import SwiftUI

@main
struct BYDBatteryMonitorApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var didEnterBackground: Bool = false

    private var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    var body: some Scene {
        WindowGroup {
            if isRunningUnitTests {
                Text("BYDBatteryMonitor XCTest Host")
            } else {
                ContentView()
                    .environment(\.locale, Locale(identifier: "zh-Hans"))
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard !isRunningUnitTests else { return }
            switch newPhase {
            case .active:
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
