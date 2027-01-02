import Foundation
import UIKit
import CoreBluetooth
import Combine
import ActivityKit
import UserNotifications
import WidgetKit

// MARK: - 0. 扫描发现的蓝牙外设条目模型
struct DiscoveredBLEBattery: Identifiable, Equatable {
    let id: UUID
    let peripheral: CBPeripheral
    var name: String
    var rssi: Int
    var batterySN: String?
    var hasUARTServiceInAdv: Bool
    var lastSeen: Date

    var shortUUID: String {
        String(id.uuidString.prefix(8))
    }

    var isLikelyCompatibleBMS: Bool {
        if hasUARTServiceInAdv || batterySN != nil { return true }
        let upper = name.uppercased()
        let knownPrefixes = ["FD", "BYD", "YADI", "YD", "FDB", "BMS", "TYLG", "TAILG", "LVYUAN", "JK", "JBD", "DALY", "ANT"]
        if knownPrefixes.contains(where: { upper.hasPrefix($0) }) { return true }
        let cnKeywords = ["亚迪", "比亚迪", "弗迪", "锂电", "电池", "智电"]
        return cnKeywords.contains(where: { name.contains($0) })
    }

    static func == (lhs: DiscoveredBLEBattery, rhs: DiscoveredBLEBattery) -> Bool {
        lhs.id == rhs.id
            && lhs.name == rhs.name
            && lhs.rssi == rhs.rssi
            && lhs.batterySN == rhs.batterySN
            && lhs.hasUARTServiceInAdv == rhs.hasUARTServiceInAdv
    }
}

// MARK: - 1. 充电离线推算灵动岛、充满通知与分电池铁锂养护管家
@MainActor
final class ChargingAndCareManager: ObservableObject {
    static let shared = ChargingAndCareManager()

    @Published var activeSession: ActiveChargingSession? = ActiveChargingStore.load()
    @Published var careState: LiFePO4CareState = LiFePO4CareStore.load()
    @Published var subZeroHazardActive: Bool = false
    @Published var notificationAuthorized: Bool = false
    @Published var isLiveActivityRunning: Bool = false

    private var nonChargingConfirmCount: Int = 0
    private var lastSubZeroNotifyDate: Date = .distantPast
    private var lastLiveActivityPushDate: Date = .distantPast

    private let fullNotifyID = "byd.charging.full.notify"
    private let almostFullNotifyID = "byd.charging.almost.notify"
    private let subZeroNotifyID = "byd.safety.subzero.notify"

    var isLiveActivityPlistEnabled: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool) == true
    }

    init() {
        reloadCareState(for: SharedSnapshotStore.activeDeviceId)
        refreshNotificationAuthStatus()
        isLiveActivityRunning = !Activity<ChargingActivityAttributes>.activities.isEmpty
    }

    func reloadCareState(for deviceId: String? = nil) {
        let targetId = deviceId ?? SharedSnapshotStore.activeDeviceId
        if let profile = BatteryProfileStore.profile(for: targetId) {
            careState = profile.careState
        } else {
            careState = LiFePO4CareStore.load()
        }
    }

    func refreshNotificationAuthStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let granted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            Task { @MainActor in
                self.notificationAuthorized = granted
            }
        }
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Task { @MainActor in
                self.notificationAuthorized = granted
            }
        }
    }

    func handleSnapshot(_ snap: BatterySnapshot) {
        let basePrefs = VehiclePreferencesStore.load()
        let profile = BatteryProfileStore.ensureProfile(for: snap, defaultPrefs: basePrefs)
        let effectivePrefs = profile.effectivePreferences(base: basePrefs)

        BatteryProfileStore.updateCareState(for: snap.deviceId) { care in
            if snap.isNearFullCharge {
                care.lastFullChargeDate = snap.timestamp
            }
            if snap.currentAmps < -1.0, let delta = snap.cellDeltaMV, delta >= 0 {
                if delta > (care.maxRecordedLoadDeltaMV ?? 0) {
                    care.maxRecordedLoadDeltaMV = delta
                }
            }
        }
        reloadCareState(for: snap.deviceId)

        subZeroHazardActive = snap.isSubZeroChargingHazard
        if snap.isSubZeroChargingHazard && Date().timeIntervalSince(lastSubZeroNotifyDate) > 3600 {
            lastSubZeroNotifyDate = Date()
            requestNotificationPermission()
            Self.scheduleNotification(
                id: subZeroNotifyID,
                title: "\(profile.displayName) 低温充电风险提醒",
                body: String(format: "当前电芯温度 %.1f°C 且正在充电，零度附近充电易引起析锂损伤电池寿命，建议移至温暖环境。", snap.cellTempC),
                afterSeconds: 2
            )
        }

        if snap.currentAmps > 0.30, let newSession = ActiveChargingSession.compute(from: snap, prefs: effectivePrefs) {
            nonChargingConfirmCount = 0
            let isFirstDetect = (activeSession == nil) || (activeSession?.deviceId != newSession.deviceId)
            activeSession = newSession
            ActiveChargingStore.save(newSession)

            if isFirstDetect {
                requestNotificationPermission()
            }
            syncLiveActivityAndNotifications(with: newSession, forceUpdate: isFirstDetect)
        } else if let existing = activeSession, (existing.deviceId == nil || existing.deviceId == snap.deviceId) {
            nonChargingConfirmCount += 1
            if nonChargingConfirmCount >= 2 {
                stopChargingSessionManually()
            }
        }
    }

    func handleBLEDisconnected() {
        guard var session = activeSession else { return }
        guard session.isLiveBLE else { return }
        session.isLiveBLE = false
        activeSession = session
        ActiveChargingStore.save(session)
        syncLiveActivityAndNotifications(with: session, forceUpdate: true)
    }

    func stopChargingSessionManually() {
        nonChargingConfirmCount = 0
        activeSession = nil
        subZeroHazardActive = false
        ActiveChargingStore.clear()
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [fullNotifyID, almostFullNotifyID, subZeroNotifyID]
        )
        Task {
            for activity in Activity<ChargingActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            self.isLiveActivityRunning = false
        }
    }

    func markFullChargedToday(for deviceId: String? = nil) {
        let targetId = deviceId ?? SharedSnapshotStore.activeDeviceId
        if let id = targetId, !id.isEmpty {
            BatteryProfileStore.updateCareState(for: id) { care in
                care.lastFullChargeDate = Date()
            }
            reloadCareState(for: id)
        } else {
            careState.lastFullChargeDate = Date()
            LiFePO4CareStore.save(careState)
        }
    }

    private func syncLiveActivityAndNotifications(with session: ActiveChargingSession, forceUpdate: Bool) {
        let now = Date()
        let remainingSec = session.estimatedFullDate.timeIntervalSince(now)

        if remainingSec > 90 {
            Self.scheduleNotification(
                id: fullNotifyID,
                title: "\(session.vehicleName) 预计已充满电",
                body: "按离车前充电功率推算电池已完成满充均衡，可适时拔除充电器避免超时计费。",
                afterSeconds: remainingSec
            )
            if remainingSec > 1500 {
                Self.scheduleNotification(
                    id: almostFullNotifyID,
                    title: "\(session.vehicleName) 即将充满（剩余约 15 分钟）",
                    body: "电池预计已进入末端恒压均衡阶段。",
                    afterSeconds: remainingSec - 900
                )
            }
        }

        guard forceUpdate || now.timeIntervalSince(lastLiveActivityPushDate) >= 15 else { return }
        lastLiveActivityPushDate = now

        guard isLiveActivityPlistEnabled, ActivityAuthorizationInfo().areActivitiesEnabled else {
            isLiveActivityRunning = false
            return
        }

        let state = ChargingActivityAttributes.ContentState(
            anchorSOC: session.anchorSOC,
            anchorDate: session.anchorDate,
            estimatedFullDate: max(session.estimatedFullDate, session.anchorDate.addingTimeInterval(60)),
            chargingWatts: session.chargingWatts,
            chargingAmps: session.chargingAmps,
            cellTempC: session.cellTempC,
            isLiveBLE: session.isLiveBLE
        )
        let staleDate = session.estimatedFullDate.addingTimeInterval(1800)

        if let existing = Activity<ChargingActivityAttributes>.activities.first {
            // 校验静态属性是否仍属于同一块电池名称与规格；若跨电池切换充电则先关闭旧灵动岛再重建，防止串名
            let isSameAttributes = (existing.attributes.vehicleName == session.vehicleName)
                && abs(existing.attributes.ratedAh - session.ratedAh) < 0.1

            if isSameAttributes {
                isLiveActivityRunning = true
                Task {
                    let content = ActivityContent(state: state, staleDate: staleDate)
                    await existing.update(content)
                }
            } else {
                Task {
                    for oldActivity in Activity<ChargingActivityAttributes>.activities {
                        await oldActivity.end(nil, dismissalPolicy: .immediate)
                    }
                    let attrs = ChargingActivityAttributes(vehicleName: session.vehicleName, ratedAh: session.ratedAh)
                    let content = ActivityContent(state: state, staleDate: staleDate)
                    do {
                        _ = try Activity.request(attributes: attrs, content: content, pushType: nil)
                        self.isLiveActivityRunning = true
                    } catch {
                        self.isLiveActivityRunning = false
                    }
                }
            }
        } else {
            let attrs = ChargingActivityAttributes(vehicleName: session.vehicleName, ratedAh: session.ratedAh)
            let content = ActivityContent(state: state, staleDate: staleDate)
            do {
                _ = try Activity.request(attributes: attrs, content: content, pushType: nil)
                isLiveActivityRunning = true
            } catch {
                isLiveActivityRunning = false
            }
        }
    }

    static func scheduleNotification(id: String, title: String, body: String, afterSeconds: TimeInterval) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, afterSeconds), repeats: false)
        let req = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        center.add(req)
    }
}

// MARK: - 2. 亚迪 F403 协议只读分块会话（纯 0x03 寄存器查询，加固伪帧头滑窗重同步）
nonisolated enum YadiReadBlock: Int, CaseIterable, Sendable {
    case block1 = 0
    case block2 = 1
    case block3 = 2

    var commandASCII: String {
        switch self {
        case .block1: return "F40310003C9445"
        case .block2: return "F403103C3BC487"
        case .block3: return "F40310770573A7"
        }
    }

    var expectedPayloadBytes: UInt8 {
        switch self {
        case .block1: return 60
        case .block2: return 59
        case .block3: return 5
        }
    }

    var pageRange: Range<Int> {
        switch self {
        case .block1: return 0..<60
        case .block2: return 60..<119
        case .block3: return 119..<124
        }
    }

    var next: YadiReadBlock? { YadiReadBlock(rawValue: rawValue + 1) }
}

@MainActor
final class YadiF403PageSession {
    var onWriteCommand: ((Data) -> Void)?
    var onSnapshotDecoded: ((BatterySnapshot, Bool) -> Void)?
    var onStatusLog: ((String) -> Void)?

    var deviceId: String = ""
    var deviceName: String = ""
    var batterySN: String?
    var autoPollInterval: TimeInterval? = 3.0
    var currentMemorySnapshot: BatterySnapshot? = SharedSnapshotStore.load()

    var isActivelyReadingBlock: Bool {
        inFlightBlock != nil
    }

    var isSessionDraining: Bool {
        isDraining
    }

    private let minSendInterval: TimeInterval = 0.280
    private let blockTimeoutInterval: TimeInterval = 1.250
    private let drainWindowInterval: TimeInterval = 3.000

    private var pageBuffer = [UInt8](repeating: 0, count: 124)
    private var asciiBuffer: [UInt8] = []
    private var inFlightBlock: YadiReadBlock?
    private var isDraining = false
    private var lastSendTime: CFAbsoluteTime = 0

    private var timeoutTask: Task<Void, Never>?
    private var scheduledTask: Task<Void, Never>?

    func startReadingPage() {
        cancelTasks()
        isDraining = false
        asciiBuffer.removeAll()
        pageBuffer = [UInt8](repeating: 0, count: 124)
        scheduleBlockSend(.block1)
    }

    func stop() {
        cancelTasks()
        inFlightBlock = nil
        isDraining = false
        asciiBuffer.removeAll()
    }

    func didReceiveNotification(_ data: Data) {
        guard !isDraining, let currentBlock = inFlightBlock else { return }

        for byte in data {
            if byte == 0x0D || byte == 0x0A || byte == 0x20 {
                continue
            }
            guard let upperHex = Self.toUpperHexASCII(byte) else {
                asciiBuffer.removeAll()
                continue
            }
            asciiBuffer.append(upperHex)

            // 使用 while 循环支持滑过残帧伪帧头 F403 后立即提取缓冲区内后续真帧
            while true {
                if let headerIdx = Self.findHeaderF403(in: asciiBuffer) {
                    if headerIdx > 0 { asciiBuffer.removeFirst(headerIdx) }
                } else {
                    if asciiBuffer.count > 3 { asciiBuffer.removeFirst(asciiBuffer.count - 3) }
                    break
                }

                guard asciiBuffer.count >= 6 else { break }

                // 若紧跟 F403 的长度字段非法或 >64，说明命中残帧伪帧头，滑过 4 字节继续搜寻真帧头而非直接锁死 3s
                guard let n = Self.parseHexByte(hi: asciiBuffer[4], lo: asciiBuffer[5]),
                      (1...64).contains(n) else {
                    asciiBuffer.removeFirst(4)
                    continue
                }

                let expectedAsciiCount = 2 * (3 + Int(n) + 2)
                guard asciiBuffer.count >= expectedAsciiCount else { break }

                let candidateASCII = Array(asciiBuffer.prefix(expectedAsciiCount))
                guard let rawBytes = Self.decodeASCIIHex(candidateASCII),
                      Self.verifyCRC16Modbus(rawBytes) else {
                    // 若候选窗口内部藏有下一个 F403 帧头，说明前半段是截断残帧，滑过首部重同步
                    let tailSlice = Array(candidateASCII.dropFirst(4))
                    if let nextRelIdx = Self.findHeaderF403(in: tailSlice) {
                        asciiBuffer.removeFirst(4 + nextRelIdx)
                        continue
                    }
                    asciiBuffer.removeFirst(expectedAsciiCount)
                    abortPageAndDrain(reason: "CRC-16 校验未通过")
                    return
                }

                asciiBuffer.removeFirst(expectedAsciiCount)

                if n != currentBlock.expectedPayloadBytes {
                    continue
                }

                timeoutTask?.cancel()
                inFlightBlock = nil
                asciiBuffer.removeAll()

                let payload = Array(rawBytes[3..<(3 + Int(n))])
                pageBuffer.replaceSubrange(currentBlock.pageRange, with: payload)

                if currentBlock == .block1,
                   let fastSnap = YadiCalibratedDecoder.decode(
                       bytes: payload,
                       deviceId: deviceId,
                       deviceName: deviceName,
                       batterySN: batterySN,
                       previousSnapshot: currentMemorySnapshot
                   ) {
                    currentMemorySnapshot = fastSnap
                    onSnapshotDecoded?(fastSnap, false)
                }

                if let nextBlock = currentBlock.next {
                    scheduleBlockSend(nextBlock)
                } else {
                    finishFullPage()
                }
                return
            }
        }
    }

    private func scheduleBlockSend(_ block: YadiReadBlock) {
        let elapsed = CFAbsoluteTimeGetCurrent() - lastSendTime
        let delay = max(0, minSendInterval - elapsed)
        scheduledTask?.cancel()
        scheduledTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.sendNow(block)
        }
    }

    private func sendNow(_ block: YadiReadBlock) {
        guard !isDraining else { return }
        asciiBuffer.removeAll()
        inFlightBlock = block
        lastSendTime = CFAbsoluteTimeGetCurrent()

        let waitSeconds = blockTimeoutInterval
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(waitSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.abortPageAndDrain(reason: "等待块 \(block.rawValue + 1) 超时")
        }
        onWriteCommand?(Data(block.commandASCII.utf8))
    }

    private func finishFullPage() {
        guard let fullSnap = YadiCalibratedDecoder.decode(
            bytes: pageBuffer,
            deviceId: deviceId,
            deviceName: deviceName,
            batterySN: batterySN,
            previousSnapshot: currentMemorySnapshot
        ) else {
            abortPageAndDrain(reason: "整页总压或电芯参数越界")
            return
        }

        currentMemorySnapshot = fullSnap
        onSnapshotDecoded?(fullSnap, true)

        if let interval = autoPollInterval {
            scheduledTask?.cancel()
            scheduledTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.startReadingPage()
            }
        }
    }

    private func abortPageAndDrain(reason: String) {
        onStatusLog?("\(reason)，排空 3s 后重试")
        cancelTasks()
        inFlightBlock = nil
        isDraining = true
        asciiBuffer.removeAll()

        let drainSeconds = drainWindowInterval
        scheduledTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(drainSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.startReadingPage()
        }
    }

    private func cancelTasks() {
        timeoutTask?.cancel()
        timeoutTask = nil
        scheduledTask?.cancel()
        scheduledTask = nil
    }

    private static func toUpperHexASCII(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39, 0x41...0x46: return b
        case 0x61...0x66: return b - 32
        default: return nil
        }
    }

    private static func findHeaderF403(in buf: [UInt8]) -> Int? {
        guard buf.count >= 4 else { return nil }
        for i in 0...(buf.count - 4) {
            if buf[i] == 0x46 && buf[i+1] == 0x34 && buf[i+2] == 0x30 && buf[i+3] == 0x33 { return i }
        }
        return nil
    }

    private static func hexVal(_ a: UInt8) -> UInt8? {
        switch a {
        case 0x30...0x39: return a - 0x30
        case 0x41...0x46: return a - 0x41 + 10
        default: return nil
        }
    }

    private static func parseHexByte(hi: UInt8, lo: UInt8) -> UInt8? {
        guard let h = hexVal(hi), let l = hexVal(lo) else { return nil }
        return (h << 4) | l
    }

    private static func decodeASCIIHex(_ chars: [UInt8]) -> [UInt8]? {
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let b = parseHexByte(hi: chars[i], lo: chars[i + 1]) else { return nil }
            out.append(b)
        }
        return out
    }

    static func calculateCRC16Modbus(_ bytes: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for b in bytes {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                crc = (crc & 0x0001) != 0 ? ((crc >> 1) ^ 0xA001) : (crc >> 1)
            }
        }
        return crc
    }

    static func verifyCRC16Modbus(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 5 else { return false }
        let payloadSlice = Array(bytes[0..<(bytes.count - 2)])
        let crc = calculateCRC16Modbus(payloadSlice)
        let received = UInt16(bytes[bytes.count - 2]) | (UInt16(bytes[bytes.count - 1]) << 8)
        return crc == received
    }
}

// MARK: - 3. 蓝牙多电池档案管理、并发回调保护与退避重连调度器
@MainActor
final class BYDBatteryBLEManager: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let shared = BYDBatteryBLEManager()

    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxWriteUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let txNotifyUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    @Published var connectionStatusText: String = "未连接"
    @Published var isConnected: Bool = false
    @Published var currentRSSI: Int? = nil
    @Published var latestSnapshot: BatterySnapshot? = SharedSnapshotStore.load()
    @Published var lastLog: String = "准备就绪"

    @Published var savedProfiles: [BatteryDeviceProfile] = BatteryProfileStore.loadAll()
    @Published var activeProfileId: String? = SharedSnapshotStore.activeDeviceId

    @Published var sandboxSelfTestMessage: String? = nil
    @Published var isRunningSandboxSelfTest: Bool = false

    @Published var discoveredDevices: [DiscoveredBLEBattery] = []
    @Published var isScanningList: Bool = false
    @Published var boundDeviceUUIDString: String?
    @Published var boundDeviceName: String?
    @Published var lastCompatibilityError: String? = nil

    var activeProfile: BatteryDeviceProfile? {
        let targetId = latestSnapshot?.deviceId ?? activeProfileId ?? boundDeviceUUIDString
        return savedProfiles.first(where: { $0.deviceId == targetId }) ?? BatteryProfileStore.profile(for: targetId)
    }

    private let savedUUIDKey = "bound_byd_peripheral_uuid"
    private let savedNameKey = "bound_byd_peripheral_name"

    private var centralManager: CBCentralManager!
    private var targetPeripheral: CBPeripheral?
    private var rxCharacteristic: CBCharacteristic?
    let pageSession = YadiF403PageSession()
    private var isPollingStarted = false
    private var isAppInForeground: Bool = (UIApplication.shared.applicationState != .background)
    var isForegroundActive: Bool { isAppInForeground }
    private var bleReleaseBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private func endBLEReleaseBackgroundTask() {
        if bleReleaseBackgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bleReleaseBackgroundTaskID)
            bleReleaseBackgroundTaskID = .invalid
        }
    }
    private var isRideActiveInBackground = false
    private var isTargetedReconnectScan = false
    private var hasPendingSystemReconnect = false
    private var pendingCandidateName: String?
    private var pendingCandidateSN: String?
    private var rideReconnectAttemptCount: Int = 0

    private var scanTimeoutTask: Task<Void, Never>?
    private var backgroundDisconnectTask: Task<Void, Never>?
    private var reconnectBackoffTask: Task<Void, Never>?
    private var sandboxTestTask: Task<Void, Never>?

    private var defaults: UserDefaults {
        SharedSnapshotStore.sharedDefaults
    }

    static func computeReconnectBackoffSeconds(attempt: Int) -> TimeInterval {
        let safeAttempt = max(0, min(attempt, 5))
        return min(30.0, pow(2.0, Double(safeAttempt)))
    }

    override init() {
        super.init()
        boundDeviceUUIDString = defaults.string(forKey: savedUUIDKey)
        boundDeviceName = defaults.string(forKey: savedNameKey) ?? latestSnapshot?.deviceName
        savedProfiles = BatteryProfileStore.loadAll()
        activeProfileId = latestSnapshot?.deviceId ?? SharedSnapshotStore.activeDeviceId ?? boundDeviceUUIDString
        setupSessionCallbacks()
        centralManager = CBCentralManager(delegate: self, queue: .main)
        BackgroundBLERefreshBridge.shared.refreshHandler = { [weak self] targetId in
            guard let self = self else {
                return WidgetSilentRefreshOutcome(status: .unreachable, message: "服务未就绪", targetDeviceId: targetId, timestamp: Date())
            }
            return await self.performSilentWidgetRefresh(targetDeviceId: targetId)
        }
    }

    private func setupSessionCallbacks() {
        pageSession.onWriteCommand = { [weak self] data in
            guard let self = self,
                  let peripheral = self.targetPeripheral,
                  let rx = self.rxCharacteristic else { return }
            let type: CBCharacteristicWriteType = rx.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
            peripheral.writeValue(data, for: rx, type: type)
        }

        pageSession.onSnapshotDecoded = { [weak self] snapshot, isFullPage in
            guard let self = self else { return }
            self.rideReconnectAttemptCount = 0
            let makeActive = !self.preserveActiveDeviceDuringSilentRefresh
            self.latestSnapshot = snapshot
            if makeActive {
                self.activeProfileId = snapshot.deviceId
            }
            self.lastCompatibilityError = nil
            self.lastLog = isFullPage ? "已同步 124B 完整电芯数据" : "已极速同步 60B 核心参数"
            SharedSnapshotStore.save(snapshot, makeActive: makeActive)
            self.savedProfiles = BatteryProfileStore.loadAll()
            ChargingAndCareManager.shared.handleSnapshot(snapshot)
            BatteryIntelligenceCenter.shared.processIncomingSnapshot(snapshot, isFullPage: isFullPage)
            if isFullPage {
                RidingManager.shared.recordLiveBMSSample(snapshot)
                self.targetPeripheral?.readRSSI()
            }
        }

        pageSession.onStatusLog = { [weak self] msg in
            self?.lastLog = msg
        }
    }

    /// 精确映射系统蓝牙状态，明确区分“用户拒绝蓝牙权限”与“系统蓝牙开关关闭”
    static func describeUnavailableBluetoothState(_ state: CBManagerState) -> (status: String, log: String) {
        switch state {
        case .unauthorized:
            return ("蓝牙权限未授权", "请在 iOS「设置 → 隐私与安全性 → 蓝牙」中开启本应用权限")
        case .poweredOff:
            return ("手机蓝牙未开启", "请在 iOS 控制中心或系统设置中打开蓝牙")
        case .unsupported:
            return ("设备不支持蓝牙", "当前模拟器或硬件不支持 BLE 低功耗蓝牙连接")
        case .resetting:
            return ("蓝牙服务重置中", "系统蓝牙正在重启，请稍候自动恢复...")
        case .unknown:
            return ("蓝牙初始化中", "正在检查系统蓝牙状态...")
        case .poweredOn:
            return ("蓝牙已就绪", "准备就绪")
        @unknown default:
            return ("蓝牙暂不可用", "请检查系统蓝牙设置与权限")
        }
    }

    // MARK: - 桌面小组件后台静默蓝牙抓帧（冷启动等待 + 4.2s 超时 + 后台即用即放）
    private var isSilentWidgetRefreshing: Bool = false
    private var preserveActiveDeviceDuringSilentRefresh: Bool = false

    func performSilentWidgetRefresh(targetDeviceId: String?) async -> WidgetSilentRefreshOutcome {
        if isSilentWidgetRefreshing {
            return WidgetSilentRefreshOutcome(
                status: .unreachable,
                message: "正在同步中",
                targetDeviceId: targetDeviceId,
                timestamp: Date()
            )
        }
        if UIApplication.shared.applicationState == .background { isAppInForeground = false }
        isSilentWidgetRefreshing = true
        defer { isSilentWidgetRefreshing = false }

        // 1. 后台冷启动时等待 CoreBluetooth 完成状态初始化（最长等待 1.2s）
        var stateTicks = 0
        while (centralManager.state == .unknown || centralManager.state == .resetting) && stateTicks < 12 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            stateTicks += 1
        }

        guard centralManager.state == .poweredOn else {
            let msg = centralManager.state == .unauthorized ? "无蓝牙权限" : "手机蓝牙未开"
            return WidgetSilentRefreshOutcome(
                status: .unreachable,
                message: msg,
                targetDeviceId: targetDeviceId,
                timestamp: Date()
            )
        }

        // 2. 解析小组件请求的目标电池（优先锁定 ID，否则取当前绑定或最近活跃电池）
        let explicitId: String? = {
            guard let raw = targetDeviceId, !raw.isEmpty, raw != "auto" else { return nil }
            return raw
        }()
        let prevActiveId = SharedSnapshotStore.activeDeviceId ?? activeProfileId
        let prevBoundUUID = boundDeviceUUIDString
        let shouldPreserveActive = (explicitId != nil) && (prevActiveId != nil) && (explicitId != prevActiveId)
        preserveActiveDeviceDuringSilentRefresh = shouldPreserveActive
        defer { preserveActiveDeviceDuringSilentRefresh = false }

        let resolvedId = explicitId ?? boundDeviceUUIDString ?? activeProfileId ?? SharedSnapshotStore.activeDeviceId

        guard let targetId = resolvedId, !targetId.isEmpty else {
            return WidgetSilentRefreshOutcome(
                status: .unreachable,
                message: "尚未绑定电池",
                targetDeviceId: targetDeviceId,
                timestamp: Date()
            )
        }

        guard let targetUUID = UUID(uuidString: targetId) else {
            return WidgetSilentRefreshOutcome(
                status: .unreachable,
                message: "模拟档案无需连蓝牙",
                targetDeviceId: targetId,
                timestamp: Date()
            )
        }

        // 若前台或骑行中正连接着另一块电池，保护活跃会话不强行断开
        if isConnected,
           let currentId = targetPeripheral?.identifier,
           currentId != targetUUID,
           (isAppInForeground || RidingManager.shared.isRecording) {
            return WidgetSilentRefreshOutcome(
                status: .unreachable,
                message: "正连接其他电池",
                targetDeviceId: targetId,
                timestamp: Date()
            )
        }

        backgroundDisconnectTask?.cancel()
        backgroundDisconnectTask = nil
        endBLEReleaseBackgroundTask()
        scanTimeoutTask?.cancel()

        let requestStart = Date()
        let alreadyConnectedToTarget = isConnected && (targetPeripheral?.identifier == targetUUID)

        if alreadyConnectedToTarget {
            if !pageSession.isActivelyReadingBlock {
                pageSession.startReadingPage()
            }
        } else {
            let savedProfile = BatteryProfileStore.profile(for: targetId)
            let displayLabel = savedProfile?.displayName ?? boundDeviceName ?? String(targetId.prefix(8))
            pendingCandidateName = displayLabel
            pendingCandidateSN = savedProfile?.batterySN
            pageSession.deviceId = targetId
            pageSession.deviceName = savedProfile?.bleRawName ?? displayLabel
            pageSession.batterySN = savedProfile?.batterySN
            pageSession.currentMemorySnapshot = SharedSnapshotStore.load(for: targetId)
            lastCompatibilityError = nil

            if let old = targetPeripheral, old.identifier != targetUUID {
                pageSession.stop()
                isConnected = false
                isPollingStarted = false
                rxCharacteristic = nil
                centralManager.cancelPeripheralConnection(old)
            }

            if let known = centralManager.retrievePeripherals(withIdentifiers: [targetUUID]).first {
                targetPeripheral = known
                known.delegate = self
                hasPendingSystemReconnect = true
                connectionStatusText = "小组件静默同步 \(displayLabel)..."
                centralManager.connect(known, options: nil)
            } else {
                boundDeviceUUIDString = targetId
                isTargetedReconnectScan = true
                isScanningList = false
                connectionStatusText = "小组件后台搜寻 \(displayLabel)..."
                let scanServices: [CBUUID]? = isAppInForeground ? nil : [Self.serviceUUID]
                centralManager.scanForPeripherals(
                    withServices: scanServices,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
                )
            }
        }

        // 3. 等待新快照解码（总预算 4.2s；60B 快帧到达后额外预留最多 0.9s 等待 124B 整页电芯数据）
        var fastFrameTick: Int? = nil
        var gotFullPage = false

        for tick in 0..<42 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            if lastCompatibilityError != nil { break }

            if let snap = latestSnapshot,
               snap.deviceId == targetId,
               snap.timestamp >= requestStart {
                if snap.cellVoltages != nil {
                    gotFullPage = true
                    break
                }
                if fastFrameTick == nil {
                    fastFrameTick = tick
                } else if tick - (fastFrameTick ?? tick) >= 9 {
                    break
                }
            }
        }

        let didSync = (latestSnapshot?.deviceId == targetId)
            && ((latestSnapshot?.timestamp ?? .distantPast) >= requestStart)

        // 4. 后台非骑行态立即释放单路蓝牙；若前台未连车刷新超时也及时停止临时扫描/挂起连接防泄漏
        if !isAppInForeground && !RidingManager.shared.isRecording {
            disconnect()
            lastLog = didSync
                ? (gotFullPage ? "小组件后台已同步 124B 完整电芯数据并释放蓝牙" : "小组件后台已同步 60B 核心数据并释放蓝牙")
                : "小组件后台刷新未搜到车辆，已释放蓝牙"
        } else if !didSync && !alreadyConnectedToTarget {
            if isTargetedReconnectScan {
                centralManager.stopScan()
                isTargetedReconnectScan = false
            }
            if let p = targetPeripheral, !isConnected {
                centralManager.cancelPeripheralConnection(p)
                hasPendingSystemReconnect = false
            }
        }

        if shouldPreserveActive {
            boundDeviceUUIDString = prevBoundUUID
        }

        if didSync, let snap = latestSnapshot {
            SharedSnapshotStore.save(snap, makeActive: !shouldPreserveActive, forceReloadWidget: true)
            if shouldPreserveActive, let keepId = prevActiveId {
                activeProfileId = keepId
                latestSnapshot = SharedSnapshotStore.load(for: keepId)
            }
            return WidgetSilentRefreshOutcome(
                status: .synced,
                message: "蓝牙刚同步",
                targetDeviceId: targetId,
                timestamp: Date()
            )
        } else {
            return WidgetSilentRefreshOutcome(
                status: .unreachable,
                message: "未在车旁",
                targetDeviceId: targetId,
                timestamp: Date()
            )
        }
    }

    // MARK: - V1.6 多电池档案切换、编辑与清理接口（严格重置 SN 与会话上下文）
    func reloadProfiles() {
        savedProfiles = BatteryProfileStore.loadAll()
        activeProfileId = latestSnapshot?.deviceId ?? SharedSnapshotStore.activeDeviceId
        ChargingAndCareManager.shared.reloadCareState(for: activeProfileId)
    }

    func switchViewingProfile(to profile: BatteryDeviceProfile) {
        let targetId = profile.deviceId
        reconnectBackoffTask?.cancel()
        rideReconnectAttemptCount = 0

        if isConnected || hasPendingSystemReconnect, targetPeripheral?.identifier.uuidString != targetId {
            disconnect()
        }

        let switchedSnap = SharedSnapshotStore.switchActiveDevice(to: targetId)
        latestSnapshot = switchedSnap
        pageSession.deviceId = targetId
        pageSession.deviceName = profile.bleRawName
        pageSession.batterySN = profile.batterySN ?? switchedSnap?.batterySN
        pageSession.currentMemorySnapshot = switchedSnap
        pendingCandidateName = profile.displayName
        pendingCandidateSN = profile.batterySN ?? switchedSnap?.batterySN

        activeProfileId = targetId
        savedProfiles = BatteryProfileStore.loadAll()

        ChargingAndCareManager.shared.reloadCareState(for: targetId)
        BatteryIntelligenceCenter.shared.refreshActiveAnomalies(for: switchedSnap)
        BatteryIntelligenceCenter.shared.clearRecentOfflineChargeNotice()

        if UUID(uuidString: targetId) != nil {
            defaults.set(targetId, forKey: savedUUIDKey)
            defaults.set(profile.displayName, forKey: savedNameKey)
            boundDeviceUUIDString = targetId
            boundDeviceName = profile.displayName

            if centralManager.state == .poweredOn && !isConnected {
                connectOrScan()
            } else {
                connectionStatusText = "已切换至 \(profile.displayName)（缓存）"
            }
        } else {
            connectionStatusText = "查看档案：\(profile.displayName)"
            lastLog = "已切换至 \(profile.displayName) 独立档案"
        }
    }

    func updateBatteryProfile(_ updated: BatteryDeviceProfile) {
        BatteryProfileStore.updateProfile(updated, reloadWidget: true)
        savedProfiles = BatteryProfileStore.loadAll()
        if boundDeviceUUIDString == updated.deviceId {
            boundDeviceName = updated.displayName
            defaults.set(updated.displayName, forKey: savedNameKey)
        }
        if activeProfileId == updated.deviceId || latestSnapshot?.deviceId == updated.deviceId {
            ChargingAndCareManager.shared.reloadCareState(for: updated.deviceId)
        }
    }

    func deleteBatteryProfile(_ profile: BatteryDeviceProfile) {
        if boundDeviceUUIDString == profile.deviceId {
            unbindCurrentBattery()
        }
        BatteryProfileStore.deleteProfile(deviceId: profile.deviceId)
        BatteryIntelligenceCenter.shared.removeAnchor(for: profile.deviceId)

        savedProfiles = BatteryProfileStore.loadAll()
        latestSnapshot = SharedSnapshotStore.load()
        pageSession.currentMemorySnapshot = latestSnapshot
        pageSession.batterySN = latestSnapshot?.batterySN
        activeProfileId = latestSnapshot?.deviceId ?? SharedSnapshotStore.activeDeviceId
        ChargingAndCareManager.shared.reloadCareState(for: activeProfileId)
        BatteryIntelligenceCenter.shared.refreshActiveAnomalies(for: latestSnapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// 供骑行结束时回收挂起的后台断线重连定时器，避免停骑后仍在后台持续发起重连
    func cancelRideBackgroundReconnectIfIdle() {
        isRideActiveInBackground = false
        rideReconnectAttemptCount = 0
        reconnectBackoffTask?.cancel()
        reconnectBackoffTask = nil
        if !isAppInForeground && !isConnected && hasPendingSystemReconnect, let p = targetPeripheral {
            hasPendingSystemReconnect = false
            if centralManager.state == .poweredOn {
                centralManager.cancelPeripheralConnection(p)
            }
        }
    }

    // MARK: - 前后台生命周期调度
    func handleScenePhase(isActive: Bool, isRiding: Bool) {
        isAppInForeground = isActive
        isRideActiveInBackground = isRiding

        if isActive {
            backgroundDisconnectTask?.cancel()
            backgroundDisconnectTask = nil
            endBLEReleaseBackgroundTask()
            pageSession.autoPollInterval = 3.0

            if !isConnected, !isScanningList, centralManager.state == .poweredOn, boundDeviceUUIDString != nil {
                connectOrScan()
            } else if isConnected && !pageSession.isActivelyReadingBlock {
                pageSession.startReadingPage()
            }
        } else {
            stopInteractiveDeviceScan()
            if isRiding {
                backgroundDisconnectTask?.cancel()
                pageSession.autoPollInterval = 15.0
                lastLog = "后台骑行模式：15 秒低功耗采样中"
            } else {
                reconnectBackoffTask?.cancel()
                backgroundDisconnectTask?.cancel()
                endBLEReleaseBackgroundTask()
                if isConnected || hasPendingSystemReconnect {
                    bleReleaseBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "com.bydtool.bydbattery.bleRelease") { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self = self else { return }
                            self.backgroundDisconnectTask?.cancel()
                            if !self.isAppInForeground && !RidingManager.shared.isRecording && (self.isConnected || self.hasPendingSystemReconnect) {
                                self.disconnect()
                                self.lastLog = "系统后台挂起前已安全释放蓝牙连接"
                            }
                            self.endBLEReleaseBackgroundTask()
                        }
                    }
                }
                backgroundDisconnectTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    guard !Task.isCancelled, let self = self else { return }
                    defer { self.endBLEReleaseBackgroundTask() }
                    guard !self.isAppInForeground else { return }
                    if !RidingManager.shared.isRecording && (self.isConnected || self.hasPendingSystemReconnect) {
                        self.disconnect()
                        self.lastLog = "后台静置已自动释放蓝牙连接"
                    }
                }
            }
        }
    }

    // MARK: - 定向重连与可视化扫描列表（含重复点击握手防抖）
    func connectOrScan() {
        guard centralManager.state == .poweredOn else {
            let desc = Self.describeUnavailableBluetoothState(centralManager.state)
            connectionStatusText = desc.status
            lastLog = desc.log
            return
        }

        guard let uuidStr = boundDeviceUUIDString,
              let uuid = UUID(uuidString: uuidStr) else {
            connectionStatusText = "尚未绑定电池"
            lastLog = "请点击“搜索电池”从附近蓝牙列表中选择您的车辆"
            return
        }

        // 防抖：若已对该目标处于连接握手中或定向扫描中，忽略快速重复点击
        if let current = targetPeripheral, current.identifier == uuid {
            if isConnected {
                if !pageSession.isActivelyReadingBlock {
                    pageSession.startReadingPage()
                }
                return
            }
            if hasPendingSystemReconnect || current.state == .connecting {
                return
            }
        }
        if isTargetedReconnectScan {
            return
        }

        reconnectBackoffTask?.cancel()
        let savedProfile = BatteryProfileStore.profile(for: uuidStr)
        let displayLabel = savedProfile?.displayName ?? boundDeviceName ?? String(uuidStr.prefix(8))

        // 重连前精确对齐目标电池的已知 SN，防止残留其他电池的临时 SN
        pendingCandidateName = displayLabel
        pendingCandidateSN = savedProfile?.batterySN
        pageSession.batterySN = savedProfile?.batterySN
        pageSession.currentMemorySnapshot = SharedSnapshotStore.load(for: uuidStr)

        if let known = centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
            if let old = targetPeripheral, old.identifier != known.identifier {
                pageSession.stop()
                targetPeripheral = known
                centralManager.cancelPeripheralConnection(old)
            } else {
                targetPeripheral = known
            }
            connectionStatusText = "正在重连 \(displayLabel)..."
            lastLog = "正在定向握手（若靠近仍连不上，请确认微信后台已划掉电池小程序）"
            known.delegate = self
            hasPendingSystemReconnect = true
            centralManager.connect(known, options: nil)

            scanTimeoutTask?.cancel()
            scanTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled, let self = self, !self.isConnected else { return }
                if let p = self.targetPeripheral, p.identifier == uuid, !self.isRideActiveInBackground, !RidingManager.shared.isRecording {
                    self.hasPendingSystemReconnect = false
                    self.centralManager.cancelPeripheralConnection(p)
                }
                self.connectionStatusText = "未在附近响应"
                self.lastLog = "不在蓝牙范围内，或单路蓝牙正被微信后台小程序占用"
            }
        } else {
            isTargetedReconnectScan = true
            isScanningList = false
            connectionStatusText = "正在寻找 \(displayLabel)..."
            lastLog = "请靠近车辆 1~2 米内（确保后台已关闭电池小程序）"
            centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

            scanTimeoutTask?.cancel()
            scanTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled, let self = self, self.isTargetedReconnectScan, !self.isConnected else { return }
                self.isTargetedReconnectScan = false
                self.centralManager.stopScan()
                self.connectionStatusText = "未在附近发现电池"
                self.lastLog = "距离过远或蓝牙被占用，靠近后点刷新或重新搜索"
            }
        }
    }

    func startInteractiveDeviceScan() {
        guard centralManager.state == .poweredOn else {
            let desc = Self.describeUnavailableBluetoothState(centralManager.state)
            connectionStatusText = desc.status
            lastLog = desc.log
            return
        }

        scanTimeoutTask?.cancel()
        reconnectBackoffTask?.cancel()
        isTargetedReconnectScan = false
        lastCompatibilityError = nil

        if !isConnected, hasPendingSystemReconnect, let pending = targetPeripheral {
            hasPendingSystemReconnect = false
            centralManager.cancelPeripheralConnection(pending)
        }

        discoveredDevices.removeAll()

        if isConnected, let current = targetPeripheral {
            let item = DiscoveredBLEBattery(
                id: current.identifier,
                peripheral: current,
                name: current.name ?? boundDeviceName ?? "当前已连接电池",
                rssi: currentRSSI ?? -55,
                batterySN: latestSnapshot?.batterySN,
                hasUARTServiceInAdv: true,
                lastSeen: Date()
            )
            discoveredDevices.append(item)
        }

        isScanningList = true
        centralManager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )

        scanTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled, let self = self, self.isScanningList else { return }
            self.stopInteractiveDeviceScan()
        }
    }

    func stopInteractiveDeviceScan() {
        scanTimeoutTask?.cancel()
        scanTimeoutTask = nil
        if isScanningList {
            isScanningList = false
            if centralManager.state == .poweredOn {
                centralManager.stopScan()
            }
        }
    }

    func selectAndConnect(_ item: DiscoveredBLEBattery) {
        stopInteractiveDeviceScan()
        reconnectBackoffTask?.cancel()
        rideReconnectAttemptCount = 0
        lastCompatibilityError = nil

        // 防抖：若已连上或正在连接同一外设，不重复发起连接
        if let current = targetPeripheral, current.identifier == item.id {
            if isConnected || hasPendingSystemReconnect || current.state == .connecting {
                return
            }
        }

        let previousPeripheral = targetPeripheral
        let existingSavedSN = BatteryProfileStore.profile(for: item.id.uuidString)?.batterySN

        // 先将 targetPeripheral 指向新设备再断开旧设备，确保旧设备的异步 didDisconnectPeripheral 回调被标识符守卫拦截
        pageSession.stop()
        isConnected = false
        isPollingStarted = false
        rxCharacteristic = nil

        targetPeripheral = item.peripheral
        item.peripheral.delegate = self
        pendingCandidateName = item.name
        pendingCandidateSN = item.batterySN ?? existingSavedSN
        pageSession.batterySN = item.batterySN ?? existingSavedSN
        pageSession.currentMemorySnapshot = SharedSnapshotStore.load(for: item.id.uuidString)
        currentRSSI = item.rssi
        hasPendingSystemReconnect = true

        if let old = previousPeripheral, old.identifier != item.id, centralManager.state == .poweredOn {
            centralManager.cancelPeripheralConnection(old)
        }

        connectionStatusText = "正在连接 \(item.name)..."
        lastLog = "正在握手并校验 BMS 串口特征 (6E400001)..."
        centralManager.connect(item.peripheral, options: nil)

        scanTimeoutTask?.cancel()
        scanTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self = self, !self.isConnected,
                  self.targetPeripheral?.identifier == item.id else { return }
            self.hasPendingSystemReconnect = false
            if self.centralManager.state == .poweredOn {
                self.centralManager.cancelPeripheralConnection(item.peripheral)
            }
            self.connectionStatusText = "连接响应超时"
            self.lastLog = "握手超时，请确认设备在 2 米内且未被小程序占用后重试"
        }
    }

    func unbindCurrentBattery() {
        disconnect()
        defaults.removeObject(forKey: savedUUIDKey)
        defaults.removeObject(forKey: savedNameKey)
        boundDeviceUUIDString = nil
        boundDeviceName = nil
        pendingCandidateName = nil
        pendingCandidateSN = nil
        connectionStatusText = "已解除蓝牙绑定"
        lastLog = "历史档案仍保留，点击“搜索电池”可绑定新设备"
    }

    func manualRefreshNow() {
        rideReconnectAttemptCount = 0
        guard isConnected else {
            connectOrScan()
            return
        }
        if !pageSession.isActivelyReadingBlock {
            pageSession.startReadingPage()
        }
    }

    func disconnect() {
        scanTimeoutTask?.cancel()
        backgroundDisconnectTask?.cancel()
        endBLEReleaseBackgroundTask()
        reconnectBackoffTask?.cancel()
        isTargetedReconnectScan = false
        isScanningList = false
        hasPendingSystemReconnect = false
        rideReconnectAttemptCount = 0
        currentRSSI = nil
        rxCharacteristic = nil
        pendingCandidateName = nil
        pendingCandidateSN = nil

        let oldPeripheral = targetPeripheral
        targetPeripheral = nil

        pageSession.stop()
        isPollingStarted = false
        isConnected = false

        if centralManager.state == .poweredOn {
            centralManager.stopScan()
            if let p = oldPeripheral {
                centralManager.cancelPeripheralConnection(p)
            }
        }
        connectionStatusText = "未在车旁 / 已断开"
        ChargingAndCareManager.shared.handleBLEDisconnected()
    }

    // MARK: - 模拟沙盒注入、一键清告警与红点自动自检
    func injectSimulatorSample() {
        injectDebugScenario(.healthyCommute)
    }

    func injectDebugScenario(_ scenario: DebugSampleScenario) {
        if scenario == .overnightFullChargeJump {
            let curId = latestSnapshot?.deviceId
            let targetDevId = (curId?.hasPrefix("SIMULATOR-") == true) ? (curId ?? "SIMULATOR-FD9Y0449") : "SIMULATOR-FD9Y0449"
            BatteryIntelligenceCenter.shared.backdateAnchorForOvernightSimulation(deviceId: targetDevId, hoursAgo: 6.0)
        }
        let simPrev = (latestSnapshot?.deviceId.hasPrefix("SIMULATOR-") == true) ? latestSnapshot : nil
        let sample = BatteryIntelligenceCenter.buildDebugSnapshot(for: scenario, previous: simPrev)
        latestSnapshot = sample
        activeProfileId = sample.deviceId
        pageSession.currentMemorySnapshot = sample
        SharedSnapshotStore.save(sample, makeActive: true, forceReloadWidget: true)
        if RidingManager.shared.rideSummaries.isEmpty && !RidingManager.shared.isRecording { SharedRideStore.save(.sample, forceReloadWidget: true) }
        savedProfiles = BatteryProfileStore.loadAll()
        ChargingAndCareManager.shared.handleSnapshot(sample)
        BatteryIntelligenceCenter.shared.processIncomingSnapshot(sample, isFullPage: true, resetDismissedForTest: true)
        lastLog = "已注入测试场景：\(scenario.rawValue)"
    }

    private func sanitizedCycleCount(for deviceId: String, current: Int?) -> Int? {
        if deviceId == "SIMULATOR-FD8820" { return 6 }
        if deviceId.hasPrefix("SIMULATOR-") { return 14 }
        if !isConnected && current == 186 { return nil }
        return current
    }

    func resetTestAlertsAndRestoreHealthy() {
        ChargingAndCareManager.shared.stopChargingSessionManually()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        Task {
            try? await UNUserNotificationCenter.current().setBadgeCount(0)
        }

        let allSnaps = SharedSnapshotStore.loadAllByDevice()
        let currentActiveId = latestSnapshot?.deviceId ?? activeProfileId

        for (devId, snap) in allSnaps {
            let isSimulatorDevice = devId.hasPrefix("SIMULATOR-")
            let hasAnomalies = isSimulatorDevice && !BatteryIntelligenceCenter.evaluateAnomalies(for: snap).isEmpty
            let hasSandboxCycleResidue = (!isConnected && snap.cycleCount == 186)
            guard hasAnomalies || hasSandboxCycleResidue else { continue }

            let cells = snap.effectiveCellCount
            let rated = snap.effectiveRatedAh
            let restoredCycles = sanitizedCycleCount(for: devId, current: snap.cycleCount)
            let isSecondSim = (devId == "SIMULATOR-FD8820")

            let cleanSnap: BatterySnapshot
            if hasAnomalies {
                cleanSnap = BatterySnapshot(
                    deviceId: devId,
                    deviceName: snap.deviceName,
                    batterySN: snap.batterySN,
                    socExact: isSecondSim ? 91.0 : 76.5,
                    socPercent: isSecondSim ? 91 : 77,
                    sohPercent: 100.0,
                    totalVoltage: Double(cells) * (isSecondSim ? 3.344 : 3.323),
                    currentAmps: 0.00,
                    remainingAh: rated * (isSecondSim ? 0.91 : 0.765),
                    ratedAh: rated,
                    cellTempC: 19.0,
                    mosTempC: 19.5,
                    maxCellVoltage: isSecondSim ? 3.345 : 3.324,
                    minCellVoltage: isSecondSim ? 3.343 : 3.322,
                    hasHardwareFault: false,
                    cycleCount: restoredCycles,
                    cellCount: cells,
                    cellVoltages: Array(repeating: isSecondSim ? 3.344 : 3.323, count: cells),
                    rawFaultHex: nil,
                    timestamp: Date()
                )
            } else {
                var copy = snap
                copy.cycleCount = restoredCycles
                cleanSnap = copy
            }

            let isCurrent = (devId == currentActiveId)
            SharedSnapshotStore.save(cleanSnap, makeActive: isCurrent, forceReloadWidget: false)
            BatteryIntelligenceCenter.shared.removeAnchor(for: devId)
            BatteryIntelligenceCenter.shared.processIncomingSnapshot(cleanSnap, isFullPage: true)

            if isCurrent {
                latestSnapshot = cleanSnap
                pageSession.currentMemorySnapshot = cleanSnap
            }
        }

        BatteryIntelligenceCenter.shared.resetAllAnomaliesAndSandboxPollution()

        if let refreshed = SharedSnapshotStore.load() {
            latestSnapshot = refreshed
            pageSession.currentMemorySnapshot = refreshed
        }
        savedProfiles = BatteryProfileStore.loadAll()
        ChargingAndCareManager.shared.reloadCareState(for: currentActiveId)
        WidgetCenter.shared.reloadAllTimelines()
        lastLog = "已清空全部测试告警并恢复健康状态"
    }

    func runRedDotSandboxSelfTest() {
        sandboxTestTask?.cancel()
        isRunningSandboxSelfTest = true

        let backupSnapshot: BatterySnapshot? = {
            guard var snap = latestSnapshot,
                  BatteryIntelligenceCenter.evaluateAnomalies(for: snap).isEmpty else {
                return nil
            }
            snap.cycleCount = sanitizedCycleCount(for: snap.deviceId, current: snap.cycleCount)
            return snap
        }()

        injectDebugScenario(.cellWeakAndFault)
        let injectedCount = BatteryIntelligenceCenter.shared.activeAnomalies.count
        sandboxSelfTestMessage = "第 1/2 步：已注入 \(injectedCount) 项故障（底部「健康与充电」已亮起红色角标 \(injectedCount)），2 秒后自动清除..."

        sandboxTestTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled, let self = self else { return }
            self.resetTestAlertsAndRestoreHealthy()

            if let original = backupSnapshot {
                self.latestSnapshot = original
                self.pageSession.currentMemorySnapshot = original
                SharedSnapshotStore.save(original, makeActive: true, forceReloadWidget: false)
                BatteryIntelligenceCenter.shared.removeAnchor(for: original.deviceId)
                BatteryIntelligenceCenter.shared.processIncomingSnapshot(original, isFullPage: true)
                BatteryIntelligenceCenter.shared.resetAllAnomaliesAndSandboxPollution()
                WidgetCenter.shared.reloadAllTimelines()
            }

            let remaining = BatteryIntelligenceCenter.shared.activeAnomalies.count
            self.isRunningSandboxSelfTest = false
            self.sandboxSelfTestMessage = remaining == 0
                ? "自检通过：实时异常数 = 0，底部红点已消除，并已原样还原测试前电池数据。"
                : "自检提示：仍有 \(remaining) 项活跃异常未清除。"
        }
    }

    // MARK: - CBCentralManagerDelegate（含系统关蓝牙停轮询与跨外设回调隔离）
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if boundDeviceUUIDString != nil && !isConnected && !isScanningList && isAppInForeground {
                connectOrScan()
            } else if boundDeviceUUIDString == nil {
                connectionStatusText = "尚未绑定电池"
                lastLog = "蓝牙已就绪，点击“搜索电池”选择您的车型设备"
            }
        } else {
            // 系统蓝牙关闭、权限撤销或服务重置时，立即停止分块轮询任务并通知灵动岛切离线推算
            scanTimeoutTask?.cancel()
            backgroundDisconnectTask?.cancel()
            reconnectBackoffTask?.cancel()
            pageSession.stop()

            isConnected = false
            isPollingStarted = false
            isScanningList = false
            isTargetedReconnectScan = false
            hasPendingSystemReconnect = false
            currentRSSI = nil
            rxCharacteristic = nil

            let desc = Self.describeUnavailableBluetoothState(central.state)
            connectionStatusText = desc.status
            lastLog = desc.log
            ChargingAndCareManager.shared.handleBLEDisconnected()
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        if isTargetedReconnectScan {
            guard peripheral.identifier.uuidString == boundDeviceUUIDString else { return }
            let advSN = Self.extractPrintableSN(from: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
            let knownSN = BatteryProfileStore.profile(for: peripheral.identifier.uuidString)?.batterySN
            pendingCandidateSN = advSN ?? knownSN
            pageSession.batterySN = advSN ?? knownSN

            isTargetedReconnectScan = false
            scanTimeoutTask?.cancel()
            central.stopScan()
            targetPeripheral = peripheral
            peripheral.delegate = self
            hasPendingSystemReconnect = true
            let label = BatteryProfileStore.profile(for: peripheral.identifier.uuidString)?.displayName ?? boundDeviceName ?? peripheral.name ?? "爱车电池"
            connectionStatusText = "正在连接 \(label)..."
            central.connect(peripheral, options: nil)
            return
        }

        guard isScanningList else { return }

        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (advName?.isEmpty == false ? advName : pName) ?? ""

        let advServices = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasUART = advServices.contains(Self.serviceUUID)
        let sn = Self.extractPrintableSN(from: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)

        guard !resolvedName.isEmpty || hasUART || sn != nil else { return }

        let savedNickname = BatteryProfileStore.profile(for: peripheral.identifier.uuidString)?.displayName
        let rawTitle = resolvedName.isEmpty ? "未命名 BMS (\(String(peripheral.identifier.uuidString.prefix(6))))" : resolvedName
        let displayName: String = {
            if let nick = savedNickname, nick != rawTitle {
                return "\(nick) (\(rawTitle))"
            }
            return rawTitle
        }()
        let cleanRSSI = (RSSI.intValue == 127 || RSSI.intValue >= 0) ? -95 : RSSI.intValue

        let entry = DiscoveredBLEBattery(
            id: peripheral.identifier,
            peripheral: peripheral,
            name: displayName,
            rssi: cleanRSSI,
            batterySN: sn,
            hasUARTServiceInAdv: hasUART,
            lastSeen: Date()
        )

        if let idx = discoveredDevices.firstIndex(where: { $0.id == entry.id }) {
            var existing = discoveredDevices[idx]
            let rssiDiff = abs(existing.rssi - cleanRSSI)
            if existing.name != displayName || (existing.batterySN == nil && sn != nil) || rssiDiff >= 4 {
                existing.name = displayName
                existing.rssi = cleanRSSI
                if let sn = sn { existing.batterySN = sn }
                if hasUART { existing.hasUARTServiceInAdv = true }
                existing.lastSeen = Date()
                discoveredDevices[idx] = existing
            }
        } else {
            discoveredDevices.append(entry)
            sortDiscoveredDevices()
        }
    }

    private func sortDiscoveredDevices() {
        let boundID = boundDeviceUUIDString
        let savedIDs = Set(savedProfiles.map(\.deviceId))
        discoveredDevices.sort { a, b in
            let aBound = (a.id.uuidString == boundID)
            let bBound = (b.id.uuidString == boundID)
            if aBound != bBound { return aBound }

            let aKnown = savedIDs.contains(a.id.uuidString)
            let bKnown = savedIDs.contains(b.id.uuidString)
            if aKnown != bKnown { return aKnown }

            if a.isLikelyCompatibleBMS != b.isLikelyCompatibleBMS {
                return a.isLikelyCompatibleBMS
            }
            return a.rssi > b.rssi
        }
    }

    static func extractPrintableSN(from data: Data?) -> String? {
        guard let data = data, data.count >= 10 else { return nil }
        let slice = data.prefix(24)
        var chars: [UInt8] = []
        for b in slice {
            let isDigit = (0x30...0x39).contains(b)
            let isUpper = (0x41...0x5A).contains(b)
            let isLower = (0x61...0x7A).contains(b)
            if isDigit || isUpper || isLower || b == 0x2D || b == 0x5F {
                chars.append(b)
            } else if chars.count >= 12 {
                break
            } else {
                return nil
            }
        }
        guard chars.count >= 12 else { return nil }
        return String(bytes: chars, encoding: .ascii)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        scanTimeoutTask?.cancel()
        reconnectBackoffTask?.cancel()
        hasPendingSystemReconnect = false
        isConnected = true
        isPollingStarted = false
        rxCharacteristic = nil
        let label = BatteryProfileStore.profile(for: peripheral.identifier.uuidString)?.displayName
            ?? pendingCandidateName
            ?? peripheral.name
            ?? boundDeviceName
            ?? "电池"
        connectionStatusText = "正在校验 \(label)..."
        peripheral.readRSSI()
        peripheral.discoverServices([Self.serviceUUID])
        let targetUUID = peripheral.identifier
        scanTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self = self, self.targetPeripheral?.identifier == targetUUID, self.isConnected, !self.isPollingStarted else { return }
            self.connectionStatusText = "蓝牙握手超时"
            self.lastLog = "电池服务响应超时，请靠近车辆重试（确认其他小程序未占用蓝牙）"
            self.centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        scanTimeoutTask?.cancel()
        hasPendingSystemReconnect = false
        isConnected = false
        currentRSSI = nil
        connectionStatusText = "连接未成功"
        lastLog = error?.localizedDescription ?? "请确认距离在 2 米内且其他小程序未占用蓝牙"
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // 关键并发防线：忽略已被切换淘汰的旧外设延迟断连回调，保护当前新外设连接状态
        guard peripheral.identifier == targetPeripheral?.identifier else { return }

        hasPendingSystemReconnect = false
        isConnected = false
        isPollingStarted = false
        currentRSSI = nil
        rxCharacteristic = nil
        pageSession.stop()
        ChargingAndCareManager.shared.handleBLEDisconnected()

        if let compatErr = lastCompatibilityError {
            connectionStatusText = "设备协议不兼容"
            lastLog = compatErr
            return
        }

        connectionStatusText = "已离开蓝牙范围"
        if let error = error {
            lastLog = "蓝牙已断开（\(error.localizedDescription)）"
        }

        // 骑行期间若信号边缘断线，采用指数退避（1s, 2s, 4s, 8s, 16s, 30s）重连，避免 0ms 瞬时重连风暴耗电
        if !isScanningList,
           (RidingManager.shared.isRecording || isRideActiveInBackground),
           peripheral.identifier.uuidString == boundDeviceUUIDString,
           central.state == .poweredOn {
            let backoffSeconds = Self.computeReconnectBackoffSeconds(attempt: rideReconnectAttemptCount)
            rideReconnectAttemptCount += 1

            reconnectBackoffTask?.cancel()
            reconnectBackoffTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
                guard !Task.isCancelled,
                      let self = self,
                      !self.isConnected,
                      !self.isScanningList,
                      (RidingManager.shared.isRecording || self.isRideActiveInBackground),
                      self.centralManager.state == .poweredOn,
                      self.targetPeripheral?.identifier == peripheral.identifier else { return }
                peripheral.delegate = self
                self.hasPendingSystemReconnect = true
                self.centralManager.connect(peripheral, options: nil)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        guard error == nil, RSSI.intValue < 0, RSSI.intValue != 127 else { return }
        currentRSSI = RSSI.intValue
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier else { return }
        if let error = error { scanTimeoutTask?.cancel(); connectionStatusText = "服务读取异常"; lastLog = "蓝牙服务发现失败（\(error.localizedDescription)）"; centralManager.cancelPeripheralConnection(peripheral); return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            let devTitle = pendingCandidateName ?? peripheral.name ?? "所选设备"
            lastCompatibilityError = "“\(devTitle)”未暴露 6E400001 串口服务，不支持当前 BMS 协议，请重新选择"
            lastLog = lastCompatibilityError ?? "服务不兼容"
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([Self.rxWriteUUID, Self.txNotifyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let peripheral = service.peripheral,
              peripheral.identifier == targetPeripheral?.identifier else { return }

        var foundTX: CBCharacteristic?
        for char in service.characteristics ?? [] {
            if char.uuid == Self.rxWriteUUID {
                rxCharacteristic = char
            } else if char.uuid == Self.txNotifyUUID {
                foundTX = char
            }
        }

        guard rxCharacteristic != nil, let tx = foundTX else {
            let devTitle = pendingCandidateName ?? peripheral.name ?? "所选设备"
            lastCompatibilityError = "“\(devTitle)”缺少 BMS 读写特征值 (6E400002/03)，请切换其他设备"
            lastLog = lastCompatibilityError ?? "特征不兼容"
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }

        let devId = peripheral.identifier.uuidString
        let rawBLE = peripheral.name ?? pendingCandidateName ?? "BYD Battery"
        let existingProfile = BatteryProfileStore.profile(for: devId)
        let displayTitle = existingProfile?.displayName ?? rawBLE

        defaults.set(devId, forKey: savedUUIDKey)
        defaults.set(displayTitle, forKey: savedNameKey)
        boundDeviceUUIDString = devId
        boundDeviceName = displayTitle
        activeProfileId = devId
        connectionStatusText = "已连接 \(displayTitle)"

        if let existingSnap = SharedSnapshotStore.load(for: devId) {
            latestSnapshot = existingSnap
            pageSession.currentMemorySnapshot = existingSnap
        } else if latestSnapshot?.deviceId != devId {
            pageSession.currentMemorySnapshot = nil
        }

        // 严格为当前连接外设赋值专属 SN（无则置 nil），阻断跨电池 SN 污染
        pageSession.batterySN = pendingCandidateSN ?? existingProfile?.batterySN

        peripheral.setNotifyValue(true, for: tx)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == targetPeripheral?.identifier, characteristic.uuid == Self.txNotifyUUID else { return }
        if let error = error { scanTimeoutTask?.cancel(); connectionStatusText = "通知订阅失败"; lastLog = "数据通道开启失败（\(error.localizedDescription)）"; centralManager.cancelPeripheralConnection(peripheral); return }
        guard characteristic.isNotifying else { scanTimeoutTask?.cancel(); connectionStatusText = "数据通道已关闭"; centralManager.cancelPeripheralConnection(peripheral); return }
        guard !isPollingStarted else { return }
        scanTimeoutTask?.cancel()

        let devId = peripheral.identifier.uuidString
        isPollingStarted = true
        pageSession.deviceId = devId
        pageSession.deviceName = peripheral.name ?? pendingCandidateName ?? boundDeviceName ?? "BYD Battery"
        pageSession.batterySN = pendingCandidateSN ?? BatteryProfileStore.profile(for: devId)?.batterySN
        pageSession.autoPollInterval = isAppInForeground ? 3.0 : 15.0
        pageSession.startReadingPage()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let peripheral = characteristic.service?.peripheral,
              peripheral.identifier == targetPeripheral?.identifier else { return }
        guard error == nil,
              characteristic.uuid == Self.txNotifyUUID,
              let data = characteristic.value else { return }
        pageSession.didReceiveNotification(data)
    }
}
