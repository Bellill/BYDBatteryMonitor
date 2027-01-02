import SwiftUI
import WidgetKit

@main
struct BYDBatteryMonitorApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var didEnterBackground: Bool = false

    private var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    init() {
        BackgroundBLERefreshBridge.shared.refreshHandler = { targetDeviceId in
            await BYDBatteryBLEManager.shared.performSilentWidgetRefresh(targetDeviceId: targetDeviceId)
        }
    }

    var body: some Scene {
        WindowGroup {
            if isRunningUnitTests {
                Text("BYDBatteryMonitor XCTest Host")
            } else {
                ContentView()
                    .environment(\.locale, Locale(identifier: "zh-Hans"))
                    .onAppear {
                        SharedSnapshotStore.ensureUnlockedFileProtectionAndReloadWidget()
                    }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard !isRunningUnitTests else { return }
            switch newPhase {
            case .active:
                if didEnterBackground || !BYDBatteryBLEManager.shared.isForegroundActive {
                    didEnterBackground = false
                    BYDBatteryBLEManager.shared.handleScenePhase(
                        isActive: true,
                        isRiding: RidingManager.shared.isRecording
                    )
                }
                ChargingAndCareManager.shared.refreshNotificationAuthStatus()

            case .background:
                didEnterBackground = true
                SharedSnapshotStore.ensureUnlockedFileProtectionAndReloadWidget()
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
