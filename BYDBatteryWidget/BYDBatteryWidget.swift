import WidgetKit
import SwiftUI
import AppIntents
import ActivityKit

// MARK: - 1. 多电池选择配置 Intent（RefreshBatteryIntent 已统一至 FileBatteryShared 跨进程执行）
nonisolated struct WidgetBatteryEntity: AppEntity, Identifiable, Sendable {
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        TypeDisplayRepresentation(name: "电池档案")
    }
    static var defaultQuery: WidgetBatteryEntityQuery {
        WidgetBatteryEntityQuery()
    }

    let id: String
    let name: String
    let detail: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(detail)"
        )
    }

    static var autoFollow: WidgetBatteryEntity {
        WidgetBatteryEntity(
            id: "auto",
            name: "自动跟随当前电池",
            detail: "显示最近一次连接或主页切换的电池"
        )
    }
}

nonisolated struct WidgetBatteryEntityQuery: EntityQuery, Sendable {
    init() {}

    func entities(for identifiers: [WidgetBatteryEntity.ID]) async throws -> [WidgetBatteryEntity] {
        let all = buildOptions()
        return identifiers.compactMap { id in
            all.first(where: { $0.id == id })
        }
    }

    func suggestedEntities() async throws -> [WidgetBatteryEntity] {
        buildOptions()
    }

    func defaultResult() async -> WidgetBatteryEntity? {
        .autoFollow
    }

    private func buildOptions() -> [WidgetBatteryEntity] {
        var list: [WidgetBatteryEntity] = [.autoFollow]
        let profiles = BatteryProfileStore.loadAll()
        let snapshots = SharedSnapshotStore.loadAllByDevice()

        for p in profiles {
            let socPrefix: String = {
                if let soc = snapshots[p.deviceId]?.validSOCExact {
                    return String(format: "%.0f%% · ", soc)
                }
                return ""
            }()
            let safeAh = p.validRatedAh ?? 24.0
            list.append(WidgetBatteryEntity(
                id: p.deviceId,
                name: p.displayName,
                detail: "\(socPrefix)\(String(format: "%.0fAh", safeAh)) · \(p.shortIdentifierText)"
            ))
        }
        return list
    }
}

struct SelectBatteryWidgetIntent: WidgetConfigurationIntent {
    nonisolated static var title: LocalizedStringResource { "选择监控电池" }

    @Parameter(title: "目标电池")
    var targetBattery: WidgetBatteryEntity?

    nonisolated init() {}
}

// MARK: - 2. 时间线实体与多电池 AppIntentTimelineProvider（支持 90s 蓝牙刷新状态回执自动消退）
nonisolated struct BatteryTimelineEntry: TimelineEntry {
    let date: Date
    let snapshot: BatterySnapshot?
    let prediction: RangePredictionResult?
    let rideSummary: RideWidgetSummary?
    let prefs: VehiclePreferences
    let freshness: SnapshotFreshness
    let isPinnedBattery: Bool
    let targetIntentDeviceId: String
    let syncFeedback: WidgetSilentRefreshOutcome?

    var isStale: Bool {
        freshness.isStaleForDisplay
    }
}

nonisolated struct BatteryTimelineProvider: AppIntentTimelineProvider {
    private let staleThreshold: TimeInterval = 15 * 60
    private let expiredThreshold: TimeInterval = 24 * 3600

    func placeholder(in context: Context) -> BatteryTimelineEntry {
        let sample = BatterySnapshot.sampleFromRealCapture
        let prefs = VehiclePreferences.default
        let pred = RangePredictionEngine.predict(snapshot: sample, prefs: prefs, care: LiFePO4CareState())
        return BatteryTimelineEntry(
            date: Date(),
            snapshot: sample,
            prediction: pred,
            rideSummary: .sample,
            prefs: prefs,
            freshness: .recent,
            isPinnedBattery: false,
            targetIntentDeviceId: "auto",
            syncFeedback: nil
        )
    }

    func snapshot(for configuration: SelectBatteryWidgetIntent, in context: Context) async -> BatteryTimelineEntry {
        let selectedId = await MainActor.run { configuration.targetBattery?.id }
        let resolved = resolveTargetSnapshotAndPrefs(selectedId: selectedId)
        let snap = resolved.snapshot ?? .sampleFromRealCapture
        let ride = SharedRideStore.load() ?? .sample
        let pred = RangePredictionEngine.predict(
            snapshot: snap,
            prefs: resolved.prefs,
            care: resolved.care,
            referenceAvgSpeedKmh: ride.lastAvgSpeedKmh > 5 ? ride.lastAvgSpeedKmh : 22.0
        )
        let freshness = snap.freshness(isConnected: false, now: Date())
        return BatteryTimelineEntry(
            date: Date(),
            snapshot: snap,
            prediction: pred,
            rideSummary: ride,
            prefs: resolved.prefs,
            freshness: freshness,
            isPinnedBattery: resolved.isPinned,
            targetIntentDeviceId: resolved.intentTargetId,
            syncFeedback: nil
        )
    }

    func timeline(for configuration: SelectBatteryWidgetIntent, in context: Context) async -> Timeline<BatteryTimelineEntry> {
        let now = Date()
        let ride = SharedRideStore.load()
        let selectedId = await MainActor.run { configuration.targetBattery?.id }
        let resolved = resolveTargetSnapshotAndPrefs(selectedId: selectedId)
        let activeFeedback = WidgetSyncFeedbackStore.loadValid(
            for: resolved.snapshot?.deviceId ?? selectedId,
            now: now
        )

        guard let snap = resolved.snapshot else {
            let empty = BatteryTimelineEntry(
                date: now,
                snapshot: nil,
                prediction: nil,
                rideSummary: ride,
                prefs: resolved.prefs,
                freshness: .expiredCache,
                isPinnedBattery: resolved.isPinned,
                targetIntentDeviceId: resolved.intentTargetId,
                syncFeedback: activeFeedback
            )
            return Timeline(entries: [empty], policy: .after(now.addingTimeInterval(900)))
        }

        let pred = RangePredictionEngine.predict(
            snapshot: snap,
            prefs: resolved.prefs,
            care: resolved.care,
            referenceAvgSpeedKmh: (ride?.lastAvgSpeedKmh ?? 0) > 5 ? (ride?.lastAvgSpeedKmh ?? 22.0) : 22.0
        )

        let age = now.timeIntervalSince(snap.timestamp)
        var entries: [BatteryTimelineEntry] = []

        let makeEntry: (Date, SnapshotFreshness, WidgetSilentRefreshOutcome?) -> BatteryTimelineEntry = { dt, fresh, fb in
            BatteryTimelineEntry(
                date: dt,
                snapshot: snap,
                prediction: pred,
                rideSummary: ride,
                prefs: resolved.prefs,
                freshness: fresh,
                isPinnedBattery: resolved.isPinned,
                targetIntentDeviceId: resolved.intentTargetId,
                syncFeedback: fb
            )
        }

        if age < staleThreshold {
            let currentFreshness: SnapshotFreshness = age < 300 ? .recent : .warmCache
            entries.append(makeEntry(now, currentFreshness, activeFeedback))

            let offlineDate = snap.timestamp.addingTimeInterval(staleThreshold)
            if let fb = activeFeedback {
                let clearDate = fb.timestamp.addingTimeInterval(WidgetSyncFeedbackStore.ttlSeconds)
                if clearDate > now && clearDate < offlineDate {
                    let midFresh: SnapshotFreshness = clearDate.timeIntervalSince(snap.timestamp) < 300 ? .recent : .warmCache
                    entries.append(makeEntry(clearDate, midFresh, nil))
                }
            }

            entries.append(makeEntry(offlineDate, .offlineCache, nil))
            return Timeline(entries: entries, policy: .after(offlineDate.addingTimeInterval(1800)))
        } else if age < expiredThreshold {
            entries.append(makeEntry(now, .offlineCache, activeFeedback))

            if let fb = activeFeedback {
                let clearDate = fb.timestamp.addingTimeInterval(WidgetSyncFeedbackStore.ttlSeconds)
                if clearDate > now {
                    entries.append(makeEntry(clearDate, .offlineCache, nil))
                }
            }

            let expiredDate = snap.timestamp.addingTimeInterval(expiredThreshold)
            if expiredDate.timeIntervalSince(now) <= 3600 * 6 {
                entries.append(makeEntry(expiredDate, .expiredCache, nil))
            }
            return Timeline(entries: entries, policy: .after(now.addingTimeInterval(1800)))
        } else {
            entries.append(makeEntry(now, .expiredCache, activeFeedback))
            if let fb = activeFeedback {
                let clearDate = fb.timestamp.addingTimeInterval(WidgetSyncFeedbackStore.ttlSeconds)
                if clearDate > now {
                    entries.append(makeEntry(clearDate, .expiredCache, nil))
                }
            }
            return Timeline(entries: entries, policy: .after(now.addingTimeInterval(3600)))
        }
    }

    private func resolveTargetSnapshotAndPrefs(selectedId: String?) -> (snapshot: BatterySnapshot?, prefs: VehiclePreferences, care: LiFePO4CareState?, isPinned: Bool, intentTargetId: String) {
        let basePrefs = VehiclePreferencesStore.load()
        let isPinned = (selectedId != nil && selectedId != "auto" && !(selectedId?.isEmpty ?? true))
        let intentTargetId = isPinned ? (selectedId ?? "auto") : "auto"

        let targetSnap: BatterySnapshot? = {
            if isPinned, let specific = SharedSnapshotStore.load(for: selectedId) {
                return specific
            }
            return SharedSnapshotStore.load()
        }()

        if let snap = targetSnap, let profile = BatteryProfileStore.profile(for: snap.deviceId) {
            return (snap, profile.effectivePreferences(base: basePrefs), profile.careState, isPinned, intentTargetId)
        }
        return (targetSnap, basePrefs, LiFePO4CareStore.load(), isPinned, intentTargetId)
    }
}

// MARK: - 3. 视觉系统、圆环与交互式右上角刷新组件
enum WidgetVisual {
    static let emerald = Color(red: 0.06, green: 0.70, blue: 0.46)
    static let emeraldEnd = Color(red: 0.04, green: 0.56, blue: 0.50)
    static let chargeBlue = Color(red: 0.12, green: 0.56, blue: 0.96)

    static func accent(for snap: BatterySnapshot?, prefs: VehiclePreferences, isStale: Bool) -> Color {
        guard let snap = snap else { return emerald }
        if snap.hasHardwareFault || snap.isSubZeroChargingHazard { return .red }
        if snap.currentAmps > 0.25 && !isStale { return chargeBlue }
        if let soc = snap.validSOCExact, soc <= prefs.lowBatteryWarningPercent { return .orange }
        return emerald
    }
}

struct WidgetCardBackground: View {
    @Environment(\.widgetFamily) private var family
    let entry: BatteryTimelineEntry

    var body: some View {
        switch family {
        case .accessoryCircular:
            AccessoryWidgetBackground()
        case .accessoryRectangular, .accessoryInline:
            Color.clear
        default:
            let tint = WidgetVisual.accent(for: entry.snapshot, prefs: entry.prefs, isStale: entry.isStale)
            ZStack {
                Color(.systemBackground)
                LinearGradient(
                    colors: [
                        tint.opacity(entry.isStale ? 0.07 : 0.16),
                        tint.opacity(0.02),
                        Color.clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
    }
}

struct BatterySOCRing: View {
    let soc: Double?
    let accent: Color
    let isCharging: Bool
    let lineWidth: CGFloat

    var body: some View {
        let ringProgress: Double = {
            guard let s = soc else { return 0.0 }
            return s > 0 ? min(max(s / 100.0, 0.03), 1.0) : 0.0
        }()

        ZStack {
            Circle()
                .stroke(accent.opacity(0.15), lineWidth: lineWidth)
            if ringProgress > 0 {
                Circle()
                    .trim(from: 0, to: ringProgress)
                    .stroke(
                        AngularGradient(
                            colors: [accent.opacity(0.78), accent],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .widgetAccentable()
            }

            VStack(spacing: 0) {
                if isCharging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(accent)
                }
                HStack(alignment: .firstTextBaseline, spacing: 0.5) {
                    Text(soc.map { String(format: "%.0f", $0) } ?? "--")
                        .font(.system(.title3, design: .rounded, weight: .heavy))
                        .monospacedDigit()
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                    Text("%")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            .invalidatableContent()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            soc.map { "剩余电量 \(Int($0.rounded()))%\(isCharging ? "，正在充电" : "")" } ?? "剩余电量未知"
        )
    }
}

// MARK: - 4. 小组件多尺寸主视图（桌面 Bento 布局 + 锁屏紧凑插件）
struct BYDBatteryWidgetEntryView: View {
    @Environment(\.widgetFamily) var family
    let entry: BatteryTimelineEntry

    var body: some View {
        if let snap = entry.snapshot {
            let pred = entry.prediction ?? RangePredictionEngine.predict(snapshot: snap, prefs: entry.prefs)
            switch family {
            case .systemSmall:
                smallView(snap, pred: pred, ride: entry.rideSummary)
                    .padding(12.5)
            case .systemMedium:
                mediumView(snap, pred: pred, ride: entry.rideSummary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            case .accessoryCircular:
                lockCircularView(snap)
            case .accessoryRectangular:
                lockRectangularView(snap, pred: pred, ride: entry.rideSummary)
                    .padding(.horizontal, 2)
            default:
                largeView(snap, pred: pred, ride: entry.rideSummary)
                    .padding(14)
            }
        } else {
            switch family {
            case .accessoryCircular:
                lockCircularEmptyView
            case .accessoryRectangular:
                lockRectangularEmptyView
                    .padding(.horizontal, 2)
            default:
                emptyWidgetView
                    .padding(14)
            }
        }
    }

    // MARK: - 状态指示圆点与 90s 静默蓝牙回执徽标
    private func statusDotColor(for snap: BatterySnapshot) -> Color {
        if let fb = entry.syncFeedback {
            return fb.status == .synced ? .green : .orange
        }
        if entry.freshness == .expiredCache { return .red }
        return entry.isStale ? .orange : .green
    }

    private func statusBadgeInfo(for snap: BatterySnapshot, accent: Color) -> (text: String, color: Color) {
        if let fb = entry.syncFeedback {
            if fb.status == .synced {
                return (fb.message, WidgetVisual.emerald)
            } else {
                return (fb.message, .orange)
            }
        }
        if entry.freshness == .expiredCache {
            return ("缓存超24h", .red)
        }
        let c: Color = entry.isStale ? .orange : accent
        return (entry.freshness.badgeText, c)
    }

    // 右上角圆形蓝牙静默刷新按钮（视觉 28x28，实际归档触控热区外扩至 42x34 防误触背景）
    private func widgetCircleRefreshButton(accent: Color) -> some View {
        Button(intent: RefreshBatteryIntent(targetDeviceId: entry.targetIntentDeviceId)) {
            ZStack(alignment: .trailing) {
                Color.clear
                    .frame(width: 42, height: 34)
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.16))
                        .frame(width: 28, height: 28)
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("后台蓝牙静默刷新电池数据")
    }

    // 右上角胶囊蓝牙静默刷新按钮（外扩透明触控区至 33pt 高度，避免拇指点偏打开主 App）
    private func widgetCapsuleRefreshButton(title: String, accent: Color) -> some View {
        Button(intent: RefreshBatteryIntent(targetDeviceId: entry.targetIntentDeviceId)) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
            }
            .foregroundStyle(accent)
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(accent.opacity(0.15), in: Capsule())
            .padding(.vertical, 3)
            .padding(.leading, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("后台蓝牙静默刷新电池数据")
    }

    // MARK: - 空数据视图
    private var lockCircularEmptyView: some View {
        Gauge(value: 0, in: 0...100) {
            Image(systemName: "bolt.batteryblock.fill")
        } currentValueLabel: {
            Text("--%")
                .font(.system(.caption, design: .rounded, weight: .bold))
        }
        .gaugeStyle(.accessoryCircular)
    }

    private var lockRectangularEmptyView: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: "bolt.batteryblock.fill")
                    .font(.caption2)
                Text(entry.prefs.vehicleNickname)
                    .font(.system(.headline, design: .rounded, weight: .bold))
                    .lineLimit(1)
            }
            Text("打开 App 同步电池状态")
                .font(.system(.caption, design: .rounded, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var emptyWidgetView: some View {
        VStack(spacing: 8) {
            Image(systemName: "bolt.batteryblock.fill")
                .font(.title2)
                .foregroundStyle(WidgetVisual.emerald)
            Text("尚未同步电池快照")
                .font(.system(.caption, design: .rounded, weight: .bold))
            if !SharedSnapshotStore.isAppGroupActive {
                Text("当前签名未开启 App Groups 共享")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            } else {
                widgetCapsuleRefreshButton(title: "尝试蓝牙同步", accent: WidgetVisual.emerald)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 锁屏圆形与矩形组件
    private func lockCircularView(_ snap: BatterySnapshot) -> some View {
        let validSOC = snap.validSOCExact
        let gaugeVal = min(max(validSOC ?? 0, 0), 100)
        return Gauge(value: gaugeVal, in: 0...100) {
            Image(systemName: snap.currentAmps > 0.25 ? "bolt.fill" : "bicycle")
        } currentValueLabel: {
            Text(validSOC.map { "\(Int($0.rounded()))%" } ?? "--%")
                .font(.system(.caption, design: .rounded, weight: .bold))
        }
        .gaugeStyle(.accessoryCircular)
    }

    private func lockRectangularView(_ snap: BatterySnapshot, pred: RangePredictionResult, ride: RideWidgetSummary?) -> some View {
        let validSOC = snap.validSOCExact
        let socText = validSOC.map { "\(Int($0.rounded()))%" } ?? "--%"
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: snap.currentAmps > 0.25 ? "bolt.fill" : "bolt.batteryblock.fill")
                    .font(.caption2)
                Text(snap.displayTitle(prefs: entry.prefs))
                    .font(.system(.headline, design: .rounded, weight: .bold))
                    .lineLimit(1)
                Spacer()
                if entry.freshness == .expiredCache {
                    Text("过期")
                        .font(.caption2.bold())
                } else if let temp = ride?.outdoorTempC {
                    Text(String(format: "%.0f°C", temp))
                        .font(.caption2.weight(.semibold))
                }
            }
            Text("余电 \(socText) · 约 \(pred.expectedKm)km (\(pred.conservativeKm)~\(pred.ecoKm))")
                .font(.system(.caption, design: .rounded, weight: .medium))
                .lineLimit(1)
            ProgressView(value: min(max(validSOC ?? 0, 0), 100), total: 100)
        }
    }

    // MARK: - 小号桌面组件 (systemSmall)：右上角直刷 + 双列英雄参数 + 底部状态胶囊条
    private func smallView(_ snap: BatterySnapshot, pred: RangePredictionResult, ride: RideWidgetSummary?) -> some View {
        let accent = WidgetVisual.accent(for: snap, prefs: entry.prefs, isStale: entry.isStale)
        let dotColor = statusDotColor(for: snap)

        let liveSubMetric: String = {
            if !entry.isStale && snap.currentAmps > 0.25 {
                return String(format: "+%.0fW 充电", snap.powerWatts)
            } else if !entry.isStale && snap.currentAmps < -0.25 {
                return String(format: "-%.0fW 输出", snap.powerWatts)
            }
            return String(format: "%.1fV", snap.totalVoltage)
        }()

        let footerStatusColor: Color = {
            if let fb = entry.syncFeedback {
                return fb.status == .synced ? WidgetVisual.emerald : .orange
            }
            return entry.freshness == .expiredCache ? .red : .secondary
        }()

        return VStack(alignment: .leading, spacing: 0) {
            // 1. 顶栏：圆点 + 昵称 + 右上角静默蓝牙刷新圆钮
            HStack(spacing: 4) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6.5, height: 6.5)
                Text(snap.displayTitle(prefs: entry.prefs))
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .lineLimit(1)
                if entry.isPinnedBattery {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                widgetCircleRefreshButton(accent: accent)
            }

            Spacer(minLength: 4)

            // 2. 中部主视觉：SOC 渐变环 + 续航与电压
            HStack(spacing: 9) {
                BatterySOCRing(
                    soc: snap.validSOCExact,
                    accent: accent,
                    isCharging: snap.currentAmps > 0.25 && !entry.isStale,
                    lineWidth: 6.5
                )
                .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                        Text("\(pred.expectedKm)")
                            .font(.system(size: 23, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .minimumScaleFactor(0.72)
                            .lineLimit(1)
                            .invalidatableContent()
                        Text("km")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    Text("\(pred.conservativeKm)~\(pred.ecoKm) km")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(liveSubMetric)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            // 3. 底部状态胶囊栏：同步回执/相对时间 + 温度
            HStack(spacing: 4) {
                Group {
                    if let fb = entry.syncFeedback {
                        Text(fb.message)
                    } else if entry.freshness == .expiredCache {
                        Text("缓存超24h")
                    } else {
                        Text("\(snap.timestamp, style: .relative)前")
                    }
                }
                .font(.system(size: 9.5, weight: entry.syncFeedback != nil ? .bold : .medium, design: .rounded))
                .foregroundStyle(footerStatusColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                if let outTemp = ride?.outdoorTempC {
                    Text(String(format: "外%.0f°", outTemp))
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.orange)
                } else {
                    Text(String(format: "芯%.0f°C", snap.cellTempC))
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    // MARK: - 中号桌面组件 (systemMedium)：全宽顶栏 + 左环右 2x2 Bento 仪表卡
    private func mediumView(_ snap: BatterySnapshot, pred: RangePredictionResult, ride: RideWidgetSummary?) -> some View {
        let accent = WidgetVisual.accent(for: snap, prefs: entry.prefs, isStale: entry.isStale)
        let dotColor = statusDotColor(for: snap)
        let badge = statusBadgeInfo(for: snap, accent: accent)
        let isActivelyCharging = snap.currentAmps > 0.25 && !entry.isStale

        let secondTileTitle = isActivelyCharging ? "充电功率 / 总压" : "总压 / 剩余能量"
        let secondTileValue = isActivelyCharging
            ? String(format: "%.0fW · %.1fV", snap.powerWatts, snap.totalVoltage)
            : String(format: "%.1fV · %.0fWh", snap.totalVoltage, snap.remainingEnergyWh)

        let fourthTileTitle = pred.commuteDistanceKm >= 1.0 ? String(format: "往返 %.0fkm 评估", pred.commuteDistanceKm) : "电芯最大压差"
        let fourthTileValue: String = {
            if pred.commuteDistanceKm >= 1.0 {
                if let rem = pred.estimatedAfterCommuteSOC, pred.isCommuteSufficient {
                    return String(format: "返程余 %.0f%%", rem)
                }
                return "建议先充电"
            }
            return snap.cellDeltaMV.map { "\($0) mV" } ?? "--"
        }()
        let fourthTileTint: Color = pred.commuteDistanceKm >= 1.0
            ? (pred.isCommuteSufficient ? WidgetVisual.emerald : .orange)
            : .teal

        return VStack(alignment: .leading, spacing: 8) {
            // 1. 全宽顶栏：昵称不再被截断，右上角提供易点的“刷新”胶囊按钮
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(snap.displayTitle(prefs: entry.prefs))
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .lineLimit(1)
                if entry.isPinnedBattery {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                }
                Text(badge.text)
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(badge.color)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(badge.color.opacity(0.14), in: Capsule())

                if entry.freshness != .expiredCache {
                    Text("\(snap.timestamp, style: .relative)前")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
                widgetCapsuleRefreshButton(title: "刷新", accent: accent)
            }

            // 2. 主体：左侧电量圆环 + 右侧 2x2 Bento 指标网格
            HStack(spacing: 12) {
                VStack(spacing: 6) {
                    BatterySOCRing(
                        soc: snap.validSOCExact,
                        accent: accent,
                        isCharging: isActivelyCharging,
                        lineWidth: 7.2
                    )
                    .frame(width: 58, height: 58)

                    Text(entry.isStale ? "离线缓存" : snap.chargeStateText)
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(entry.isStale ? .secondary : accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background((entry.isStale ? Color.secondary : accent).opacity(0.13), in: Capsule())
                }
                .frame(width: 74)

                Grid(alignment: .leading, horizontalSpacing: 7, verticalSpacing: 6) {
                    GridRow {
                        bentoTile(
                            icon: "road.lanes",
                            tint: accent,
                            title: "续航 (\(pred.conservativeKm)~\(pred.ecoKm)km)",
                            value: "约 \(pred.expectedKm) km"
                        )
                        bentoTile(
                            icon: "bolt.fill",
                            tint: .blue,
                            title: secondTileTitle,
                            value: secondTileValue
                        )
                    }
                    GridRow {
                        bentoTile(
                            icon: "thermometer.medium",
                            tint: .orange,
                            title: "电芯 / 室外温度",
                            value: String(format: "%.1f° / %@", snap.cellTempC, ride?.outdoorTempC.map { String(format: "%.0f°C", $0) } ?? "--")
                        )
                        bentoTile(
                            icon: pred.commuteDistanceKm >= 1.0 ? "checkmark.circle.fill" : "waveform.path.ecg",
                            tint: fourthTileTint,
                            title: fourthTileTitle,
                            value: fourthTileValue
                        )
                    }
                }
            }
        }
    }

    // MARK: - 大号桌面组件 (systemLarge)：专属四层全景看板（顶栏 + 英雄决策卡 + 3x2 电学矩阵 + 15串均衡谱）
    private func largeView(_ snap: BatterySnapshot, pred: RangePredictionResult, ride: RideWidgetSummary?) -> some View {
        let accent = WidgetVisual.accent(for: snap, prefs: entry.prefs, isStale: entry.isStale)
        let dotColor = statusDotColor(for: snap)
        let badge = statusBadgeInfo(for: snap, accent: accent)
        let safeRatedAh = snap.effectiveRatedAh
        let isActivelyCharging = snap.currentAmps > 0.25 && !entry.isStale

        let powerDisplay: String = {
            if abs(snap.currentAmps) <= 0.25 {
                return String(format: "%.0fW (静置)", snap.powerWatts)
            }
            return String(format: "%.0fW (%+.1fA)", snap.powerWatts, snap.currentAmps)
        }()

        let cycleAndHealthText: String = {
            if snap.hasHardwareFault { return "故障告警" }
            if let cyc = snap.cycleCount { return "\(cyc)次 · 正常" }
            return "保护板正常"
        }()

        let commuteBadgeText: String = {
            if pred.commuteDistanceKm >= 1.0 {
                if let rem = pred.estimatedAfterCommuteSOC, pred.isCommuteSufficient {
                    return String(format: "往返%.0fkm 余%.0f%%", pred.commuteDistanceKm, rem)
                }
                return String(format: "往返%.0fkm 需补电", pred.commuteDistanceKm)
            }
            return "\(pred.confidenceLevel.rawValue)可信度模型"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            // 1. 顶栏
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7.5, height: 7.5)
                Text(snap.displayTitle(prefs: entry.prefs))
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .lineLimit(1)
                if entry.isPinnedBattery {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                Text(badge.text)
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .foregroundStyle(badge.color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(badge.color.opacity(0.14), in: Capsule())

                Text("\(snap.timestamp, style: .relative)前")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)
                widgetCapsuleRefreshButton(title: "蓝牙刷新", accent: accent)
            }

            // 2. 着色英雄决策横幅卡片
            HStack(spacing: 12) {
                BatterySOCRing(
                    soc: snap.validSOCExact,
                    accent: accent,
                    isCharging: isActivelyCharging,
                    lineWidth: 7.0
                )
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.isStale ? "上次停车记录" : snap.friendlyStateText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("预计")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("\(pred.expectedKm)")
                            .font(.system(size: 25, weight: .heavy, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .invalidatableContent()
                        Text("km")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    Text("区间 \(pred.conservativeKm) ~ \(pred.ecoKm) km（保守~省电）")
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    Text(commuteBadgeText)
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(pred.isCommuteSufficient ? accent : .orange)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3)
                        .background((pred.isCommuteSufficient ? accent : Color.orange).opacity(0.14), in: Capsule())

                    Text(String(format: "%.0f Wh 余能", snap.remainingEnergyWh))
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .monospacedDigit()

                    Text(String(format: "%.2f / %.0f Ah", max(0, snap.remainingAh), safeRatedAh))
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(accent.opacity(0.075))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(accent.opacity(0.16), lineWidth: 0.8)
            )

            // 3. 3x2 核心电学 Bento 矩阵
            Grid(alignment: .leading, horizontalSpacing: 7, verticalSpacing: 6.5) {
                GridRow {
                    bentoTile(
                        icon: "bolt.circle.fill",
                        tint: .blue,
                        title: "电池总压",
                        value: String(format: "%.2f V", snap.totalVoltage)
                    )
                    bentoTile(
                        icon: "gauge.with.dots.needle.67percent",
                        tint: snap.currentAmps < -0.25 ? .orange : WidgetVisual.chargeBlue,
                        title: "实时功率",
                        value: powerDisplay
                    )
                    bentoTile(
                        icon: "thermometer.medium",
                        tint: .orange,
                        title: "电芯 / 室外",
                        value: String(format: "%.1f° / %@", snap.cellTempC, ride?.outdoorTempC.map { String(format: "%.0f°C", $0) } ?? "--")
                    )
                }
                GridRow {
                    bentoTile(
                        icon: "waveform.path.ecg",
                        tint: .teal,
                        title: "单串压差",
                        value: snap.cellDeltaMV.map { "\($0) mV" } ?? "--"
                    )
                    bentoTile(
                        icon: "sparkles",
                        tint: .indigo,
                        title: "能耗基准",
                        value: String(format: "%.1f Wh/km", pred.basisWhPerKm)
                    )
                    bentoTile(
                        icon: snap.hasHardwareFault ? "exclamationmark.triangle.fill" : "checkmark.shield.fill",
                        tint: snap.hasHardwareFault ? .red : .green,
                        title: "循环 / 保护板",
                        value: cycleAndHealthText
                    )
                }
            }

            // 4. 15 串磷酸铁锂均衡谱（支持弱势掉队电芯自动标红预警）
            if let cells = snap.cellVoltages?.compactMap({ $0 }), !cells.isEmpty {
                let minV = cells.min() ?? 3.20
                let maxV = cells.max() ?? 3.35
                let minBase = minV - 0.015
                let span = max(maxV - minBase, 0.03)

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("\(snap.effectiveCellCount) 串磷酸铁锂均衡谱")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.3fV ~ %.3fV", minV, maxV))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    HStack(alignment: .bottom, spacing: 3.5) {
                        ForEach(Array(cells.enumerated()), id: \.offset) { idx, v in
                            let ratio = min(max((v - minBase) / span, 0.26), 1.0)
                            let isWeakCell = (maxV - minV >= 0.030) && abs(v - minV) < 0.0005
                            let barColor: Color = isWeakCell ? .red : accent.opacity(entry.isStale ? 0.52 : 0.88)

                            VStack(spacing: 2) {
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(barColor)
                                    .frame(height: 22 * ratio)
                                Text("\(idx + 1)")
                                    .font(.system(size: 7.5, weight: isWeakCell ? .heavy : .medium, design: .rounded))
                                    .foregroundStyle(isWeakCell ? .red : .secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .bottom)
                        }
                    }
                    .frame(height: 32, alignment: .bottom)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.042), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.05), lineWidth: 0.6)
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(snap.effectiveCellCount)串电芯均衡柱状图，压差 \(snap.cellDeltaMV ?? 0) 毫伏")
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.caption)
                        .foregroundStyle(accent)
                    Text("靠近车辆点击右上角「蓝牙刷新」，即可同步 \(snap.effectiveCellCount) 串电芯电压谱")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }

            Spacer(minLength: 0)
        }
    }

    private func bentoTile(icon: String, tint: Color, title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(spacing: 3.5) {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .invalidatableContent()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8.5)
        .padding(.vertical, 5.5)
        .background(Color.primary.opacity(0.042), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.045), lineWidth: 0.6)
        )
        .accessibilityElement(children: .combine)
    }
}

struct BYDBatteryWidget: Widget {
    let kind: String = "BYDBatteryWidget"

    var body: some WidgetConfiguration {
        AppIntentConfiguration(
            kind: kind,
            intent: SelectBatteryWidgetIntent.self,
            provider: BatteryTimelineProvider()
        ) { entry in
            BYDBatteryWidgetEntryView(entry: entry)
                .environment(\.locale, Locale(identifier: "zh-Hans"))
                .containerBackground(for: .widget) {
                    WidgetCardBackground(entry: entry)
                }
        }
        .configurationDisplayName("比亚迪智能电池管家")
        .description("支持右上角后台蓝牙静默刷新与多电池锁定，实时掌控电量、EWMA 续航与 15 串电芯均衡。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryCircular,
            .accessoryRectangular
        ])
        .contentMarginsDisabled()
    }
}

// MARK: - 5. 离线推算版充电灵动岛与锁屏实时活动 (Live Activity)
struct BYDChargingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ChargingActivityAttributes.self) { context in
            let state = context.state
            let safeEnd = max(state.estimatedFullDate, state.anchorDate.addingTimeInterval(60))

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "bolt.circle.fill")
                        .font(.title3)
                        .foregroundStyle(WidgetVisual.chargeBlue)
                    Text("\(context.attributes.vehicleName) · 充电中")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                    Spacer()
                    Text(state.isLiveBLE ? "蓝牙直连" : "离线推算")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(state.isLiveBLE ? WidgetVisual.chargeBlue : .orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((state.isLiveBLE ? WidgetVisual.chargeBlue : Color.orange).opacity(0.16), in: Capsule())
                }

                HStack(alignment: .lastTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("预计充满倒计时")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(timerInterval: state.anchorDate...safeEnd, countsDown: true)
                            .font(.system(.title2, design: .rounded, weight: .heavy))
                            .monospacedDigit()
                            .foregroundStyle(WidgetVisual.chargeBlue)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("预计 \(safeEnd.formatted(date: .omitted, time: .shortened)) 充满")
                            .font(.system(.caption, design: .rounded, weight: .bold))
                        Text(String(format: "起始 %.0f%% · %.0fW · 电芯 %.0f°C", state.anchorSOC, state.chargingWatts, state.cellTempC))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(16)
            .activityBackgroundTint(Color(.secondarySystemBackground))
        } dynamicIsland: { context in
            let state = context.state
            let safeEnd = max(state.estimatedFullDate, state.anchorDate.addingTimeInterval(60))

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.fill")
                            .foregroundStyle(.cyan)
                        Text(context.attributes.vehicleName)
                            .font(.caption.bold())
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(state.isLiveBLE ? "实时" : "推算")
                        .font(.caption2.bold())
                        .foregroundStyle(state.isLiveBLE ? .cyan : .orange)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("距离充满还需")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Text(timerInterval: state.anchorDate...safeEnd, countsDown: true)
                                .font(.system(.headline, design: .rounded, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(.cyan)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("预计 \(safeEnd.formatted(date: .omitted, time: .shortened)) 充满")
                                .font(.caption.bold())
                            Text(String(format: "%.0f W (%.1f A)", state.chargingWatts, state.chargingAmps))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: "bolt.fill")
                    .foregroundStyle(.cyan)
            } compactTrailing: {
                Text(timerInterval: state.anchorDate...safeEnd, countsDown: true)
                    .monospacedDigit()
                    .font(.caption2.bold())
                    .foregroundStyle(.cyan)
                    .frame(maxWidth: 52)
            } minimal: {
                Image(systemName: "bolt.fill")
                    .foregroundStyle(.cyan)
            }
        }
    }
}
