import Foundation
import CoreLocation
import CoreMotion
import UIKit
import Combine

// MARK: - 0. 和风天气可选配置
nonisolated enum QWeatherConfig {
    static let apiHost = ""
    static let apiKey = ""

    private static let hostStoreKey = "qweather_custom_host"
    private static let keyStoreKey  = "qweather_custom_key"

    static var effectiveHost: String {
        let saved = (UserDefaults.standard.string(forKey: hostStoreKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? apiHost : saved
    }

    static var effectiveKey: String {
        let saved = (UserDefaults.standard.string(forKey: keyStoreKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return saved.isEmpty ? apiKey : saved
    }

    static func saveOverride(host: String, key: String) {
        UserDefaults.standard.set(host.trimmingCharacters(in: .whitespacesAndNewlines), forKey: hostStoreKey)
        UserDefaults.standard.set(key.trimmingCharacters(in: .whitespacesAndNewlines), forKey: keyStoreKey)
    }
}

// MARK: - 1. 轨迹点、行程摘要（含关联电池标识）与全量防丢备份模型
nonisolated struct TrackPoint: Codable, Equatable, Sendable {
    let lat: Double
    let lon: Double
    let alt: Double
    let speedKmh: Double
    let timestamp: Date

    var powerWatts: Double? = nil
    var voltageV: Double? = nil
    var cellTempC: Double? = nil
    var cellDeltaMV: Int? = nil

    var rawCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var mapCoordinate: CLLocationCoordinate2D {
        let gcj = ChinaCoordinateConverter.wgs84ToGcj02(lat: lat, lon: lon)
        return CLLocationCoordinate2D(latitude: gcj.lat, longitude: gcj.lon)
    }
}

nonisolated struct RideSummary: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let startTime: Date
    let endTime: Date
    let distanceKm: Double
    let elapsedSeconds: Int
    let movingSeconds: Int
    let maxSpeedKmh: Double
    let avgSpeedKmh: Double
    let climbMeters: Double
    let outdoorTempC: Double?
    let startSOC: Double?
    let endSOC: Double?
    let consumedAh: Double?

    var peakPowerWatts: Double? = nil
    var minLoadVoltage: Double? = nil
    var maxLoadDeltaMV: Int? = nil

    var batteryDeviceId: String? = nil
    var batteryDisplayName: String? = nil
}

nonisolated struct RideRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let startTime: Date
    let endTime: Date
    let distanceKm: Double
    let elapsedSeconds: Int
    let movingSeconds: Int
    let maxSpeedKmh: Double
    let avgSpeedKmh: Double
    let climbMeters: Double
    let outdoorTempC: Double?
    let startSOC: Double?
    let endSOC: Double?
    let consumedAh: Double?
    let points: [TrackPoint]
}

nonisolated struct LifetimeRideStats: Codable, Equatable, Sendable {
    var baseOdometerKm: Double = 0.0
    var completedTripsKm: Double = 0.0
    var allTimeMaxSpeedKmh: Double = 0.0
    var allTimeClimbMeters: Double = 0.0
    var maxSingleClimbMeters: Double = 0.0
    var lastAvgSpeedKmh: Double = 0.0
    var rideCount: Int = 0
}

nonisolated struct FullAppBackupArchive: Codable, Sendable {
    let schemaVersion: Int
    let exportedAt: Date
    let preferences: VehiclePreferences
    let lifetimeStats: LifetimeRideStats
    let careState: LiFePO4CareState
    let rideSummaries: [RideSummary]
    let tracksByRideID: [String: [TrackPoint]]

    var anomalyHistory: [AnomalyEvent]? = nil
    var chargingLedger: [ChargingRecord]? = nil
    var healthSamples: [BatteryHealthSample]? = nil
    var latestSnapshot: BatterySnapshot? = nil

    var batteryProfiles: [BatteryDeviceProfile]? = nil
    var snapshotsByDevice: [String: BatterySnapshot]? = nil
}

// MARK: - 2. 双源天气响应模型
nonisolated struct QWeatherV1CurrentResponse: Decodable, Sendable {
    nonisolated struct Condition: Decodable, Sendable {
        let text: String?
        let code: String?
    }
    nonisolated struct MeasurementValue: Decodable, Sendable {
        let value: Double
        let unit: String?
    }
    let validTime: String?
    let condition: Condition?
    let temperature: MeasurementValue?
    let feelsLike: MeasurementValue?
}

nonisolated struct OpenMeteoFallbackResponse: Decodable, Sendable {
    nonisolated struct CurrentWeather: Decodable, Sendable {
        let temperature_2m: Double
        let apparent_temperature: Double?
        let weather_code: Int?
        let is_day: Int?
    }
    let current: CurrentWeather?
}

// MARK: - 3. 骑行码表、分电池 EWMA 能耗隔离学习与气象管理器
@MainActor
final class RidingManager: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    static let shared = RidingManager()

    @Published var isRecording: Bool = false
    @Published var isPaused: Bool = false
    @Published var isAutoPaused: Bool = false
    @Published var forgotStopSuggested: Bool = false
    @Published var stationarySeconds: Int = 0
    @Published var keepScreenOn: Bool = true {
        didSet { updateIdleTimer() }
    }

    @Published var currentSpeedKmh: Double = 0.0
    @Published var currentTripKm: Double = 0.0
    @Published var tripMaxSpeedKmh: Double = 0.0
    @Published var tripAvgSpeedKmh: Double = 0.0
    @Published var tripClimbMeters: Double = 0.0
    @Published var currentAltitudeMeters: Double?
    @Published var elapsedSeconds: Int = 0
    @Published var movingSeconds: Int = 0
    @Published var activeTrackPoints: [TrackPoint] = []
    /// 增量预纠偏 GCJ-02 地图轨迹坐标缓存（避免每秒计时刷新在主线程对全量历史轨迹点重复执行三角函数纠偏）
    @Published var activePolylineCoordinates: [CLLocationCoordinate2D] = []
    @Published var currentLocation: CLLocation?
    @Published var gpsStatusText: String = "等待定位"

    @Published var tripPeakPowerWatts: Double = 0.0
    @Published var tripMinLoadVoltage: Double? = nil
    @Published var tripMaxLoadDeltaMV: Int? = nil

    @Published var outdoorTempC: Double?
    @Published var apparentTempC: Double?
    @Published var weatherText: String = "--"
    @Published var weatherSymbol: String = "thermometer.medium"
    @Published var activeWeatherSource: String = "等待定位同步"
    @Published var lastWeatherFallbackNote: String? = nil

    @Published var lifetimeStats: LifetimeRideStats = LifetimeRideStats()
    @Published var rideSummaries: [RideSummary] = []

    var totalOdometerKm: Double {
        lifetimeStats.baseOdometerKm + lifetimeStats.completedTripsKm + currentTripKm
    }

    var liveBestMaxSpeedKmh: Double {
        max(lifetimeStats.allTimeMaxSpeedKmh, tripMaxSpeedKmh)
    }

    var liveTotalClimbMeters: Double {
        lifetimeStats.allTimeClimbMeters + tripClimbMeters
    }

    private let locationManager = CLLocationManager()
    private let altimeter = CMAltimeter()
    private var isUsingBarometer = false
    private var barometerAnchorMeters: Double?
    private var gpsAltitudeAnchorMeters: Double?

    private var rideStartTime: Date?
    private var lastValidLocation: CLLocation?
    private var lastTrackSavedLocation: CLLocation?
    private var lastSpeedUpdateDate: Date = .distantPast
    private var consecutiveMovingFixes: Int = 0
    private var forgotStopNotifiedThisTrip = false
    private var timerTask: Task<Void, Never>?
    private var standbyLocationTimeoutTask: Task<Void, Never>?

    private var rideStartDeviceId: String?
    private var rideStartSOC: Double?
    private var rideStartRemainingAh: Double?
    private var latestLiveBMSSnapshot: BatterySnapshot?

    private var lastWeatherFetchDate: Date = .distantPast
    private var lastWeatherCoord: CLLocationCoordinate2D?

    private let statsFileName = "lifetime_ride_stats.json"
    private let indexFileName = "ride_index.json"
    private let legacyRecordsFileName = "ride_history_records.json"
    private let tracksFolderName = "ride_tracks"
    private let primaryLegacyDeviceKey = "primary_legacy_battery_device_id"

    override init() {
        super.init()
        migrateLegacyDocumentsToUnifiedAppDataIfNeeded()
        cleanupLegacyAndStaleTempFiles()
        ensureTracksDirectory()
        loadAndMigratePersistedData()
        repairAnomalousRideSummariesIfNeeded()
        rebuildEWMAFromRideHistory()
        if let cachedSummary = SharedRideStore.load() {
            outdoorTempC = cachedSummary.outdoorTempC
            if let wt = cachedSummary.weatherText { weatherText = wt }
        }
        setupLocationManager()
    }

    func rideSummaries(for deviceId: String?) -> [RideSummary] {
        guard let id = deviceId, !id.isEmpty else { return rideSummaries }
        let legacyOwner = resolvePrimaryLegacyDeviceId()
        return rideSummaries.filter { item in
            if let bid = item.batteryDeviceId {
                return bid == id
            }
            return id == legacyOwner
        }
    }

    func recordLiveBMSSample(_ snap: BatterySnapshot) {
        latestLiveBMSSnapshot = snap
        guard isRecording, !isPaused else { return }

        if rideStartDeviceId == nil {
            rideStartDeviceId = snap.deviceId
            rideStartSOC = snap.validSOCExact
            rideStartRemainingAh = snap.remainingAh
        }

        if snap.powerWatts > tripPeakPowerWatts {
            tripPeakPowerWatts = snap.powerWatts
        }
        if snap.currentAmps < -0.5 {
            if let prevMin = tripMinLoadVoltage {
                tripMinLoadVoltage = min(prevMin, snap.totalVoltage)
            } else {
                tripMinLoadVoltage = snap.totalVoltage
            }
            if let delta = snap.cellDeltaMV, delta >= 0 {
                tripMaxLoadDeltaMV = max(tripMaxLoadDeltaMV ?? 0, delta)
            }
        }
    }

    private func setupLocationManager() {
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .fitness
        locationManager.distanceFilter = 2.0

        guard Bundle.main.object(forInfoDictionaryKey: "NSLocationWhenInUseUsageDescription") != nil else {
            gpsStatusText = "请在 Info 中添加定位权限描述"
            return
        }

        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            locationManager.startUpdatingLocation()
            scheduleStandbyLocationSleepIfIdle()
        }
    }

    func requestLocationAndRefreshWeather() {
        let status = locationManager.authorizationStatus
        if status == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else if status == .authorizedWhenInUse || status == .authorizedAlways {
            locationManager.startUpdatingLocation()
            scheduleStandbyLocationSleepIfIdle()
            if let loc = currentLocation {
                Task { await fetchOutdoorWeatherIfNeeded(for: loc.coordinate, force: true) }
            }
        } else {
            gpsStatusText = "定位权限未开启，请在系统设置中允许"
        }
    }

    // MARK: - 骑行控制（含中途换电/补电防污染拦截与分电池 EWMA 自动学习）
    func startRide() {
        guard !isRecording else { return }
        requestLocationAndRefreshWeather()
        ChargingAndCareManager.shared.requestNotificationPermission()

        let bgModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if bgModes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.pausesLocationUpdatesAutomatically = false
        }
        standbyLocationTimeoutTask?.cancel()
        standbyLocationTimeoutTask = nil
        locationManager.startUpdatingLocation()

        isRecording = true
        isPaused = false
        isAutoPaused = false
        forgotStopSuggested = false
        forgotStopNotifiedThisTrip = false
        stationarySeconds = 0
        rideStartTime = Date()
        currentSpeedKmh = 0.0
        currentTripKm = 0.0
        tripMaxSpeedKmh = 0.0
        tripAvgSpeedKmh = 0.0
        tripClimbMeters = 0.0
        tripPeakPowerWatts = 0.0
        tripMinLoadVoltage = nil
        tripMaxLoadDeltaMV = nil
        elapsedSeconds = 0
        movingSeconds = 0
        activeTrackPoints.removeAll()
        activePolylineCoordinates.removeAll()
        lastValidLocation = nil
        lastTrackSavedLocation = nil
        gpsAltitudeAnchorMeters = nil
        barometerAnchorMeters = nil
        consecutiveMovingFixes = 0

        let candidateSnap = BYDBatteryBLEManager.shared.latestSnapshot ?? SharedSnapshotStore.load()
        let freshSnap: BatterySnapshot? = candidateSnap.flatMap { s in
            (BYDBatteryBLEManager.shared.isConnected || abs(s.timestamp.timeIntervalSinceNow) <= 180) ? s : nil
        }
        latestLiveBMSSnapshot = freshSnap
        rideStartDeviceId = freshSnap?.deviceId
        rideStartSOC = freshSnap?.validSOCExact
        rideStartRemainingAh = freshSnap?.remainingAh

        startBarometerIfAvailable()
        startRideTimer()
        updateIdleTimer()
        syncWidgetSummary(forceReload: true)
    }

    func pauseRide() {
        guard isRecording, !isPaused else { return }
        isPaused = true
        isAutoPaused = false
        currentSpeedKmh = 0.0
        lastValidLocation = nil
        updateIdleTimer()
        syncWidgetSummary(forceReload: true)
    }

    func resumeRide() {
        guard isRecording, isPaused else { return }
        isPaused = false
        isAutoPaused = false
        stationarySeconds = 0
        lastValidLocation = nil
        barometerAnchorMeters = nil
        gpsAltitudeAnchorMeters = nil
        updateIdleTimer()
        syncWidgetSummary(forceReload: true)
    }

    func finishAndSaveRide() {
        guard isRecording else { return }
        let rawEndTime = Date()

        let prefs = VehiclePreferencesStore.load()
        let trimSec = (prefs.forgotStopReminderEnabled && stationarySeconds >= 600) ? (stationarySeconds - 15) : 0
        let effectiveEndTime = rawEndTime.addingTimeInterval(-Double(max(0, trimSec)))
        let wallElapsed = rideStartTime.map { Int(max(1, effectiveEndTime.timeIntervalSince($0).rounded())) } ?? elapsedSeconds
        let baseElapsed = max(elapsedSeconds, wallElapsed)
        let effectiveElapsed = max(movingSeconds, max(1, baseElapsed - max(0, trimSec)))
        let startTime = rideStartTime ?? effectiveEndTime.addingTimeInterval(-Double(effectiveElapsed))

        let rawEndSnap = BYDBatteryBLEManager.shared.latestSnapshot ?? latestLiveBMSSnapshot ?? SharedSnapshotStore.load()
        let snap: BatterySnapshot? = rawEndSnap.flatMap { s in
            (BYDBatteryBLEManager.shared.isConnected || s.timestamp >= startTime.addingTimeInterval(-180)) ? s : nil
        }
        let endDeviceId = snap?.deviceId
        let effectiveDeviceId = rideStartDeviceId ?? endDeviceId

        let isSameBattery = (rideStartDeviceId == nil) || (endDeviceId == nil) || (rideStartDeviceId == endDeviceId)
        let hadMidTripCharge = BatteryIntelligenceCenter.shared.lastChargeDetected(for: effectiveDeviceId) > startTime

        let endSOC: Double? = isSameBattery ? snap?.validSOCExact : nil
        var consumedAh: Double? = nil
        if isSameBattery,
           !hadMidTripCharge,
           let startAh = rideStartRemainingAh,
           let endAh = snap?.remainingAh,
           startAh >= endAh {
            let diff = startAh - endAh
            if diff >= 0.01 { consumedAh = diff }
        }

        let displayBatteryName: String? = {
            if let id = effectiveDeviceId, let p = BatteryProfileStore.profile(for: id) {
                return p.displayName
            }
            return snap?.displayTitle(prefs: prefs)
        }()

        if currentTripKm >= 0.01 || effectiveElapsed >= 15 {
            let rideID = UUID()
            let pointsToSave = trimSec > 0
                ? activeTrackPoints.filter { $0.timestamp <= effectiveEndTime.addingTimeInterval(1.0) }
                : activeTrackPoints
            let activeTime = movingSeconds >= 5 ? min(movingSeconds, effectiveElapsed) : effectiveElapsed

            var verifiedDistanceKm = currentTripKm
            var rawAvg = (activeTime > 0 && verifiedDistanceKm > 0.005)
                ? (verifiedDistanceKm / (Double(activeTime) / 3600.0))
                : tripAvgSpeedKmh
            if tripMaxSpeedKmh > 0.5 && rawAvg > tripMaxSpeedKmh + 0.2 {
                let polyKm = Self.computeCleanPolylineDistanceKm(points: pointsToSave)
                if polyKm >= 0.02 && polyKm < verifiedDistanceKm * 0.92 {
                    verifiedDistanceKm = polyKm
                    rawAvg = polyKm / (Double(activeTime) / 3600.0)
                }
            }
            let finalAvg = tripMaxSpeedKmh > 0.5 ? min(rawAvg, tripMaxSpeedKmh) : rawAvg

            let summary = RideSummary(
                id: rideID,
                startTime: startTime,
                endTime: effectiveEndTime,
                distanceKm: verifiedDistanceKm,
                elapsedSeconds: effectiveElapsed,
                movingSeconds: min(movingSeconds, effectiveElapsed),
                maxSpeedKmh: max(tripMaxSpeedKmh, finalAvg),
                avgSpeedKmh: max(0.0, finalAvg),
                climbMeters: tripClimbMeters,
                outdoorTempC: outdoorTempC,
                startSOC: rideStartSOC,
                endSOC: endSOC,
                consumedAh: consumedAh,
                peakPowerWatts: tripPeakPowerWatts > 0 ? tripPeakPowerWatts : nil,
                minLoadVoltage: tripMinLoadVoltage,
                maxLoadDeltaMV: tripMaxLoadDeltaMV,
                batteryDeviceId: effectiveDeviceId,
                batteryDisplayName: displayBatteryName
            )

            saveTrackPoints(pointsToSave, for: rideID)
            rideSummaries.insert(summary, at: 0)
            saveRideIndex()

            recalculateLifetimeStatsFromSummaries(preserveHistoricalPeak: false)
            saveLifetimeStats()
            rebuildEWMAFromRideHistory()
        }

        stopRideInternal()
        syncWidgetSummary(forceReload: true)
    }

    func discardRide() {
        stopRideInternal()
        syncWidgetSummary(forceReload: true)
    }

    private func stopRideInternal() {
        isRecording = false
        isPaused = false
        isAutoPaused = false
        forgotStopSuggested = false
        stationarySeconds = 0
        currentSpeedKmh = 0.0
        currentTripKm = 0.0
        rideStartDeviceId = nil
        activeTrackPoints.removeAll()
        activePolylineCoordinates.removeAll()
        timerTask?.cancel()
        timerTask = nil
        stopBarometer()

        let bgModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if bgModes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = false
        }
        locationManager.stopUpdatingLocation()
        BYDBatteryBLEManager.shared.cancelRideBackgroundReconnectIfIdle()
        updateIdleTimer()
    }

    func updateBaseOdometer(_ newBaseKm: Double) {
        lifetimeStats.baseOdometerKm = max(0, newBaseKm)
        saveLifetimeStats()
        syncWidgetSummary(forceReload: true)
    }

    /// 删除历史行程后同步重算生涯总里程、次数、最高时速与总爬升，防止误录或漂移记录残留虚高数据
    func deleteRideSummary(_ summary: RideSummary) {
        rideSummaries.removeAll { $0.id == summary.id }
        if let trackURL = trackFileURL(for: summary.id) {
            try? FileManager.default.removeItem(at: trackURL)
        }
        saveRideIndex()
        recalculateLifetimeStatsFromSummaries(preserveHistoricalPeak: false)
        saveLifetimeStats()
        rebuildEWMAFromRideHistory()
        syncWidgetSummary(forceReload: true)
    }


    private func scheduleStandbyLocationSleepIfIdle() {
        guard !isRecording else { return }
        standbyLocationTimeoutTask?.cancel()
        standbyLocationTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled, let self = self, !self.isRecording else { return }
            self.locationManager.stopUpdatingLocation()
            if self.currentLocation == nil {
                self.gpsStatusText = "室内待机省电"
            }
        }
    }

    private func cleanupLegacyAndStaleTempFiles() {
        if let legacyDir = legacyDocsDirectory(),
           let activeRoot = storageRootDirectory(),
           legacyDir.standardizedFileURL != activeRoot.standardizedFileURL {
            for legacyName in [statsFileName, indexFileName, legacyRecordsFileName] {
                let oldFile = legacyDir.appendingPathComponent(legacyName)
                let newFile = activeRoot.appendingPathComponent(legacyName)
                if FileManager.default.fileExists(atPath: newFile.path),
                   FileManager.default.fileExists(atPath: oldFile.path) {
                    try? FileManager.default.removeItem(at: oldFile)
                }
            }
        }
        let tmpDir = FileManager.default.temporaryDirectory
        if let items = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let cutoff = Date().addingTimeInterval(-24 * 3600)
            for url in items where url.lastPathComponent.hasPrefix("BYDBatteryBackup_") || url.lastPathComponent.hasPrefix("Ride_") {
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture
                if mtime < cutoff {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    static func computeCleanPolylineDistanceKm(points: [TrackPoint]) -> Double {
        guard points.count >= 2 else { return 0.0 }
        var polyMeters: Double = 0.0
        for i in 1..<points.count {
            let p0 = points[i - 1]
            let p1 = points[i]
            let segM = CLLocation(latitude: p1.lat, longitude: p1.lon)
                .distance(from: CLLocation(latitude: p0.lat, longitude: p0.lon))
            let dt = p1.timestamp.timeIntervalSince(p0.timestamp)
            if dt > 0 && dt <= 45.0 && (segM / dt) <= 32.0 {
                polyMeters += segM
            } else if dt == 0 && segM <= 25.0 {
                polyMeters += segM
            }
        }
        return polyMeters / 1000.0
    }

    /// 自动修复旧版因开骑前缓存坐标导致的虚高里程与超物理上限均速（保留真实移动时长，按干净轨迹点还原 ~1km 距离与 ~24.5km/h 均速）
    func repairAnomalousRideSummariesIfNeeded() {
        var didRepair = false
        for idx in rideSummaries.indices {
            let s = rideSummaries[idx]
            guard s.maxSpeedKmh > 0.5, s.avgSpeedKmh > s.maxSpeedKmh + 0.2 else { continue }

            var pts = loadTrackPoints(for: s.id)
            if pts.isEmpty, let url = trackFileURL(for: s.id), let data = try? Data(contentsOf: url) {
                let iso = JSONDecoder()
                iso.dateDecodingStrategy = .iso8601
                pts = (try? iso.decode([TrackPoint].self, from: data)) ?? []
            }

            let polyKm = Self.computeCleanPolylineDistanceKm(points: pts)
            let activeSec = s.movingSeconds >= 5 ? s.movingSeconds : max(1, s.elapsedSeconds)
            var fixedDistanceKm = s.distanceKm
            var fixedAvgKmh = min(s.avgSpeedKmh, s.maxSpeedKmh)

            if polyKm >= 0.02 && polyKm < s.distanceKm * 0.92 {
                fixedDistanceKm = polyKm
                let recomputedAvg = polyKm / (Double(activeSec) / 3600.0)
                fixedAvgKmh = min(recomputedAvg, s.maxSpeedKmh)
            }

            rideSummaries[idx] = RideSummary(
                id: s.id,
                startTime: s.startTime,
                endTime: s.endTime,
                distanceKm: fixedDistanceKm,
                elapsedSeconds: s.elapsedSeconds,
                movingSeconds: s.movingSeconds,
                maxSpeedKmh: s.maxSpeedKmh,
                avgSpeedKmh: fixedAvgKmh,
                climbMeters: s.climbMeters,
                outdoorTempC: s.outdoorTempC,
                startSOC: s.startSOC,
                endSOC: s.endSOC,
                consumedAh: s.consumedAh,
                peakPowerWatts: s.peakPowerWatts,
                minLoadVoltage: s.minLoadVoltage,
                maxLoadDeltaMV: s.maxLoadDeltaMV,
                batteryDeviceId: s.batteryDeviceId,
                batteryDisplayName: s.batteryDisplayName
            )
            didRepair = true
        }

        if didRepair {
            saveRideIndex()
            recalculateLifetimeStatsFromSummaries(preserveHistoricalPeak: false)
            saveLifetimeStats()
            syncWidgetSummary(forceReload: true)
        }
    }

    func recalculateLifetimeStatsFromSummaries(preserveHistoricalPeak: Bool, importedPeakSpeed: Double = 0) {
        let sorted = rideSummaries.sorted { $0.startTime > $1.startTime }
        lifetimeStats.completedTripsKm = sorted.reduce(0.0) { $0 + $1.distanceKm }
        let maxInList = sorted.map(\.maxSpeedKmh).max() ?? 0.0
        if preserveHistoricalPeak {
            lifetimeStats.allTimeMaxSpeedKmh = max(importedPeakSpeed, maxInList)
        } else {
            lifetimeStats.allTimeMaxSpeedKmh = maxInList
        }
        lifetimeStats.allTimeClimbMeters = sorted.reduce(0.0) { $0 + $1.climbMeters }
        lifetimeStats.maxSingleClimbMeters = sorted.map(\.climbMeters).max() ?? 0.0
        lifetimeStats.lastAvgSpeedKmh = sorted.first?.avgSpeedKmh ?? 0.0
        lifetimeStats.rideCount = sorted.count
    }

    private func resolvePrimaryLegacyDeviceId() -> String? {
        let defaults = SharedSnapshotStore.sharedDefaults
        if let saved = defaults.string(forKey: primaryLegacyDeviceKey), !saved.isEmpty {
            return saved
        }
        let allProfiles = BatteryProfileStore.loadAll()
        if let earliest = allProfiles.min(by: { $0.lastConnectedAt < $1.lastConnectedAt }) {
            defaults.set(earliest.deviceId, forKey: primaryLegacyDeviceKey)
            return earliest.deviceId
        }
        return nil
    }

    func rebuildEWMAFromRideHistory() {
        let profiles = BatteryProfileStore.loadAll()
        let chronological = rideSummaries.sorted { $0.startTime < $1.startTime }
        let alpha = 0.32

        if profiles.isEmpty {
            let nominalV = (BYDBatteryBLEManager.shared.latestSnapshot ?? SharedSnapshotStore.load())?.nominalPlatformVoltage ?? 48.0
            let computed = Self.computeEWMAMetrics(from: chronological, nominalVoltage: nominalV, alpha: alpha)
            var care = LiFePO4CareStore.load()
            care.ewmaAhPerKm = computed.ewmaAh
            care.ewmaWhPerKm = computed.ewmaWh
            care.learnedAhPerKm = computed.avgAh
            care.learnedSampleKm = computed.totalKm
            care.learnedTripCount = computed.count
            LiFePO4CareStore.save(care)
            ChargingAndCareManager.shared.reloadCareState()
            return
        }

        let legacyOwnerId = resolvePrimaryLegacyDeviceId()
        let activeId = SharedSnapshotStore.activeDeviceId

        for profile in profiles {
            let matchingRides = chronological.filter { item in
                if let bid = item.batteryDeviceId, !bid.isEmpty {
                    return bid == profile.deviceId
                }
                return profile.deviceId == legacyOwnerId
            }

            let nominalV = Double(max(4, profile.cellCount)) * 3.2
            let computed = Self.computeEWMAMetrics(from: matchingRides, nominalVoltage: nominalV, alpha: alpha)

            BatteryProfileStore.updateCareState(for: profile.deviceId) { care in
                care.ewmaAhPerKm = computed.ewmaAh
                care.ewmaWhPerKm = computed.ewmaWh
                care.learnedAhPerKm = computed.avgAh
                care.learnedSampleKm = computed.totalKm
                care.learnedTripCount = computed.count
            }
        }

        ChargingAndCareManager.shared.reloadCareState(for: activeId)
    }

    private static func computeEWMAMetrics(from rides: [RideSummary],
                                           nominalVoltage: Double,
                                           alpha: Double) -> (ewmaAh: Double?, ewmaWh: Double?, avgAh: Double?, totalKm: Double, count: Int) {
        var ewmaAh: Double? = nil
        var totalKm: Double = 0.0
        var totalAh: Double = 0.0
        var validCount: Int = 0

        for item in rides {
            guard item.distanceKm >= 1.0, let ah = item.consumedAh, ah >= 0.10 else { continue }
            let rate = ah / item.distanceKm
            guard (0.12...0.85).contains(rate) else { continue }

            if let prev = ewmaAh {
                ewmaAh = prev * (1.0 - alpha) + rate * alpha
            } else {
                ewmaAh = rate
            }
            totalKm += item.distanceKm
            totalAh += ah
            validCount += 1
        }

        if let finalEWMA = ewmaAh, totalKm >= 1.0 {
            return (finalEWMA, finalEWMA * nominalVoltage, totalAh / totalKm, totalKm, validCount)
        }
        return (nil, nil, nil, 0.0, 0)
    }

    // MARK: - 气压计高精爬升检测（Info.plist 键名修复后自动生效）
    private func startBarometerIfAvailable() {
        guard CMAltimeter.isRelativeAltitudeAvailable(),
              Bundle.main.object(forInfoDictionaryKey: "NSMotionUsageDescription") != nil else {
            isUsingBarometer = false
            return
        }
        isUsingBarometer = true
        barometerAnchorMeters = nil
        altimeter.startRelativeAltitudeUpdates(to: .main) { [weak self] data, error in
            guard let self = self, error == nil, let relAlt = data?.relativeAltitude.doubleValue else { return }
            Task { @MainActor in
                self.handleBarometerAltitude(relAlt)
            }
        }
    }

    private func stopBarometer() {
        if isUsingBarometer {
            altimeter.stopRelativeAltitudeUpdates()
            isUsingBarometer = false
        }
    }

    private func handleBarometerAltitude(_ relativeMeters: Double) {
        guard isRecording, !isPaused, !isAutoPaused else { return }
        guard let anchor = barometerAnchorMeters else {
            barometerAnchorMeters = relativeMeters
            return
        }
        let diff = relativeMeters - anchor
        if diff >= 1.5 {
            if currentSpeedKmh >= 2.0 {
                tripClimbMeters += diff
            }
            barometerAnchorMeters = relativeMeters
        } else if diff < -0.5 {
            barometerAnchorMeters = relativeMeters
        }
    }

    // MARK: - 秒级计时器、红绿灯自动暂停与离车忘关守护
    private func startRideTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            var cachedPrefs = VehiclePreferencesStore.load()
            var prefsTick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self = self else { break }
                guard self.isRecording, !self.isPaused else { continue }

                if Date().timeIntervalSince(self.lastSpeedUpdateDate) > 3.5 {
                    self.currentSpeedKmh = 0.0
                }

                prefsTick += 1
                if prefsTick >= 15 {
                    cachedPrefs = VehiclePreferencesStore.load()
                    prefsTick = 0
                }
                let prefs = cachedPrefs

                if self.currentSpeedKmh < 1.5 {
                    self.stationarySeconds += 1

                    if prefs.autoPauseEnabled && self.currentTripKm >= 0.02 && self.stationarySeconds >= 8 {
                        if !self.isAutoPaused {
                            self.isAutoPaused = true
                        }
                    }

                    if prefs.forgotStopReminderEnabled
                        && self.stationarySeconds >= 600
                        && !BYDBatteryBLEManager.shared.isConnected
                        && !self.forgotStopNotifiedThisTrip {
                        self.forgotStopNotifiedThisTrip = true
                        self.forgotStopSuggested = true
                        ChargingAndCareManager.scheduleNotification(
                            id: "byd.ride.forgot.stop",
                            title: "检测到您可能已结束骑行",
                            body: "已离开爱车并静止超过 10 分钟，点开即可保存行程（将自动裁剪末尾静止时间）。",
                            afterSeconds: 1
                        )
                    }
                } else {
                    self.stationarySeconds = 0
                    if self.isAutoPaused {
                        self.isAutoPaused = false
                    }
                    self.forgotStopSuggested = false
                }

                if !self.isAutoPaused {
                    self.elapsedSeconds += 1
                    if self.currentSpeedKmh >= 1.5 {
                        self.movingSeconds += 1
                    }
                }

                let activeTime = self.movingSeconds >= 5 ? self.movingSeconds : self.elapsedSeconds
                if activeTime > 0 && self.currentTripKm > 0.005 {
                    let rawAvg = self.currentTripKm / (Double(activeTime) / 3600.0)
                    self.tripAvgSpeedKmh = self.tripMaxSpeedKmh > 0.5 ? min(rawAvg, self.tripMaxSpeedKmh) : rawAvg
                }
            }
        }
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isRecording && !isPaused && keepScreenOn
    }

    // MARK: - CLLocationManagerDelegate
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            gpsStatusText = "定位已开启"
            manager.startUpdatingLocation()
        case .denied, .restricted:
            gpsStatusText = "定位权限被拒绝"
        default:
            gpsStatusText = "等待定位授权"
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0 else { return }

        if loc.horizontalAccuracy <= 1000 {
            if currentLocation == nil || !isRecording { currentLocation = loc }
            Task { await fetchOutdoorWeatherIfNeeded(for: loc.coordinate, force: false) }
            if !isRecording {
                standbyLocationTimeoutTask?.cancel()
                standbyLocationTimeoutTask = nil
                gpsStatusText = "GPS 良好 (待机省电)"
                manager.stopUpdatingLocation()
                return
            }
        }

        if isRecording, let start = rideStartTime {
            if loc.timestamp < start.addingTimeInterval(-1.5) || abs(loc.timestamp.timeIntervalSinceNow) > 12.0 {
                return
            }
        }

        guard loc.horizontalAccuracy <= 40 else {
            gpsStatusText = String(format: "GPS 信号弱 (±%.0fm)", loc.horizontalAccuracy)
            return
        }

        currentLocation = loc
        gpsStatusText = String(format: "GPS 良好 (±%.0fm)", loc.horizontalAccuracy)

        if loc.verticalAccuracy > 0 && loc.verticalAccuracy <= 25 {
            currentAltitudeMeters = loc.altitude
        }

        var speedKmh = 0.0
        if loc.speed >= 0 {
            let raw = loc.speed * 3.6
            if raw >= 1.2 && raw <= 110.0 {
                speedKmh = raw
            }
        }
        currentSpeedKmh = speedKmh
        lastSpeedUpdateDate = Date()

        guard isRecording, !isPaused else { return }

        if speedKmh >= 2.5 {
            stationarySeconds = 0
            if isAutoPaused { isAutoPaused = false }
            forgotStopSuggested = false
        }

        if speedKmh >= 2.0 && loc.horizontalAccuracy <= 20 {
            consecutiveMovingFixes += 1
            if consecutiveMovingFixes >= 2 && speedKmh > tripMaxSpeedKmh {
                tripMaxSpeedKmh = speedKmh
            }
        } else {
            consecutiveMovingFixes = 0
        }

        if let prev = lastValidLocation {
            let dt = loc.timestamp.timeIntervalSince(prev.timestamp)
            let distMeters = loc.distance(from: prev)
            if dt > 45.0 {
                if loc.horizontalAccuracy <= 25 {
                    lastValidLocation = loc
                }
            } else if dt > 0 && distMeters >= 1.8 && loc.horizontalAccuracy <= 25 {
                let impliedSpeedMs = distMeters / dt
                let shouldAccumulate = !isAutoPaused || speedKmh >= 1.8 || distMeters >= max(6.0, loc.horizontalAccuracy)
                if impliedSpeedMs <= 32.0 {
                    if shouldAccumulate {
                        currentTripKm += distMeters / 1000.0
                    }
                    lastValidLocation = loc
                } else if dt >= 3.0 && loc.horizontalAccuracy <= prev.horizontalAccuracy {
                    lastValidLocation = loc
                }
            }
        } else if loc.horizontalAccuracy <= 25 {
            lastValidLocation = loc
        }

        if !isUsingBarometer, !isAutoPaused, loc.verticalAccuracy > 0 && loc.verticalAccuracy <= 12 {
            if let anchor = gpsAltitudeAnchorMeters {
                let diff = loc.altitude - anchor
                if diff >= 3.0 && speedKmh >= 2.5 {
                    tripClimbMeters += diff
                    gpsAltitudeAnchorMeters = loc.altitude
                } else if diff < -1.0 {
                    gpsAltitudeAnchorMeters = loc.altitude
                }
            } else {
                gpsAltitudeAnchorMeters = loc.altitude
            }
        }

        // 安全解包替代原先的 lastTrackSavedLocation! 强制解包，并增量缓存单次纠偏后的 GCJ-02 坐标
        let shouldSaveTrackPoint: Bool = {
            if isAutoPaused && speedKmh < 1.8 { return false }
            guard let lastSaved = lastTrackSavedLocation else {
                return loc.horizontalAccuracy <= 25
            }
            return loc.distance(from: lastSaved) >= 4.0
        }()

        if shouldSaveTrackPoint {
            let bms = BYDBatteryBLEManager.shared.isConnected ? (BYDBatteryBLEManager.shared.latestSnapshot ?? latestLiveBMSSnapshot) : nil
            if let bms = bms {
                recordLiveBMSSample(bms)
            }
            let pt = TrackPoint(
                lat: loc.coordinate.latitude,
                lon: loc.coordinate.longitude,
                alt: loc.altitude,
                speedKmh: speedKmh,
                timestamp: loc.timestamp,
                powerWatts: bms?.powerWatts,
                voltageV: bms?.totalVoltage,
                cellTempC: bms?.cellTempC,
                cellDeltaMV: bms?.cellDeltaMV
            )
            activeTrackPoints.append(pt)
            activePolylineCoordinates.append(pt.mapCoordinate)
            lastTrackSavedLocation = loc
        }

        syncWidgetSummary(forceReload: false)
    }

    // MARK: - 室外温度双源高可用拉取
    func fetchOutdoorWeatherIfNeeded(for coord: CLLocationCoordinate2D, force: Bool) async {
        let now = Date()
        if !force {
            let timeElapsed = now.timeIntervalSince(lastWeatherFetchDate)
            var movedFar = true
            if let prev = lastWeatherCoord {
                let d = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                    .distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
                movedFar = d > 3000
            }
            if timeElapsed < 900 && !movedFar && outdoorTempC != nil { return }
        }

        lastWeatherFetchDate = now
        lastWeatherCoord = coord

        let cleanHost = QWeatherConfig.effectiveHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanKey = QWeatherConfig.effectiveKey
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let hasCustomQWeather = !cleanHost.isEmpty
            && !cleanKey.isEmpty
            && !cleanHost.contains("在此粘贴")
            && !cleanKey.contains("在此粘贴")

        if hasCustomQWeather {
            let qResult = await tryFetchQWeather(coord: coord, host: cleanHost, key: cleanKey)
            if qResult.succeeded {
                activeWeatherSource = "和风天气 (1km 实况)"
                lastWeatherFallbackNote = nil
                syncWidgetSummary(forceReload: true)
                return
            }
            let reason = qResult.failureReason ?? "接口响应异常"
            let fallbackOK = await tryFetchOpenMeteo(coord: coord)
            if fallbackOK {
                activeWeatherSource = "Open-Meteo (自动降级)"
                lastWeatherFallbackNote = "和风接口不可用(\(reason))，已自动切换备用气象源"
                syncWidgetSummary(forceReload: true)
                return
            }
        } else {
            let openMeteoOK = await tryFetchOpenMeteo(coord: coord)
            if openMeteoOK {
                activeWeatherSource = "Open-Meteo (免密钥默认源)"
                lastWeatherFallbackNote = nil
                syncWidgetSummary(forceReload: true)
                return
            }
        }

        lastWeatherFetchDate = .distantPast
        activeWeatherSource = "网络离线 / 暂不可达"
        if outdoorTempC == nil {
            weatherText = "暂无网络"
        }
    }

    private func tryFetchQWeather(coord: CLLocationCoordinate2D, host: String, key: String) async -> (succeeded: Bool, failureReason: String?) {
        let latStr = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), coord.latitude)
        let lonStr = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), coord.longitude)
        guard let url = URL(string: "https://\(host)/weather/v1/current/\(latStr)/\(lonStr)?lang=zh") else {
            return (false, "Host格式无效")
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 6.0
        request.setValue(key, forHTTPHeaderField: "X-QW-Api-Key")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard statusCode == 200 else {
                return (false, "HTTP \(statusCode)")
            }
            let decoded = try JSONDecoder().decode(QWeatherV1CurrentResponse.self, from: data)
            guard let tempValue = decoded.temperature?.value else {
                return (false, "温度字段缺失")
            }
            outdoorTempC = tempValue
            apparentTempC = decoded.feelsLike?.value
            weatherText = decoded.condition?.text ?? "实时"
            weatherSymbol = Self.mapQWeatherIcon(decoded.condition?.code)
            return (true, nil)
        } catch {
            return (false, "请求超时或网络异常")
        }
    }

    private func tryFetchOpenMeteo(coord: CLLocationCoordinate2D) async -> Bool {
        let latStr = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), coord.latitude)
        let lonStr = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), coord.longitude)
        let urlStr = "https://api.open-meteo.com/v1/forecast?latitude=\(latStr)&longitude=\(lonStr)&current=temperature_2m,apparent_temperature,weather_code,is_day&timezone=auto"
        guard let url = URL(string: urlStr) else { return false }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8.0

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard statusCode == 200 else { return false }

            let decoded = try JSONDecoder().decode(OpenMeteoFallbackResponse.self, from: data)
            guard let current = decoded.current else { return false }

            outdoorTempC = current.temperature_2m
            apparentTempC = current.apparent_temperature
            let isDay = (current.is_day ?? 1) == 1
            let mapped = Self.mapWMOWeatherCode(current.weather_code ?? 0, isDay: isDay)
            weatherText = mapped.text
            weatherSymbol = mapped.symbol
            return true
        } catch {
            return false
        }
    }

    private static func mapQWeatherIcon(_ iconCode: String?) -> String {
        guard let codeStr = iconCode, let code = Int(codeStr) else { return "thermometer.medium" }
        switch code {
        case 100: return "sun.max.fill"
        case 150: return "moon.stars.fill"
        case 101...103: return "cloud.sun.fill"
        case 151...153: return "cloud.moon.fill"
        case 104, 154: return "cloud.fill"
        case 300...304: return "cloud.bolt.rain.fill"
        case 305...399: return "cloud.rain.fill"
        case 400...499: return "cloud.snow.fill"
        case 500...515: return "cloud.fog.fill"
        default: return "thermometer.medium"
        }
    }

    private static func mapWMOWeatherCode(_ code: Int, isDay: Bool) -> (text: String, symbol: String) {
        switch code {
        case 0:
            return ("晴", isDay ? "sun.max.fill" : "moon.stars.fill")
        case 1, 2:
            return ("多云", isDay ? "cloud.sun.fill" : "cloud.moon.fill")
        case 3:
            return ("阴", "cloud.fill")
        case 45, 48:
            return ("雾", "cloud.fog.fill")
        case 51...57:
            return ("微雨", "cloud.drizzle.fill")
        case 61...67, 80...82:
            return ("雨", "cloud.rain.fill")
        case 71...77, 85, 86:
            return ("雪", "cloud.snow.fill")
        case 95...99:
            return ("雷阵雨", "cloud.bolt.rain.fill")
        default:
            return ("实时", "thermometer.medium")
        }
    }

    // MARK: - 统一 AppData 存储目录与旧版迁移
    private func legacyDocsDirectory() -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private func storageRootDirectory() -> URL? {
        SharedSnapshotStore.appDataDirectory() ?? legacyDocsDirectory()
    }

    private func storageURL(_ name: String) -> URL? {
        storageRootDirectory()?.appendingPathComponent(name)
    }

    private func migrateLegacyDocumentsToUnifiedAppDataIfNeeded() {
        let fm = FileManager.default
        guard let legacyDir = legacyDocsDirectory(),
              let targetDir = SharedSnapshotStore.appDataDirectory(),
              legacyDir.standardizedFileURL != targetDir.standardizedFileURL else {
            return
        }

        for singleFile in [statsFileName, indexFileName, legacyRecordsFileName] {
            let src = legacyDir.appendingPathComponent(singleFile)
            let dst = targetDir.appendingPathComponent(singleFile)
            if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) {
                try? fm.copyItem(at: src, to: dst)
            }
        }

        let legacyTracksDir = legacyDir.appendingPathComponent(tracksFolderName, isDirectory: true)
        let targetTracksDir = targetDir.appendingPathComponent(tracksFolderName, isDirectory: true)
        if fm.fileExists(atPath: legacyTracksDir.path) {
            if !fm.fileExists(atPath: targetTracksDir.path) {
                try? fm.createDirectory(at: targetTracksDir, withIntermediateDirectories: true)
            }
            if let files = try? fm.contentsOfDirectory(at: legacyTracksDir, includingPropertiesForKeys: nil) {
                for f in files {
                    let dst = targetTracksDir.appendingPathComponent(f.lastPathComponent)
                    if !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: f, to: dst)
                    }
                }
            }
        }
    }

    private func ensureTracksDirectory() {
        guard let dir = storageRootDirectory()?.appendingPathComponent(tracksFolderName, isDirectory: true) else { return }
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func trackFileURL(for id: UUID) -> URL? {
        storageRootDirectory()?
            .appendingPathComponent(tracksFolderName, isDirectory: true)
            .appendingPathComponent("\(id.uuidString).json")
    }

    func saveTrackPoints(_ points: [TrackPoint], for id: UUID) {
        ensureTracksDirectory()
        guard let url = trackFileURL(for: id),
              let data = try? JSONEncoder().encode(points) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func loadTrackPoints(for id: UUID) -> [TrackPoint] {
        if let url = trackFileURL(for: id),
           let data = try? Data(contentsOf: url),
           let pts = try? JSONDecoder().decode([TrackPoint].self, from: data) {
            return pts
        }
        if let fallbackURL = legacyDocsDirectory()?.appendingPathComponent(tracksFolderName).appendingPathComponent("\(id.uuidString).json"),
           let data = try? Data(contentsOf: fallbackURL),
           let pts = try? JSONDecoder().decode([TrackPoint].self, from: data) {
            return pts
        }
        return []
    }

    private func loadAndMigratePersistedData() {
        if let url = storageURL(statsFileName),
           let data = try? Data(contentsOf: url),
           let stats = try? JSONDecoder().decode(LifetimeRideStats.self, from: data) {
            lifetimeStats = stats
        }

        if let idxURL = storageURL(indexFileName),
           FileManager.default.fileExists(atPath: idxURL.path),
           let data = try? Data(contentsOf: idxURL),
           let list = try? JSONDecoder().decode([RideSummary].self, from: data) {
            rideSummaries = list
            return
        }

        if let legacyURL = storageURL(legacyRecordsFileName),
           let data = try? Data(contentsOf: legacyURL),
           let legacyList = try? JSONDecoder().decode([RideRecord].self, from: data) {
            var migrated: [RideSummary] = []
            for rec in legacyList {
                saveTrackPoints(rec.points, for: rec.id)
                migrated.append(
                    RideSummary(
                        id: rec.id,
                        startTime: rec.startTime,
                        endTime: rec.endTime,
                        distanceKm: rec.distanceKm,
                        elapsedSeconds: rec.elapsedSeconds,
                        movingSeconds: rec.movingSeconds,
                        maxSpeedKmh: rec.maxSpeedKmh,
                        avgSpeedKmh: rec.avgSpeedKmh,
                        climbMeters: rec.climbMeters,
                        outdoorTempC: rec.outdoorTempC,
                        startSOC: rec.startSOC,
                        endSOC: rec.endSOC,
                        consumedAh: rec.consumedAh
                    )
                )
            }
            rideSummaries = migrated
            saveRideIndex()
            if let backupURL = storageURL("ride_history_v12_migrated.bak") {
                try? FileManager.default.moveItem(at: legacyURL, to: backupURL)
            }
        }
    }

    private func saveLifetimeStats() {
        guard let url = storageURL(statsFileName),
              let data = try? JSONEncoder().encode(lifetimeStats) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func saveRideIndex() {
        guard let url = storageURL(indexFileName),
              let data = try? JSONEncoder().encode(rideSummaries) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func syncWidgetSummary(forceReload: Bool) {
        let summary = RideWidgetSummary(
            outdoorTempC: outdoorTempC,
            weatherText: weatherText,
            isRiding: isRecording && !isPaused,
            currentSpeedKmh: currentSpeedKmh,
            currentTripKm: currentTripKm,
            totalOdometerKm: totalOdometerKm,
            allTimeMaxSpeedKmh: liveBestMaxSpeedKmh,
            lastAvgSpeedKmh: isRecording ? tripAvgSpeedKmh : lifetimeStats.lastAvgSpeedKmh,
            allTimeClimbMeters: liveTotalClimbMeters,
            updatedAt: Date()
        )
        SharedRideStore.save(summary, forceReloadWidget: forceReload)
    }

    // MARK: - GPX 导出与 V1.6 全量备份
    func exportGPXFile(for summary: RideSummary) -> URL? {
        let pts = loadTrackPoints(for: summary.id)
        guard !pts.isEmpty else { return nil }

        let iso = ISO8601DateFormatter()
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="BYDBatteryMonitor" xmlns="http://www.topografix.com/GPX/1/1">
          <trk>
            <name>骑行行程 \(String(format: "%.2fkm", summary.distanceKm))</name>
            <trkseg>

        """
        for p in pts {
            var ext = String(format: "<speed>%.2f</speed>", locale: Locale(identifier: "en_US_POSIX"), p.speedKmh / 3.6)
            if let pw = p.powerWatts { ext += String(format: "<power>%.1f</power>", locale: Locale(identifier: "en_US_POSIX"), pw) }
            if let vv = p.voltageV { ext += String(format: "<voltage>%.2f</voltage>", locale: Locale(identifier: "en_US_POSIX"), vv) }
            if let ct = p.cellTempC { ext += String(format: "<temp>%.1f</temp>", locale: Locale(identifier: "en_US_POSIX"), ct) }
            xml += String(
                format: "      <trkpt lat=\"%.6f\" lon=\"%.6f\"><ele>%.1f</ele><time>%@</time><extensions>%@</extensions></trkpt>\n",
                locale: Locale(identifier: "en_US_POSIX"),
                p.lat, p.lon, p.alt, iso.string(from: p.timestamp), ext
            )
        }
        xml += """
            </trkseg>
          </trk>
        </gpx>
        """

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmm"
        let fileName = "Ride_\(df.string(from: summary.startTime))_\(String(format: "%.1fkm", summary.distanceKm)).gpx"
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do {
            try xml.data(using: .utf8)?.write(to: outURL, options: .atomic)
            return outURL
        } catch {
            return nil
        }
    }

    func exportFullBackupFile() -> URL? {
        var allTracks: [String: [TrackPoint]] = [:]
        for item in rideSummaries {
            allTracks[item.id.uuidString] = loadTrackPoints(for: item.id)
        }

        let intel = BatteryIntelligenceCenter.shared
        let archive = FullAppBackupArchive(
            schemaVersion: 16,
            exportedAt: Date(),
            preferences: VehiclePreferencesStore.load(),
            lifetimeStats: lifetimeStats,
            careState: LiFePO4CareStore.load(),
            rideSummaries: rideSummaries,
            tracksByRideID: allTracks,
            anomalyHistory: intel.anomalyHistory,
            chargingLedger: intel.chargingLedger,
            healthSamples: intel.healthSamples,
            latestSnapshot: BYDBatteryBLEManager.shared.latestSnapshot ?? SharedSnapshotStore.load(),
            batteryProfiles: BatteryProfileStore.loadAll(),
            snapshotsByDevice: SharedSnapshotStore.loadAllByDevice()
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(archive) else { return nil }

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmm"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("BYDBatteryBackup_v16_\(df.string(from: Date())).json")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    func importFullBackup(from url: URL) throws -> Int {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let archive = try decoder.decode(FullAppBackupArchive.self, from: data)

        VehiclePreferencesStore.save(archive.preferences)
        LiFePO4CareStore.save(archive.careState)

        SharedSnapshotStore.mergeImportedSnapshots(archive.snapshotsByDevice)
        if let profiles = archive.batteryProfiles {
            BatteryProfileStore.mergeImported(profiles)
        }

        if SharedSnapshotStore.load() == nil, let snap = archive.latestSnapshot {
            SharedSnapshotStore.save(snap, makeActive: true, forceReloadWidget: false)
            BYDBatteryBLEManager.shared.latestSnapshot = snap
        }

        BatteryIntelligenceCenter.shared.mergeImportedArchives(
            anomalies: archive.anomalyHistory,
            ledger: archive.chargingLedger,
            health: archive.healthSamples
        )

        let existingIDs = Set(rideSummaries.map(\.id))
        var addedCount = 0
        for summary in archive.rideSummaries where !existingIDs.contains(summary.id) {
            rideSummaries.append(summary)
            if let pts = archive.tracksByRideID[summary.id.uuidString] {
                saveTrackPoints(pts, for: summary.id)
            }
            addedCount += 1
        }
        rideSummaries.sort { $0.startTime > $1.startTime }
        saveRideIndex()

        lifetimeStats.baseOdometerKm = max(lifetimeStats.baseOdometerKm, archive.lifetimeStats.baseOdometerKm)
        recalculateLifetimeStatsFromSummaries(
            preserveHistoricalPeak: true,
            importedPeakSpeed: archive.lifetimeStats.allTimeMaxSpeedKmh
        )
        saveLifetimeStats()
        repairAnomalousRideSummariesIfNeeded()
        let importedCare = archive.careState
        rebuildEWMAFromRideHistory()
        if LiFePO4CareStore.load().ewmaAhPerKm == nil, importedCare.ewmaAhPerKm != nil {
            LiFePO4CareStore.save(importedCare)
            ChargingAndCareManager.shared.reloadCareState()
        }
        BYDBatteryBLEManager.shared.reloadProfiles()
        syncWidgetSummary(forceReload: true)
        return addedCount
    }
}
