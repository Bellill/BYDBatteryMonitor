import Foundation
import WidgetKit
import ActivityKit

// MARK: - 0. 国内地图火星坐标纠偏（WGS-84 转 GCJ-02，修正大陆街道轨迹偏移）
nonisolated enum ChinaCoordinateConverter {
    private static let a: Double = 6378245.0
    private static let ee: Double = 0.00669342162296594323

    static func wgs84ToGcj02(lat: Double, lon: Double) -> (lat: Double, lon: Double) {
        if isOutOfChina(lat: lat, lon: lon) {
            return (lat, lon)
        }
        var dLat = transformLat(x: lon - 105.0, y: lat - 35.0)
        var dLon = transformLon(x: lon - 105.0, y: lat - 35.0)
        let radLat = lat / 180.0 * .pi
        var magic = sin(radLat)
        magic = 1.0 - ee * magic * magic
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((a * (1.0 - ee)) / (magic * sqrtMagic) * .pi)
        dLon = (dLon * 180.0) / (a / sqrtMagic * cos(radLat) * .pi)
        return (lat + dLat, lon + dLon)
    }

    private static func isOutOfChina(lat: Double, lon: Double) -> Bool {
        lon < 72.004 || lon > 137.8347 || lat < 0.8293 || lat > 55.8271
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * .pi) + 40.0 * sin(y / 3.0 * .pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * .pi) + 320.0 * sin(y * .pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * .pi) + 20.0 * sin(2.0 * x * .pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * .pi) + 40.0 * sin(x / 3.0 * .pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * .pi) + 300.0 * sin(x / 30.0 * .pi)) * 2.0 / 3.0
        return ret
    }
}

// MARK: - 1. 爱车个性化与智能骑行/充电偏好（向前兼容 V1.2 JSON）
nonisolated struct VehiclePreferences: Codable, Equatable, Sendable {
    var vehicleNickname: String = "我的爱车"
    var fullChargeRangeKm: Double = 75.0
    var winterTempCompensation: Bool = true
    var lowBatteryWarningPercent: Double = 20.0

    // V1.3 新增设置项
    var autoPauseEnabled: Bool = true          // 红绿灯自动暂停计时
    var forgotStopReminderEnabled: Bool = true // 离车静止 10 分钟提醒与自动裁尾
    var chargingTailMinutes: Double = 25.0     // 磷酸铁锂末端恒压均衡预留分钟数

    static let `default` = VehiclePreferences()

    init(vehicleNickname: String = "我的爱车",
         fullChargeRangeKm: Double = 75.0,
         winterTempCompensation: Bool = true,
         lowBatteryWarningPercent: Double = 20.0,
         autoPauseEnabled: Bool = true,
         forgotStopReminderEnabled: Bool = true,
         chargingTailMinutes: Double = 25.0) {
        self.vehicleNickname = vehicleNickname
        self.fullChargeRangeKm = fullChargeRangeKm
        self.winterTempCompensation = winterTempCompensation
        self.lowBatteryWarningPercent = lowBatteryWarningPercent
        self.autoPauseEnabled = autoPauseEnabled
        self.forgotStopReminderEnabled = forgotStopReminderEnabled
        self.chargingTailMinutes = chargingTailMinutes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        vehicleNickname = try c.decodeIfPresent(String.self, forKey: .vehicleNickname) ?? "我的爱车"
        fullChargeRangeKm = try c.decodeIfPresent(Double.self, forKey: .fullChargeRangeKm) ?? 75.0
        winterTempCompensation = try c.decodeIfPresent(Bool.self, forKey: .winterTempCompensation) ?? true
        lowBatteryWarningPercent = try c.decodeIfPresent(Double.self, forKey: .lowBatteryWarningPercent) ?? 20.0
        autoPauseEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoPauseEnabled) ?? true
        forgotStopReminderEnabled = try c.decodeIfPresent(Bool.self, forKey: .forgotStopReminderEnabled) ?? true
        chargingTailMinutes = try c.decodeIfPresent(Double.self, forKey: .chargingTailMinutes) ?? 25.0
    }
}

nonisolated enum VehiclePreferencesStore {
    private static let fileName = "vehicle_preferences.json"

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ prefs: VehiclePreferences) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(prefs) else { return }
        try? data.write(to: url, options: .atomic)
        WidgetCenter.shared.reloadAllTimelines()
    }

    static func load() -> VehiclePreferences {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(VehiclePreferences.self, from: data) else {
            return .default
        }
        return decoded
    }
}

// MARK: - 2. 磷酸铁锂健康养护与实测电耗自学习存储
nonisolated struct LiFePO4CareState: Codable, Equatable, Sendable {
    var lastFullChargeDate: Date? = nil
    var learnedAhPerKm: Double? = nil
    var learnedSampleKm: Double = 0.0
    var maxRecordedLoadDeltaMV: Int? = nil

    func daysSinceFullCharge(now: Date = Date()) -> Int? {
        guard let last = lastFullChargeDate else { return nil }
        return max(0, Int(now.timeIntervalSince(last) / 86400.0))
    }

    func learnedFullRangeKm(ratedAh: Double) -> Int? {
        guard let rate = learnedAhPerKm, rate > 0.05 else { return nil }
        let ah = ratedAh > 1.0 ? ratedAh : 24.0
        return max(15, min(200, Int((ah / rate).rounded())))
    }
}

nonisolated enum LiFePO4CareStore {
    private static let fileName = "lifepo4_care_state.json"

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func load() -> LiFePO4CareState {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(LiFePO4CareState.self, from: data) else {
            return LiFePO4CareState()
        }
        return decoded
    }

    static func save(_ state: LiFePO4CareState) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - 3. 离线推算充电会话与灵动岛 (Live Activity) 属性契约
nonisolated struct ActiveChargingSession: Codable, Equatable, Sendable {
    let vehicleName: String
    let ratedAh: Double
    var anchorSOC: Double
    var anchorRemainingAh: Double
    var anchorDate: Date
    var estimatedFullDate: Date
    var chargingAmps: Double
    var chargingWatts: Double
    var cellTempC: Double
    var isLiveBLE: Bool

    func projectedSOC(at now: Date = Date()) -> Double {
        if isLiveBLE { return anchorSOC }
        let totalSpan = estimatedFullDate.timeIntervalSince(anchorDate)
        guard totalSpan > 30 else { return min(100.0, anchorSOC) }
        let elapsed = max(0, now.timeIntervalSince(anchorDate))
        let progress = min(max(elapsed / totalSpan, 0.0), 1.0)
        return min(100.0, anchorSOC + (100.0 - anchorSOC) * progress)
    }

    func remainingMinutes(at now: Date = Date()) -> Int {
        max(0, Int(ceil(estimatedFullDate.timeIntervalSince(now) / 60.0)))
    }

    static func compute(from snap: BatterySnapshot, prefs: VehiclePreferences) -> ActiveChargingSession? {
        guard snap.currentAmps > 0.25 else { return nil }
        let rated = snap.ratedAh > 1.0 ? snap.ratedAh : 24.0
        let soc = snap.socExact ?? min(100.0, (snap.remainingAh / rated) * 100.0)
        let deficitAh = max(0.0, rated - snap.remainingAh)

        // 恒流阶段耗时 + 磷酸铁锂末端恒压均衡缓冲时长
        let ccHours = deficitAh / max(snap.currentAmps, 0.35)
        let tailScale = soc >= 90.0 ? max(0.15, (100.0 - soc) / 10.0) : 1.0
        let tailSeconds = max(5.0, prefs.chargingTailMinutes) * 60.0 * tailScale
        let totalSeconds = max(120.0, ccHours * 3600.0 + tailSeconds)

        let now = Date()
        return ActiveChargingSession(
            vehicleName: snap.displayTitle(prefs: prefs),
            ratedAh: rated,
            anchorSOC: soc,
            anchorRemainingAh: snap.remainingAh,
            anchorDate: now,
            estimatedFullDate: now.addingTimeInterval(totalSeconds),
            chargingAmps: snap.currentAmps,
            chargingWatts: snap.powerWatts,
            cellTempC: snap.cellTempC,
            isLiveBLE: true
        )
    }
}

nonisolated enum ActiveChargingStore {
    private static let fileName = "active_charging_session.json"

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ session: ActiveChargingSession) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(session) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func load() -> ActiveChargingSession? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let session = try? JSONDecoder().decode(ActiveChargingSession.self, from: data) else {
            return nil
        }
        // 已超过预计充满时刻 2 小时以上的陈旧离线会话自动过期清理
        if Date().timeIntervalSince(session.estimatedFullDate) > 7200 {
            clear()
            return nil
        }
        return session
    }

    static func clear() {
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

nonisolated struct ChargingActivityAttributes: ActivityAttributes, Sendable {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var anchorSOC: Double
        var anchorDate: Date
        var estimatedFullDate: Date
        var chargingWatts: Double
        var chargingAmps: Double
        var cellTempC: Double
        var isLiveBLE: Bool
    }

    var vehicleName: String
    var ratedAh: Double
}

// MARK: - 4. 电池 BMS 快照契约
nonisolated struct BatterySnapshot: Codable, Equatable, Sendable {
    let deviceId: String
    let deviceName: String
    let batterySN: String?

    let socExact: Double?
    let socPercent: Int?
    let sohPercent: Double?
    let totalVoltage: Double
    let currentAmps: Double
    let remainingAh: Double
    let ratedAh: Double
    let cellTempC: Double
    let mosTempC: Double
    let maxCellVoltage: Double?
    let minCellVoltage: Double?
    let hasHardwareFault: Bool

    var cycleCount: Int?
    var cellCount: Int?
    var cellVoltages: [Double?]?

    let timestamp: Date

    var powerWatts: Double { abs(totalVoltage * currentAmps) }

    /// 磷酸铁锂零下或接近冰点充电析锂风险判定
    var isSubZeroChargingHazard: Bool {
        currentAmps > 0.25 && cellTempC <= 1.0
    }

    var isNearFullCharge: Bool {
        (socExact ?? 0) >= 98.0 || (maxCellVoltage ?? 0) >= 3.55
    }

    var cellDeltaMV: Int? {
        guard let maxV = maxCellVoltage, let minV = minCellVoltage else { return nil }
        return Int(((maxV - minV) * 1000.0).rounded())
    }

    var chargeStateText: String {
        if currentAmps > 0.25 { return "充电中" }
        if currentAmps < -0.25 { return "放电中" }
        return "静置中"
    }

    var friendlyStateText: String {
        if currentAmps > 0.25 { return "正在充电" }
        if currentAmps < -0.25 { return "动力输出中" }
        return "待机静置"
    }

    func displayTitle(prefs: VehiclePreferences) -> String {
        let trimmed = prefs.vehicleNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? deviceName : trimmed
    }

    func estimatedRangeKm(ahPerKm: Double = 0.32) -> Int {
        guard ahPerKm > 0 else { return 0 }
        return Int((remainingAh / ahPerKm).rounded())
    }

    func smartEstimatedRangeKm(prefs: VehiclePreferences) -> Int {
        let fullKm = max(prefs.fullChargeRangeKm, 15.0)
        let effectiveRatedAh = ratedAh > 1.0 ? ratedAh : 24.0
        let ahPerKm = effectiveRatedAh / fullKm
        guard ahPerKm > 0 else { return 0 }

        var estimated = remainingAh / ahPerKm
        if prefs.winterTempCompensation {
            if cellTempC < 0 {
                estimated *= 0.78
            } else if cellTempC < 8 {
                estimated *= 0.86
            } else if cellTempC < 15 {
                estimated *= 0.93
            }
        }
        return max(0, Int(estimated.rounded()))
    }

    static var sampleFromRealCapture: BatterySnapshot {
        BatterySnapshot(
            deviceId: "SIMULATOR-FD9Y0449",
            deviceName: "FD9Y0449",
            batterySN: "R017739B24G9YA304499",
            socExact: 26.3,
            socPercent: 26,
            sohPercent: 100.0,
            totalVoltage: 49.25,
            currentAmps: -0.20,
            remainingAh: 6.97,
            ratedAh: 24.0,
            cellTempC: 14.0,
            mosTempC: 15.0,
            maxCellVoltage: 3.284,
            minCellVoltage: 3.283,
            hasHardwareFault: false,
            cycleCount: 0,
            cellCount: 15,
            cellVoltages: [
                3.284, 3.283, 3.283, 3.284, 3.283,
                3.283, 3.284, 3.283, 3.283, 3.284,
                3.283, 3.283, 3.284, 3.283, 3.283
            ],
            timestamp: Date()
        )
    }
}

// MARK: - 5. 骑行与室外温度桌面共享摘要
nonisolated struct RideWidgetSummary: Codable, Equatable, Sendable {
    let outdoorTempC: Double?
    let weatherText: String?
    let isRiding: Bool
    let currentSpeedKmh: Double
    let currentTripKm: Double
    let totalOdometerKm: Double
    let allTimeMaxSpeedKmh: Double
    let lastAvgSpeedKmh: Double
    let allTimeClimbMeters: Double
    let updatedAt: Date

    static var sample: RideWidgetSummary {
        RideWidgetSummary(
            outdoorTempC: 15.5,
            weatherText: "晴",
            isRiding: false,
            currentSpeedKmh: 0.0,
            currentTripKm: 6.42,
            totalOdometerKm: 128.6,
            allTimeMaxSpeedKmh: 34.8,
            lastAvgSpeedKmh: 21.5,
            allTimeClimbMeters: 312,
            updatedAt: Date()
        )
    }
}

// MARK: - 6. 实车校准解码器
nonisolated enum YadiCalibratedDecoder {
    static func decode(bytes: [UInt8],
                       deviceId: String,
                       deviceName: String,
                       batterySN: String? = nil,
                       previousSnapshot: BatterySnapshot? = nil) -> BatterySnapshot? {
        guard bytes.count == 60 || bytes.count == 124 else { return nil }

        let rawTotalV = readU16LE(bytes, 20)
        guard (1...20000).contains(rawTotalV) else { return nil }
        let totalVoltage = Double(rawTotalV) / 100.0

        let currentAmps = Double(readI16LE(bytes, 24)) / 100.0
        let cellTempC = Double(readI16LE(bytes, 28)) / 10.0
        let mosTempC = Double(readI16LE(bytes, 32)) / 10.0

        let rawMaxCell = readU16LE(bytes, 34)
        let rawMinCell = readU16LE(bytes, 36)
        let maxCellV = (1...6000).contains(rawMaxCell) ? Double(rawMaxCell) / 1000.0 : nil
        let minCellV = (1...6000).contains(rawMinCell) ? Double(rawMinCell) / 1000.0 : nil

        let rawSOC = readU16LE(bytes, 48)
        let socExact: Double? = rawSOC <= 1000 ? Double(rawSOC) / 10.0 : nil
        let socPercent = socExact.map { Int($0.rounded()) }

        let rawSOH = readU16LE(bytes, 50)
        let sohPercent: Double? = (1...1000).contains(rawSOH) ? Double(rawSOH) / 10.0 : nil

        let remainingAh = Double(readU32LE(bytes, 52)) / 1000.0
        let ratedAh = Double(readU32LE(bytes, 56)) / 1000.0
        let hasFault = bytes[4..<12].contains { $0 != 0 }

        var cycleCount = previousSnapshot?.cycleCount
        var cellCount = previousSnapshot?.cellCount
        var cellVoltages = previousSnapshot?.cellVoltages

        if bytes.count == 124 {
            let count = Int(bytes[63])
            guard (1...24).contains(count), 68 + 2 * count <= bytes.count else { return nil }
            cellCount = count
            cycleCount = Int(readU16LE(bytes, 60))

            var cells: [Double?] = []
            cells.reserveCapacity(count)
            for i in 0..<count {
                let rawMV = readU16LE(bytes, 68 + 2 * i)
                cells.append((1...6000).contains(rawMV) ? Double(rawMV) / 1000.0 : nil)
            }
            cellVoltages = cells
        }

        return BatterySnapshot(
            deviceId: deviceId,
            deviceName: deviceName,
            batterySN: batterySN ?? previousSnapshot?.batterySN,
            socExact: socExact,
            socPercent: socPercent,
            sohPercent: sohPercent,
            totalVoltage: totalVoltage,
            currentAmps: currentAmps,
            remainingAh: remainingAh,
            ratedAh: ratedAh,
            cellTempC: cellTempC,
            mosTempC: mosTempC,
            maxCellVoltage: maxCellV,
            minCellVoltage: minCellV,
            hasHardwareFault: hasFault,
            cycleCount: cycleCount,
            cellCount: cellCount,
            cellVoltages: cellVoltages,
            timestamp: Date()
        )
    }

    private static func readU16LE(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
    }

    private static func readI16LE(_ b: [UInt8], _ o: Int) -> Int16 {
        Int16(bitPattern: readU16LE(b, o))
    }

    private static func readU32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
    }
}

// MARK: - 7. App Group 跨进程缓存管理（含共享容器状态自检）
nonisolated enum SharedSnapshotStore {
    static let appGroupID = "group.com.bydtool.bydbattery"
    private static let fileName = "latest_snapshot.json"
    private static let lastReloadKey = "last_widget_reload_ts"

    /// 检测当前签名是否成功挂载 App Groups 跨进程共享目录
    static var isAppGroupActive: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
    }

    static func containerDirectory() -> URL? {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return groupURL
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private static var fileURL: URL? {
        containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ snapshot: BatterySnapshot, forceReloadWidget: Bool = false) {
        let previous = load()
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)

        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let lastReload = defaults.double(forKey: lastReloadKey)
        let now = Date().timeIntervalSince1970

        let stateChanged = (previous == nil)
            || (previous?.socPercent != snapshot.socPercent)
            || (previous?.chargeStateText != snapshot.chargeStateText)
            || (previous?.hasHardwareFault != snapshot.hasHardwareFault)

        if forceReloadWidget || stateChanged || (now - lastReload) >= 30 {
            defaults.set(now, forKey: lastReloadKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    static func load() -> BatterySnapshot? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BatterySnapshot.self, from: data)
    }
}

nonisolated enum SharedRideStore {
    private static let fileName = "latest_ride_summary.json"
    private static let lastRideReloadKey = "last_ride_widget_reload_ts"

    private static var fileURL: URL? {
        SharedSnapshotStore.containerDirectory()?.appendingPathComponent(fileName)
    }

    static func save(_ summary: RideWidgetSummary, forceReloadWidget: Bool = false) {
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(summary) else { return }
        try? data.write(to: url, options: .atomic)

        let defaults = UserDefaults(suiteName: SharedSnapshotStore.appGroupID) ?? .standard
        let lastReload = defaults.double(forKey: lastRideReloadKey)
        let now = Date().timeIntervalSince1970

        if forceReloadWidget || (now - lastReload) >= 45 {
            defaults.set(now, forKey: lastRideReloadKey)
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    static func load() -> RideWidgetSummary? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RideWidgetSummary.self, from: data)
    }
}
