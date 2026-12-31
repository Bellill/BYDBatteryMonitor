import XCTest
import CoreBluetooth
@testable import BYDBatteryMonitor

// MARK: - 0. MockBluetoothManager（模拟 BLE 发现/连接/通知/断线/超时/退避重连行为）
/// 说明：Mock 仅用于验证状态机与协议会话代码行为，不能替代真实比亚迪 BMS 硬件射频通信测试。
@MainActor
final class MockBluetoothManager {
    struct MockPeripheralDevice: Equatable {
        let id: UUID
        let name: String
        let rssi: Int
        let manufacturerData: Data?
        let exposesUARTService: Bool
    }

    private(set) var discoveredList: [MockPeripheralDevice] = []
    private(set) var activePeripheralID: UUID? = nil
    private(set) var isConnected: Bool = false
    private(set) var statusText: String = "未连接"
    private(set) var compatibilityError: String? = nil
    private(set) var reconnectDelaysRecorded: [TimeInterval] = []
    private(set) var sentCommands: [String] = []
    private(set) var decodedSnapshots: [(snapshot: BatterySnapshot, isFullPage: Bool)] = []

    var shouldFailNextConnect: Bool = false
    var isRideRecording: Bool = false
    private var reconnectAttemptCount: Int = 0

    let session = YadiF403PageSession()

    init() {
        session.autoPollInterval = nil
        session.onWriteCommand = { [weak self] data in
            if let str = String(data: data, encoding: .utf8) {
                self?.sentCommands.append(str)
            }
        }
        session.onSnapshotDecoded = { [weak self] snap, isFull in
            self?.reconnectAttemptCount = 0
            self?.decodedSnapshots.append((snap, isFull))
        }
    }

    func simulateDiscover(_ device: MockPeripheralDevice) {
        if let idx = discoveredList.firstIndex(where: { $0.id == device.id }) {
            discoveredList[idx] = device
        } else {
            discoveredList.append(device)
        }
    }

    func simulateConnect(to device: MockPeripheralDevice) {
        compatibilityError = nil
        session.stop()
        activePeripheralID = device.id

        if shouldFailNextConnect {
            isConnected = false
            statusText = "连接未成功"
            return
        }

        guard device.exposesUARTService else {
            isConnected = false
            compatibilityError = "“\(device.name)”未暴露 6E400001 串口服务"
            statusText = "设备协议不兼容"
            return
        }

        isConnected = true
        statusText = "已连接 \(device.name)"
        session.deviceId = device.id.uuidString
        session.deviceName = device.name
        session.batterySN = BYDBatteryBLEManager.extractPrintableSN(from: device.manufacturerData)
        session.currentMemorySnapshot = nil
        session.startReadingPage()
    }

    /// 模拟外设断连回调（验证旧外设延迟回调不会误杀当前新连接）
    func simulateDisconnectCallback(for peripheralID: UUID) {
        guard peripheralID == activePeripheralID else {
            return
        }
        isConnected = false
        session.stop()
        statusText = "已离开蓝牙范围"

        if isRideRecording {
            let delay = BYDBatteryBLEManager.computeReconnectBackoffSeconds(attempt: reconnectAttemptCount)
            reconnectAttemptCount += 1
            reconnectDelaysRecorded.append(delay)
        }
    }

    func simulateIncomingNotify(_ data: Data, from peripheralID: UUID) {
        guard isConnected, peripheralID == activePeripheralID else { return }
        session.didReceiveNotification(data)
    }
}

// MARK: - 1. BatteryStateManagerTests（蓝牙状态机、并发断连守卫、SN 隔离与退避重连）
@MainActor
final class BatteryStateManagerTests: XCTestCase {

    func testBluetoothUnavailableStateDistinguishesUnauthorizedAndPoweredOff() {
        // TC-BLE-04 & TC-BLE-05 (BUG-05 回归验证): 拒绝蓝牙权限与关闭系统蓝牙必须给出不同指引
        let unauthorized = BYDBatteryBLEManager.describeUnavailableBluetoothState(.unauthorized)
        XCTAssertTrue(unauthorized.status.contains("权限"), "权限被拒时必须明确提示权限未授权")
        XCTAssertTrue(unauthorized.log.contains("隐私"), "日志应引导用户前往系统隐私设置")

        let poweredOff = BYDBatteryBLEManager.describeUnavailableBluetoothState(.poweredOff)
        XCTAssertTrue(poweredOff.status.contains("未开启"))
        XCTAssertNotEqual(unauthorized.status, poweredOff.status)
    }

    func testMockBLELifecycleStaleDisconnectGuardAndExponentialBackoff() async {
        // TC-BLE-06, TC-BLE-09, TC-BLE-10 & TC-PROTO-08 (BUG-04 & BUG-10 回归验证)
        let mock = MockBluetoothManager()
        let idA = UUID()
        let idB = UUID()
        let idHeadset = UUID()

        let devA = MockBluetoothManager.MockPeripheralDevice(
            id: idA,
            name: "FD9Y0449",
            rssi: -58,
            manufacturerData: Data("R017739B24G9YA304499".utf8),
            exposesUARTService: true
        )
        let devB = MockBluetoothManager.MockPeripheralDevice(
            id: idB,
            name: "FD8820",
            rssi: -64,
            manufacturerData: nil,
            exposesUARTService: true
        )
        let incompatible = MockBluetoothManager.MockPeripheralDevice(
            id: idHeadset,
            name: "AirPods",
            rssi: -50,
            manufacturerData: nil,
            exposesUARTService: false
        )

        // 1) 重复扫描不产生重复条目
        mock.simulateDiscover(devA)
        mock.simulateDiscover(devA)
        XCTAssertEqual(mock.discoveredList.count, 1)

        // 2) 连接失败与不兼容设备拦截
        mock.shouldFailNextConnect = true
        mock.simulateConnect(to: devA)
        XCTAssertFalse(mock.isConnected)
        XCTAssertEqual(mock.statusText, "连接未成功")

        mock.shouldFailNextConnect = false
        mock.simulateConnect(to: incompatible)
        XCTAssertFalse(mock.isConnected)
        XCTAssertNotNil(mock.compatibilityError)

        // 3) 连接电池 A 后立即切换连接电池 B，此时收到电池 A 的延迟断连回调，B 连接不得被误杀
        mock.simulateConnect(to: devA)
        XCTAssertTrue(mock.isConnected)
        XCTAssertEqual(mock.session.batterySN, "R017739B24G9YA304499")

        mock.simulateConnect(to: devB)
        XCTAssertTrue(mock.isConnected)
        XCTAssertNil(mock.session.batterySN, "电池 B 无广播 SN，绝不能残留电池 A 的 SN")

        mock.simulateDisconnectCallback(for: idA)
        XCTAssertTrue(mock.isConnected, "已被淘汰的旧外设 A 异步断连回调不能断开当前活跃外设 B")

        // 4) 验证块读取超时 (1.25s) 自动转入排空保护状态
        try? await Task.sleep(nanoseconds: 1_450_000_000)
        XCTAssertTrue(mock.session.isSessionDraining, "超过 1.25s 未收到应答帧必须进入 3s 排空保护")

        // 5) 验证骑行模式连续断线时的指数退避重连序列 (1s, 2s, 4s, 8s, 16s, 30s)
        mock.isRideRecording = true
        for _ in 0..<6 {
            mock.simulateDisconnectCallback(for: idB)
        }
        XCTAssertEqual(mock.reconnectDelaysRecorded, [1.0, 2.0, 4.0, 8.0, 16.0, 30.0])
        mock.session.stop()
    }

    func testMultiBatteryProfileSwitchingIsolatesBatterySN() {
        // TC-BLE-08 (BUG-03 回归验证): 真实 BYDBatteryBLEManager 切换档案时 pageSession.batterySN 严格隔离
        let ble = BYDBatteryBLEManager.shared
        let profileA = BatteryDeviceProfile(
            deviceId: "QA-SN-BAT-A",
            bleRawName: "FD-A",
            customNickname: "主电A",
            batterySN: "R017739B24AAAA111111",
            ratedAh: 24.0,
            cellCount: 15,
            fullChargeRangeKm: 75.0,
            dailyCommuteRoundTripKm: 20.0,
            careState: LiFePO4CareState(),
            lastConnectedAt: Date()
        )
        let profileB = BatteryDeviceProfile(
            deviceId: "QA-SN-BAT-B",
            bleRawName: "FD-B",
            customNickname: "备电B",
            batterySN: nil,
            ratedAh: 20.0,
            cellCount: 15,
            fullChargeRangeKm: 60.0,
            dailyCommuteRoundTripKm: 15.0,
            careState: LiFePO4CareState(),
            lastConnectedAt: Date()
        )

        BatteryProfileStore.updateProfile(profileA, reloadWidget: false)
        BatteryProfileStore.updateProfile(profileB, reloadWidget: false)
        defer {
            ble.deleteBatteryProfile(profileA)
            ble.deleteBatteryProfile(profileB)
        }

        ble.switchViewingProfile(to: profileA)
        XCTAssertEqual(ble.pageSession.batterySN, "R017739B24AAAA111111")

        ble.switchViewingProfile(to: profileB)
        XCTAssertNil(ble.pageSession.batterySN, "切换到无 SN 的电池 B 后，pageSession.batterySN 必须清空为 nil")
    }
}

// MARK: - 2. BatteryRepositoryTests（充电账本防双倍记账、瞬时跳变拦截与骑行统计回退）
@MainActor
final class BatteryRepositoryTests: XCTestCase {

    func testOnlinePlugThenOvernightOfflineFullChargeProducesSingleRecord() {
        // TC-EXT-01 (BUG-06 核心回归验证): 插电在线看一眼 -> 离车隔夜充满 -> 次日 60B+124B 重连，只能记 1 笔账！
        let devId = "QA-LEDGER-OVERNIGHT"
        let intel = BatteryIntelligenceCenter.shared
        defer {
            for rec in intel.chargingRecords(for: devId) {
                intel.deleteChargingRecord(rec)
            }
            intel.removeAnchor(for: devId)
            BatteryProfileStore.deleteProfile(deviceId: devId)
        }

        let nightTime = Date().addingTimeInterval(-7 * 3600)
        let plugInSnap = BatterySnapshot(
            deviceId: devId, deviceName: "FD-QA", batterySN: nil,
            socExact: 30.0, socPercent: 30, sohPercent: 100.0,
            totalVoltage: 49.2, currentAmps: 4.0, // 在线充电中 (+4.0A)
            remainingAh: 7.2, ratedAh: 24.0,
            cellTempC: 22.0, mosTempC: 24.0, maxCellVoltage: 3.32, minCellVoltage: 3.31,
            hasHardwareFault: false, timestamp: nightTime
        )
        intel.processIncomingSnapshot(plugInSnap, isFullPage: true)
        XCTAssertEqual(intel.chargingRecords(for: devId).count, 0, "刚插电尚未结束，不应提前生成账单")

        // 7 小时后次日清晨充满静置重连：先收到 60B 快帧，0.5s 后收到 124B 整页帧
        let morningFast60 = BatterySnapshot(
            deviceId: devId, deviceName: "FD-QA", batterySN: nil,
            socExact: 100.0, socPercent: 100, sohPercent: 100.0,
            totalVoltage: 51.6, currentAmps: 0.0,
            remainingAh: 24.0, ratedAh: 24.0,
            cellTempC: 19.0, mosTempC: 19.5, maxCellVoltage: 3.44, minCellVoltage: 3.438,
            hasHardwareFault: false, timestamp: Date()
        )
        var morningFull124 = morningFast60
        morningFull124.cycleCount = 20
        morningFull124.cellCount = 15
        morningFull124.cellVoltages = Array(repeating: 3.440, count: 15)

        intel.processIncomingSnapshot(morningFast60, isFullPage: false)
        intel.processIncomingSnapshot(morningFull124, isFullPage: true)

        let records = intel.chargingRecords(for: devId)
        XCTAssertEqual(records.count, 1, "同一次隔夜充电绝不允许被 60B 和 124B 双倍记账")
        XCTAssertEqual(records.first?.chargedAh ?? 0, 16.8, accuracy: 0.05)

        // 同时验证跨度 70% (>=50%) 深充自动触发满电容量反推 (16.8Ah / 0.70 = 24.0Ah)
        let estCap = intel.latestEstimatedFullCapacityAh(for: devId)
        XCTAssertNotNil(estCap)
        XCTAssertEqual(estCap?.capacityAh ?? 0, 24.0, accuracy: 0.2)
    }

    func testInstantCoulombRecalibrationJumpIsRejectedAsFakeOfflineCharge() {
        // TC-EXT-02 (BUG-06 回归验证): 5 秒内 BMS 库仑计自校准向上跳变 +2.0Ah (隐含电流 1440A) 必须被过滤
        let devId = "QA-COULOMB-SPIKE"
        let intel = BatteryIntelligenceCenter.shared
        defer {
            for rec in intel.chargingRecords(for: devId) {
                intel.deleteChargingRecord(rec)
            }
            intel.removeAnchor(for: devId)
            BatteryProfileStore.deleteProfile(deviceId: devId)
        }

        let t0 = Date()
        let snap0 = BatterySnapshot(
            deviceId: devId, deviceName: "Spike", batterySN: nil,
            socExact: 50.0, socPercent: 50, sohPercent: 100.0,
            totalVoltage: 48.8, currentAmps: 0.0,
            remainingAh: 12.0, ratedAh: 24.0,
            cellTempC: 20.0, mosTempC: 20.0, maxCellVoltage: 3.26, minCellVoltage: 3.25,
            hasHardwareFault: false, timestamp: t0
        )
        let snap5SecLater = BatterySnapshot(
            deviceId: devId, deviceName: "Spike", batterySN: nil,
            socExact: 58.3, socPercent: 58, sohPercent: 100.0,
            totalVoltage: 48.9, currentAmps: 0.0,
            remainingAh: 14.0, ratedAh: 24.0, // 仅隔 5 秒跳增 2.0Ah
            cellTempC: 20.0, mosTempC: 20.0, maxCellVoltage: 3.26, minCellVoltage: 3.25,
            hasHardwareFault: false, timestamp: t0.addingTimeInterval(5.0)
        )

        intel.processIncomingSnapshot(snap0, isFullPage: false)
        intel.processIncomingSnapshot(snap5SecLater, isFullPage: false)
        XCTAssertEqual(intel.chargingRecords(for: devId).count, 0, "5 秒内的瞬时容量跳变违背物理充电倍率，不得记入充电账本")
    }

    func testDeletingRideSummaryRecalculatesLifetimeOdometerAndMaxSpeed() {
        // TC-RIDE-01 (BUG-08 回归验证): 删除误录行程后，生涯里程、次数、极速与爬升必须同步回退
        let ride = RidingManager.shared
        let backupSummaries = ride.rideSummaries
        let backupStats = ride.lifetimeStats
        defer {
            ride.rideSummaries = backupSummaries
            ride.lifetimeStats = backupStats
        }

        let normalTrip = RideSummary(
            id: UUID(),
            startTime: Date().addingTimeInterval(-7200),
            endTime: Date().addingTimeInterval(-5400),
            distanceKm: 10.0,
            elapsedSeconds: 1800,
            movingSeconds: 1600,
            maxSpeedKmh: 28.5,
            avgSpeedKmh: 20.0,
            climbMeters: 30.0,
            outdoorTempC: 18.0,
            startSOC: 80.0,
            endSOC: 66.0,
            consumedAh: 3.2
        )
        let driftedFakeTrip = RideSummary(
            id: UUID(),
            startTime: Date().addingTimeInterval(-3600),
            endTime: Date().addingTimeInterval(-3000),
            distanceKm: 25.0,
            elapsedSeconds: 600,
            movingSeconds: 600,
            maxSpeedKmh: 62.0,
            avgSpeedKmh: 45.0,
            climbMeters: 120.0,
            outdoorTempC: 18.0,
            startSOC: nil,
            endSOC: nil,
            consumedAh: nil
        )

        ride.rideSummaries = [driftedFakeTrip, normalTrip]
        ride.lifetimeStats.baseOdometerKm = 100.0
        ride.recalculateLifetimeStatsFromSummaries(preserveHistoricalPeak: false)
        XCTAssertEqual(ride.totalOdometerKm, 135.0, accuracy: 0.01)
        XCTAssertEqual(ride.lifetimeStats.allTimeMaxSpeedKmh, 62.0, accuracy: 0.01)
        XCTAssertEqual(ride.lifetimeStats.rideCount, 2)

        // 删除漂移误录行程
        ride.deleteRideSummary(driftedFakeTrip)
        XCTAssertEqual(ride.lifetimeStats.rideCount, 1)
        XCTAssertEqual(ride.totalOdometerKm, 110.0, accuracy: 0.01, "删除 25km 行程后总里程应从 135km 回退至 110km")
        XCTAssertEqual(ride.lifetimeStats.allTimeMaxSpeedKmh, 28.5, accuracy: 0.01, "删除 62km/h 误录行程后历史极速应回退至 28.5km/h")
        XCTAssertEqual(ride.lifetimeStats.allTimeClimbMeters, 30.0, accuracy: 0.01)
    }
}

// MARK: - 3. BatteryAlarmTests（五要素告警规则、124B 串号原地升级与红点归零闭环）
@MainActor
final class BatteryAlarmTests: XCTestCase {

    func testAllCriticalAndWarningAnomalyRulesEvaluation() {
        // 验证硬件故障、零下低温充电、高温、单串欠压、单串过压、带载动态压差规则
        let hazardSnap = BatterySnapshot(
            deviceId: "QA-ALARM-1",
            deviceName: "Hazard",
            batterySN: nil,
            socExact: 35.0,
            socPercent: 35,
            sohPercent: 95.0,
            totalVoltage: 55.8,
            currentAmps: 3.2,       // 充电中
            remainingAh: 8.4,
            ratedAh: 24.0,
            cellTempC: -2.0,        // 零下充电析锂高危
            mosTempC: 68.0,         // MOS 过温
            maxCellVoltage: 3.760,  // 单串过压
            minCellVoltage: 2.720,  // 单串欠压
            hasHardwareFault: true, // BMS 硬件故障位
            cycleCount: 50,
            cellCount: 15,
            cellVoltages: nil,
            rawFaultHex: "0008000000000000",
            timestamp: Date()
        )

        let alerts = BatteryIntelligenceCenter.evaluateAnomalies(for: hazardSnap)
        let categories = Set(alerts.map(\.category))
        XCTAssertTrue(categories.contains(.bmsHardwareFault))
        XCTAssertTrue(categories.contains(.subZeroCharging))
        XCTAssertTrue(categories.contains(.highTemperature))
        XCTAssertTrue(categories.contains(.cellOvervoltage))
        XCTAssertTrue(categories.contains(.cellUndervoltage))
        XCTAssertEqual(alerts.first?.severity, .critical, "告警列表应按严重等级降序排列")
    }

    func test60BTo124BInPlaceCellNumberUpgradeAndBadgeClearance() {
        // TC-EXT-03 & TC-UI-05 (BUG-11 回归验证): 60B 快帧归档后 0.56s 收到 124B 帧，应原地补全“第 07 串”且不重复插入
        let devId = "QA-ALARM-UPGRADE"
        let intel = BatteryIntelligenceCenter.shared
        defer {
            for ev in intel.anomalyEvents(for: devId) {
                intel.acknowledgeAnomaly(ev.id)
            }
            intel.clearAcknowledgedAnomalies(for: devId)
            intel.removeAnchor(for: devId)
            BatteryProfileStore.deleteProfile(deviceId: devId)
        }

        let now = Date()
        let fast60Undervolt = BatterySnapshot(
            deviceId: devId, deviceName: "UV", batterySN: nil,
            socExact: 12.0, socPercent: 12, sohPercent: 98.0,
            totalVoltage: 45.8, currentAmps: -5.0,
            remainingAh: 2.88, ratedAh: 24.0,
            cellTempC: 22.0, mosTempC: 25.0,
            maxCellVoltage: 3.120, minCellVoltage: 2.740,
            hasHardwareFault: false,
            cycleCount: nil, cellCount: nil, cellVoltages: nil,
            timestamp: now
        )
        intel.processIncomingSnapshot(fast60Undervolt, isFullPage: false, resetDismissedForTest: true)

        let firstArchive = intel.anomalyEvents(for: devId).first { $0.category == .cellUndervoltage }
        XCTAssertNotNil(firstArchive)
        XCTAssertFalse(firstArchive?.triggerParameter.contains("第 07 串") ?? true)

        // 0.5s 后 124B 整页帧到达，第 7 串 (index 6) 为 2.740V
        var cells: [Double?] = Array(repeating: 3.115, count: 15)
        cells[6] = 2.740
        var full124Undervolt = fast60Undervolt
        full124Undervolt.cellCount = 15
        full124Undervolt.cellVoltages = cells
        intel.processIncomingSnapshot(full124Undervolt, isFullPage: true)

        let undervoltRecords = intel.anomalyEvents(for: devId).filter { $0.category == .cellUndervoltage }
        XCTAssertEqual(undervoltRecords.count, 1, "30 分钟冷却期内不得重复插入第 2 条相同欠压记录")
        XCTAssertTrue(undervoltRecords.first?.triggerParameter.contains("第 07 串") == true, "124B 整页帧应原地升级补齐具体故障串号")

        // 全部标记已读后，控制底部 Tab 红点的 activeAnomalies 必须立即清空为 0
        for item in intel.activeAnomalies {
            intel.acknowledgeAnomaly(item.id)
        }
        XCTAssertTrue(intel.activeAnomalies.isEmpty, "确认告警后实时活跃异常列表必须归零以卸载底部 Tab 红点")
    }
}

// MARK: - 4. WidgetDataProviderTests（小组件多电锁定、缓存清理与损坏 JSON 防崩溃验证）
@MainActor
final class WidgetDataProviderTests: XCTestCase {

    func testMultiBatteryWidgetPinningIsolationAndCacheRemoval() {
        // TC-WGT-04 & TC-PERF-04 (BUG-09 回归验证): 锁定电池 B 时不受主 App 切换电池 A 影响；删除快照后内存缓存同步清空
        let snapA = BatterySnapshot(
            deviceId: "QA-WGT-A", deviceName: "A", batterySN: nil,
            socExact: 45.0, socPercent: 45, sohPercent: 100,
            totalVoltage: 49.0, currentAmps: 0, remainingAh: 10.8, ratedAh: 24.0,
            cellTempC: 20, mosTempC: 20, maxCellVoltage: nil, minCellVoltage: nil,
            hasHardwareFault: false, timestamp: Date()
        )
        let snapB = BatterySnapshot(
            deviceId: "QA-WGT-B", deviceName: "B", batterySN: nil,
            socExact: 92.0, socPercent: 92, sohPercent: 100,
            totalVoltage: 50.4, currentAmps: 0, remainingAh: 18.4, ratedAh: 20.0,
            cellTempC: 21, mosTempC: 21, maxCellVoltage: nil, minCellVoltage: nil,
            hasHardwareFault: false, timestamp: Date()
        )

        SharedSnapshotStore.save(snapB, makeActive: true)
        SharedSnapshotStore.save(snapA, makeActive: true) // 当前全局激活切为 A

        // 自动跟随模式应读到当前激活的 A (45%)，而锁定 B 的小组件应独立读到 B (92%)
        XCTAssertEqual(SharedSnapshotStore.load(for: "auto")?.deviceId, "QA-WGT-A")
        XCTAssertEqual(SharedSnapshotStore.load(for: "QA-WGT-B")?.socExact, 92.0)

        // 删除档案与快照后，不应从残留内存缓存读出幽灵数据
        BatteryProfileStore.deleteProfile(deviceId: "QA-WGT-B")
        XCTAssertNil(SharedSnapshotStore.load(for: "QA-WGT-B"))
        BatteryProfileStore.deleteProfile(deviceId: "QA-WGT-A")
        XCTAssertNil(SharedSnapshotStore.load(for: "QA-WGT-A"))
    }

    func testWidgetSyncFeedbackTTLAndDeviceIsolation() {
        defer { WidgetSyncFeedbackStore.clear() }
        let now = Date()
        let syncedB = WidgetSilentRefreshOutcome(
            status: .synced,
            message: "蓝牙刚同步",
            targetDeviceId: "BAT-LOCKED-B",
            timestamp: now
        )
        WidgetSyncFeedbackStore.save(syncedB)

        // 锁定 B 的组件在 90s 有效期内可读，锁定 A 的组件互不干扰
        XCTAssertEqual(WidgetSyncFeedbackStore.loadValid(for: "BAT-LOCKED-B", now: now.addingTimeInterval(30))?.status, .synced)
        XCTAssertNil(WidgetSyncFeedbackStore.loadValid(for: "BAT-LOCKED-A", now: now.addingTimeInterval(30)))

        // 超过 90s 自动失效，避免旧提示常驻桌面
        XCTAssertNil(WidgetSyncFeedbackStore.loadValid(for: "BAT-LOCKED-B", now: now.addingTimeInterval(95)))
    }

    func testRefreshBatteryIntentRoutesThroughBackgroundBLEBridge() async throws {
        let previousHandler = BackgroundBLERefreshBridge.shared.refreshHandler
        defer {
            BackgroundBLERefreshBridge.shared.refreshHandler = previousHandler
            WidgetSyncFeedbackStore.clear()
        }

        var capturedTargetId: String? = nil
        BackgroundBLERefreshBridge.shared.refreshHandler = { targetId in
            capturedTargetId = targetId
            return WidgetSilentRefreshOutcome(
                status: .synced,
                message: "蓝牙刚同步",
                targetDeviceId: targetId,
                timestamp: Date()
            )
        }

        let intent = RefreshBatteryIntent(targetDeviceId: "QA-PINNED-DEV")
        _ = try await intent.perform()

        XCTAssertEqual(capturedTargetId, "QA-PINNED-DEV")
        XCTAssertEqual(WidgetSyncFeedbackStore.loadValid(for: "QA-PINNED-DEV")?.message, "蓝牙刚同步")
    }

    func testCorruptedAppGroupJSONGracefulFallbackWithoutCrash() {
        // TC-WGT-03 & TC-EXT-17: 模拟本地 JSON 文件损坏/截断，读取必须平稳返回 nil 或默认配置，绝不崩溃
        guard let container = SharedSnapshotStore.containerDirectory() else {
            XCTFail("容器目录不可为空")
            return
        }
        let latestURL = container.appendingPathComponent("latest_snapshot.json")
        let prefsURL = container.appendingPathComponent("vehicle_preferences.json")

        let backupLatest = try? Data(contentsOf: latestURL)
        let backupPrefs = try? Data(contentsOf: prefsURL)
        defer {
            if let b = backupLatest { try? b.write(to: latestURL) } else { try? FileManager.default.removeItem(at: latestURL) }
            if let p = backupPrefs { try? p.write(to: prefsURL) } else { try? FileManager.default.removeItem(at: prefsURL) }
        }

        try? Data("{broken_json_payload_[[[".utf8).write(to: latestURL, options: .atomic)
        try? Data("not_a_valid_prefs_json".utf8).write(to: prefsURL, options: .atomic)

        XCTAssertNil(SharedSnapshotStore.loadLatestRaw(), "损坏快照 JSON 应安全返回 nil 而非崩溃")
        let fallbackPrefs = VehiclePreferencesStore.load()
        XCTAssertEqual(fallbackPrefs.fullChargeRangeKm, VehiclePreferences.default.fullChargeRangeKm, "损坏偏好 JSON 应安全回退默认值")
    }
}
