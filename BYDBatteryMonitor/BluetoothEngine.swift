import Foundation
import CoreBluetooth
import Combine
import ActivityKit
import UserNotifications

// MARK: - 0. 扫描发现的蓝牙外设条目模型（供可搜索设备列表展示与筛选）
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

    /// 识别是否具备常见两轮车锂电 BMS 广播特征（支持置顶推荐，但不限制手动选择其他名称车型）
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

// MARK: - 1. 充电离线推算灵动岛、充满通知与磷酸铁锂养护管家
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
        refreshNotificationAuthStatus()
        isLiveActivityRunning = !Activity<ChargingActivityAttributes>.activities.isEmpty
    }

    func reloadCareState() {
        careState = LiFePO4CareStore.load()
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
        let prefs = VehiclePreferencesStore.load()

        var careChanged = false
        if snap.isNearFullCharge {
            careState.lastFullChargeDate = snap.timestamp
            careChanged = true
        }
        if snap.currentAmps < -1.0, let delta = snap.cellDeltaMV {
            if delta > (careState.maxRecordedLoadDeltaMV ?? 0) {
                careState.maxRecordedLoadDeltaMV = delta
                careChanged = true
            }
        }
        if careChanged {
            LiFePO4CareStore.save(careState)
        }

        subZeroHazardActive = snap.isSubZeroChargingHazard
        if snap.isSubZeroChargingHazard && Date().timeIntervalSince(lastSubZeroNotifyDate) > 3600 {
            lastSubZeroNotifyDate = Date()
            requestNotificationPermission()
            Self.scheduleNotification(
                id: subZeroNotifyID,
                title: "磷酸铁锂低温充电风险提醒",
                body: String(format: "当前电芯温度 %.1f°C 且正在充电，零度附近充电易引起析锂损伤电池寿命，建议移至温暖环境。", snap.cellTempC),
                afterSeconds: 2
            )
        }

        if snap.currentAmps > 0.30, let newSession = ActiveChargingSession.compute(from: snap, prefs: prefs) {
            nonChargingConfirmCount = 0
            let isFirstDetect = (activeSession == nil)
            activeSession = newSession
            ActiveChargingStore.save(newSession)

            if isFirstDetect {
                requestNotificationPermission()
            }
            syncLiveActivityAndNotifications(with: newSession, forceUpdate: isFirstDetect)
        } else if activeSession != nil {
            nonChargingConfirmCount += 1
            if nonChargingConfirmCount >= 2 {
                stopChargingSessionManually()
            }
        }
    }

    func handleBLEDisconnected() {
        guard var session = activeSession else { return }
        session.isLiveBLE = false
        activeSession = session
        ActiveChargingStore.save(session)
        syncLiveActivityAndNotifications(with: session, forceUpdate: true)
    }

    func stopChargingSessionManually() {
        nonChargingConfirmCount = 0
        activeSession = nil
        ActiveChargingStore.clear()
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [fullNotifyID, almostFullNotifyID]
        )
        Task {
            for activity in Activity<ChargingActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            self.isLiveActivityRunning = false
        }
    }

    func markFullChargedToday() {
        careState.lastFullChargeDate = Date()
        LiFePO4CareStore.save(careState)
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

        if let existing = Activity<ChargingActivityAttributes>.activities.first {
            isLiveActivityRunning = true
            Task {
                let content = ActivityContent(state: state, staleDate: session.estimatedFullDate.addingTimeInterval(1800))
                await existing.update(content)
            }
        } else {
            let attrs = ChargingActivityAttributes(vehicleName: session.vehicleName, ratedAh: session.ratedAh)
            let content = ActivityContent(state: state, staleDate: session.estimatedFullDate.addingTimeInterval(1800))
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

// MARK: - 2. 亚迪 F403 协议分块读取会话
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
            guard let upperHex = Self.toUpperHexASCII(byte) else {
                asciiBuffer.removeAll()
                continue
            }
            asciiBuffer.append(upperHex)

            if let headerIdx = Self.findHeaderF403(in: asciiBuffer) {
                if headerIdx > 0 { asciiBuffer.removeFirst(headerIdx) }
            } else {
                if asciiBuffer.count > 3 { asciiBuffer.removeFirst(asciiBuffer.count - 3) }
                continue
            }

            guard asciiBuffer.count >= 6 else { continue }
            guard let n = Self.parseHexByte(hi: asciiBuffer[4], lo: asciiBuffer[5]), n <= 64 else {
                abortPageAndDrain(reason: "应答长度字段异常")
                return
            }

            let expectedAsciiCount = 2 * (3 + Int(n) + 2)
            guard asciiBuffer.count >= expectedAsciiCount else { continue }

            let frameASCII = Array(asciiBuffer.prefix(expectedAsciiCount))
            asciiBuffer.removeFirst(expectedAsciiCount)

            guard let rawBytes = Self.decodeASCIIHex(frameASCII),
                  Self.verifyCRC16Modbus(rawBytes) else {
                abortPageAndDrain(reason: "CRC-16 校验未通过")
                return
            }

            if n != currentBlock.expectedPayloadBytes { continue }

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
                   previousSnapshot: SharedSnapshotStore.load()
               ) {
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
            previousSnapshot: SharedSnapshotStore.load()
        ) else {
            abortPageAndDrain(reason: "整页总压或串数越界")
            return
        }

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

    private static func verifyCRC16Modbus(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 5 else { return false }
        var crc: UInt16 = 0xFFFF
        for b in bytes[0..<(bytes.count - 2)] {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                crc = (crc & 0x0001) != 0 ? ((crc >> 1) ^ 0xA001) : (crc >> 1)
            }
        }
        let received = UInt16(bytes[bytes.count - 2]) | (UInt16(bytes[bytes.count - 1]) << 8)
        return crc == received
    }
}

// MARK: - 3. 蓝牙多设备扫描、连接校验与前后台功耗调度管理器
@MainActor
final class BYDBatteryBLEManager: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let shared = BYDBatteryBLEManager()

    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let rxWriteUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let txNotifyUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    @Published var connectionStatusText: String = "未连接"
    @Published var isConnected: Bool = false
    @Published var latestSnapshot: BatterySnapshot? = SharedSnapshotStore.load()
    @Published var lastLog: String = "准备就绪"

    // V1.4 可搜索蓝牙设备列表与绑定记忆状态
    @Published var discoveredDevices: [DiscoveredBLEBattery] = []
    @Published var isScanningList: Bool = false
    @Published var boundDeviceUUIDString: String?
    @Published var boundDeviceName: String?
    @Published var lastCompatibilityError: String? = nil

    private let savedUUIDKey = "bound_byd_peripheral_uuid"
    private let savedNameKey = "bound_byd_peripheral_name"

    private var centralManager: CBCentralManager!
    private var targetPeripheral: CBPeripheral?
    private var rxCharacteristic: CBCharacteristic?
    private let pageSession = YadiF403PageSession()
    private var isPollingStarted = false
    private var isAppInForeground = true
    private var isRideActiveInBackground = false
    private var isTargetedReconnectScan = false
    private var pendingCandidateName: String?
    private var pendingCandidateSN: String?

    private var scanTimeoutTask: Task<Void, Never>?
    private var backgroundDisconnectTask: Task<Void, Never>?

    private var defaults: UserDefaults {
        UserDefaults(suiteName: SharedSnapshotStore.appGroupID) ?? .standard
    }

    override init() {
        super.init()
        boundDeviceUUIDString = defaults.string(forKey: savedUUIDKey)
        boundDeviceName = defaults.string(forKey: savedNameKey) ?? latestSnapshot?.deviceName
        setupSessionCallbacks()
        centralManager = CBCentralManager(delegate: self, queue: .main)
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
            self?.latestSnapshot = snapshot
            self?.lastCompatibilityError = nil
            self?.lastLog = isFullPage ? "已同步完整电芯数据" : "已极速同步核心参数"
            SharedSnapshotStore.save(snapshot)
            ChargingAndCareManager.shared.handleSnapshot(snapshot)
            if isFullPage {
                RidingManager.shared.recordLiveBMSSample(snapshot)
            }
        }

        pageSession.onStatusLog = { [weak self] msg in
            self?.lastLog = msg
        }
    }

    // MARK: - 前后台生命周期调度
    func handleScenePhase(isActive: Bool, isRiding: Bool) {
        isAppInForeground = isActive
        isRideActiveInBackground = isRiding

        if isActive {
            backgroundDisconnectTask?.cancel()
            backgroundDisconnectTask = nil
            pageSession.autoPollInterval = 3.0

            if !isConnected, centralManager.state == .poweredOn, boundDeviceUUIDString != nil {
                connectOrScan()
            } else if isConnected {
                pageSession.startReadingPage()
            }
        } else {
            stopInteractiveDeviceScan()
            if isRiding {
                backgroundDisconnectTask?.cancel()
                pageSession.autoPollInterval = 15.0
                lastLog = "后台骑行模式：15 秒低功耗采样中"
            } else {
                backgroundDisconnectTask?.cancel()
                backgroundDisconnectTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !Task.isCancelled, let self = self, !self.isAppInForeground else { return }
                    if !RidingManager.shared.isRecording && self.isConnected {
                        self.disconnect()
                        self.lastLog = "后台静置已自动释放蓝牙连接"
                    }
                }
            }
        }
    }

    // MARK: - 定向重连已绑定设备 & 可视化多车型扫描列表
    func connectOrScan() {
        guard centralManager.state == .poweredOn else {
            lastLog = "请确认手机蓝牙已开启"
            return
        }

        guard let uuidStr = boundDeviceUUIDString,
              let uuid = UUID(uuidString: uuidStr) else {
            connectionStatusText = "尚未绑定电池"
            lastLog = "请点击“搜索电池”从附近蓝牙列表中选择您的车辆"
            return
        }

        if let known = centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
            let label = boundDeviceName ?? known.name ?? String(uuidStr.prefix(8))
            connectionStatusText = "自动重连 \(label)..."
            lastLog = "正在定向连接已绑定电池 \(label)"
            pendingCandidateName = label
            targetPeripheral = known
            known.delegate = self
            centralManager.connect(known, options: nil)
        } else {
            // 系统蓝牙缓存刷新后通过定向 UUID 广播找回已绑定电池
            isTargetedReconnectScan = true
            isScanningList = false
            connectionStatusText = "正在寻找已绑定电池..."
            lastLog = "请靠近车辆（确保后台已关闭占用蓝牙的小程序）"
            centralManager.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

            scanTimeoutTask?.cancel()
            scanTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled, let self = self, self.isTargetedReconnectScan, !self.isConnected else { return }
                self.isTargetedReconnectScan = false
                self.centralManager.stopScan()
                self.connectionStatusText = "未在附近发现已绑定电池"
                self.lastLog = "靠近车辆后点刷新，或点“搜索 / 切换电池”重新选择"
            }
        }
    }

    /// 启动可视化设备列表扫描（支持扫描不同命名规则的两轮车 BMS 蓝牙模块）
    func startInteractiveDeviceScan() {
        guard centralManager.state == .poweredOn else {
            lastLog = "请先在系统设置或控制中心开启蓝牙"
            return
        }

        scanTimeoutTask?.cancel()
        isTargetedReconnectScan = false
        lastCompatibilityError = nil
        discoveredDevices.removeAll()

        // 若当前已有连接中的设备，先置顶放入列表方便查看状态
        if isConnected, let current = targetPeripheral {
            let item = DiscoveredBLEBattery(
                id: current.identifier,
                peripheral: current,
                name: current.name ?? boundDeviceName ?? "当前已连接电池",
                rssi: -50,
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

    /// 用户从搜索列表中手动点击某台蓝牙设备发起连接
    func selectAndConnect(_ item: DiscoveredBLEBattery) {
        stopInteractiveDeviceScan()
        lastCompatibilityError = nil

        if isConnected, let current = targetPeripheral, current.identifier != item.id {
            pageSession.stop()
            centralManager.cancelPeripheralConnection(current)
            isConnected = false
            isPollingStarted = false
        }

        targetPeripheral = item.peripheral
        item.peripheral.delegate = self
        pendingCandidateName = item.name
        pendingCandidateSN = item.batterySN
        pageSession.batterySN = item.batterySN

        connectionStatusText = "正在连接 \(item.name)..."
        lastLog = "正在握手并校验 BMS 串口特征 (6E400001)..."
        centralManager.connect(item.peripheral, options: nil)
    }

    func unbindCurrentBattery() {
        disconnect()
        defaults.removeObject(forKey: savedUUIDKey)
        defaults.removeObject(forKey: savedNameKey)
        boundDeviceUUIDString = nil
        boundDeviceName = nil
        connectionStatusText = "已解除绑定"
        lastLog = "点击“搜索电池”可重新选择其他车辆或电池"
    }

    func manualRefreshNow() {
        guard isConnected else {
            connectOrScan()
            return
        }
        pageSession.startReadingPage()
    }

    func disconnect() {
        scanTimeoutTask?.cancel()
        backgroundDisconnectTask?.cancel()
        isTargetedReconnectScan = false
        isScanningList = false
        if centralManager.state == .poweredOn {
            centralManager.stopScan()
            if let p = targetPeripheral {
                centralManager.cancelPeripheralConnection(p)
            }
        }
        pageSession.stop()
        isPollingStarted = false
        isConnected = false
        connectionStatusText = "未在车旁 / 已断开"
        ChargingAndCareManager.shared.handleBLEDisconnected()
    }

    func injectSimulatorSample() {
        let sample = BatterySnapshot.sampleFromRealCapture
        latestSnapshot = sample
        SharedSnapshotStore.save(sample, forceReloadWidget: true)
        SharedRideStore.save(.sample, forceReloadWidget: true)
        ChargingAndCareManager.shared.handleSnapshot(sample)
        lastLog = "已注入实车电池与骑行样本"
    }

    // MARK: - CBCentralManagerDelegate
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if boundDeviceUUIDString != nil && !isConnected && isAppInForeground {
                connectOrScan()
            } else if boundDeviceUUIDString == nil {
                connectionStatusText = "尚未绑定电池"
                lastLog = "蓝牙已就绪，点击“搜索电池”选择您的车型设备"
            }
        } else {
            isConnected = false
            isScanningList = false
            connectionStatusText = "蓝牙未开启"
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        // 模式 A：已绑定电池的后台/启动定向重连
        if isTargetedReconnectScan {
            guard peripheral.identifier.uuidString == boundDeviceUUIDString else { return }
            if let sn = Self.extractPrintableSN(from: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data) {
                pageSession.batterySN = sn
            }
            isTargetedReconnectScan = false
            scanTimeoutTask?.cancel()
            central.stopScan()
            targetPeripheral = peripheral
            peripheral.delegate = self
            let label = boundDeviceName ?? peripheral.name ?? "爱车电池"
            connectionStatusText = "正在连接 \(label)..."
            central.connect(peripheral, options: nil)
            return
        }

        // 模式 B：交互式可搜索设备列表收集
        guard isScanningList else { return }

        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (advName?.isEmpty == false ? advName : pName) ?? ""

        let advServices = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasUART = advServices.contains(Self.serviceUUID)
        let sn = Self.extractPrintableSN(from: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)

        // 过滤既无名称又无 BMS 服务/序列号特征的匿名信标，保持列表干净可读
        guard !resolvedName.isEmpty || hasUART || sn != nil else { return }

        let displayName = resolvedName.isEmpty ? "未命名 BMS (\(String(peripheral.identifier.uuidString.prefix(6))))" : resolvedName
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
        discoveredDevices.sort { a, b in
            let aBound = (a.id.uuidString == boundID)
            let bBound = (b.id.uuidString == boundID)
            if aBound != bBound { return aBound }
            if a.isLikelyCompatibleBMS != b.isLikelyCompatibleBMS {
                return a.isLikelyCompatibleBMS
            }
            return a.rssi > b.rssi
        }
    }

    /// 从广播厂商字段安全提取可打印 ASCII 电池序列号（过滤苹果 Continuity 等二进制广播噪声）
    private static func extractPrintableSN(from data: Data?) -> String? {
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
        isConnected = true
        isPollingStarted = false
        rxCharacteristic = nil
        let label = pendingCandidateName ?? peripheral.name ?? boundDeviceName ?? "电池"
        connectionStatusText = "正在校验 \(label)..."
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        isConnected = false
        connectionStatusText = "连接未成功"
        lastLog = error?.localizedDescription ?? "未知蓝牙连接错误"
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        isConnected = false
        isPollingStarted = false
        pageSession.stop()
        ChargingAndCareManager.shared.handleBLEDisconnected()

        if let compatErr = lastCompatibilityError {
            connectionStatusText = "设备协议不兼容"
            lastLog = compatErr
            return
        }

        connectionStatusText = "已离开蓝牙范围"
        if let error = error {
            lastLog = "蓝牙断开: \(error.localizedDescription)"
        }

        if (RidingManager.shared.isRecording || isRideActiveInBackground),
           peripheral.identifier.uuidString == boundDeviceUUIDString {
            targetPeripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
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

        // 服务与读写特征均校验通过，正式持久化绑定该设备 UUID 与名称
        let confirmedName = pendingCandidateName ?? peripheral.name ?? "BYD Battery"
        defaults.set(peripheral.identifier.uuidString, forKey: savedUUIDKey)
        defaults.set(confirmedName, forKey: savedNameKey)
        boundDeviceUUIDString = peripheral.identifier.uuidString
        boundDeviceName = confirmedName
        connectionStatusText = "已连接 \(confirmedName)"

        peripheral.setNotifyValue(true, for: tx)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil,
              characteristic.uuid == Self.txNotifyUUID,
              characteristic.isNotifying,
              !isPollingStarted else { return }

        isPollingStarted = true
        pageSession.deviceId = peripheral.identifier.uuidString
        pageSession.deviceName = pendingCandidateName ?? peripheral.name ?? boundDeviceName ?? "BYD Battery"
        if let sn = pendingCandidateSN {
            pageSession.batterySN = sn
        }
        pageSession.autoPollInterval = isAppInForeground ? 3.0 : 15.0
        pageSession.startReadingPage()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil,
              characteristic.uuid == Self.txNotifyUUID,
              let data = characteristic.value else { return }
        pageSession.didReceiveNotification(data)
    }
}
