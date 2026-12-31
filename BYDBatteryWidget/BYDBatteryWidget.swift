import WidgetKit
import SwiftUI
import AppIntents
import ActivityKit

// MARK: - 1. 小组件刷新与多电池选择配置 Intent
nonisolated struct RefreshBatteryIntent: AppIntent {
    static var title: LocalizedStringResource { "同步最新电池快照" }

    init() {}

    func perform() async throws -> some IntentResult {
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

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

// 保持默认 MainActor 隔离以兼容 @Parameter 合成存储属性，仅对协议要求标记 nonisolated
struct SelectBatteryWidgetIntent: WidgetConfigurationIntent {
    nonisolated static var title: LocalizedStringResource { "选择监控电池" }

    @Parameter(title: "目标电池")
    var targetBattery: WidgetBatteryEntity?

    nonisolated init() {}
}

// MARK: - 2. 时间线实体与多电池 AppIntentTimelineProvider
nonisolated struct BatteryTimelineEntry: TimelineEntry {
    let date: Date
    let snapshot: BatterySnapshot?
    let prediction: RangePredictionResult?
    let rideSummary: RideWidgetSummary?
    let prefs: VehiclePreferences
    let freshness: SnapshotFreshness
    let isPinnedBattery: Bool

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
            isPinnedBattery: false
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
            isPinnedBattery: resolved.isPinned
        )
    }

    func timeline(for configuration: SelectBatteryWidgetIntent, in context: Context) async -> Timeline<BatteryTimelineEntry> {
        let now = Date()
        let ride = SharedRideStore.load()
        let selectedId = await MainActor.run { configuration.targetBattery?.id }
        let resolved = resolveTargetSnapshotAndPrefs(selectedId: selectedId)

        guard let snap = resolved.snapshot else {
            let empty = BatteryTimelineEntry(
                date: now,
                snapshot: nil,
                prediction: nil,
                rideSummary: ride,
                prefs: resolved.prefs,
                freshness: .expiredCache,
                isPinnedBattery: resolved.isPinned
            )
            return Timeline(entries: [empty], policy: .never)
        }

        let pred = RangePredictionEngine.predict(
            snapshot: snap,
            prefs: resolved.prefs,
            care: resolved.care,
            referenceAvgSpeedKmh: (ride?.lastAvgSpeedKmh ?? 0) > 5 ? (ride?.lastAvgSpeedKmh ?? 22.0) : 22.0
        )

        let age = now.timeIntervalSince(snap.timestamp)
        var entries: [BatteryTimelineEntry] = []

        if age < staleThreshold {
            let currentFreshness: SnapshotFreshness = age < 300 ? .recent : .warmCache
            entries.append(BatteryTimelineEntry(
                date: now,
                snapshot: snap,
                prediction: pred,
                rideSummary: ride,
                prefs: resolved.prefs,
                freshness: currentFreshness,
                isPinnedBattery: resolved.isPinned
            ))
            let offlineDate = snap.timestamp.addingTimeInterval(staleThreshold)
            entries.append(BatteryTimelineEntry(
                date: offlineDate,
                snapshot: snap,
                prediction: pred,
                rideSummary: ride,
                prefs: resolved.prefs,
                freshness: .offlineCache,
                isPinnedBattery: resolved.isPinned
            ))
            let nextReload = offlineDate.addingTimeInterval(1800)
            return Timeline(entries: entries, policy: .after(nextReload))
        } else if age < expiredThreshold {
            entries.append(BatteryTimelineEntry(
                date: now,
                snapshot: snap,
                prediction: pred,
                rideSummary: ride,
                prefs: resolved.prefs,
                freshness: .offlineCache,
                isPinnedBattery: resolved.isPinned
            ))
            let expiredDate = snap.timestamp.addingTimeInterval(expiredThreshold)
            if expiredDate.timeIntervalSince(now) <= 3600 * 6 {
                entries.append(BatteryTimelineEntry(
                    date: expiredDate,
                    snapshot: snap,
                    prediction: pred,
                    rideSummary: ride,
                    prefs: resolved.prefs,
                    freshness: .expiredCache,
                    isPinnedBattery: resolved.isPinned
                ))
            }
            return Timeline(entries: entries, policy: .after(now.addingTimeInterval(1800)))
        } else {
            let expiredEntry = BatteryTimelineEntry(
                date: now,
                snapshot: snap,
                prediction: pred,
                rideSummary: ride,
                prefs: resolved.prefs,
                freshness: .expiredCache,
                isPinnedBattery: resolved.isPinned
            )
            return Timeline(entries: [expiredEntry], policy: .after(now.addingTimeInterval(3600)))
        }
    }

    private func resolveTargetSnapshotAndPrefs(selectedId: String?) -> (snapshot: BatterySnapshot?, prefs: VehiclePreferences, care: LiFePO4CareState?, isPinned: Bool) {
        let basePrefs = VehiclePreferencesStore.load()
        let isPinned = (selectedId != nil && selectedId != "auto")

        let targetSnap: BatterySnapshot? = {
            if isPinned, let specific = SharedSnapshotStore.load(for: selectedId) {
                return specific
            }
            return SharedSnapshotStore.load()
        }()

        if let snap = targetSnap, let profile = BatteryProfileStore.profile(for: snap.deviceId) {
            return (snap, profile.effectivePreferences(base: basePrefs), profile.careState, isPinned)
        }
        return (targetSnap, basePrefs, LiFePO4CareStore.load(), isPinned)
    }
}

// MARK: - 3. 视觉辅助与渐变圆环（缺失 SOC 显示 --% 诚实占位，支持 VoiceOver 朗读）
enum WidgetVisual {
    static let emerald = Color(red: 0.07, green: 0.72, blue: 0.48)
    static let chargeBlue = Color(red: 0.14, green: 0.58, blue: 0.96)

    static func accent(for snap: BatterySnapshot?, prefs: VehiclePreferences, isStale: Bool) -> Color {
        guard let snap = snap else { return emerald }
        if snap.hasHardwareFault || snap.isSubZeroChargingHazard { return .red }
        if snap.currentAmps > 0.25 && !isStale { return chargeBlue }
        if let soc = snap.validSOCExact, soc <= prefs.lowBatteryWarningPercent { return .orange }
        return emerald
    }
}

struct WidgetCardBackground: View {
    let entry: BatteryTimelineEntry

    var body: some View {
        let tint = WidgetVisual.accent(for: entry.snapshot, prefs: entry.prefs, isStale: entry.isStale)
        ZStack {
            Color(.systemBackground)
            LinearGradient(
                colors: [tint.opacity(entry.isStale ? 0.06 : 0.14), Color.clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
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
                .stroke(accent.opacity(0.16), lineWidth: lineWidth)
            if ringProgress > 0 {
                Circle()
                    .trim(from: 0, to: ringProgress)
                    .stroke(
                        AngularGradient(colors: [accent.opacity(0.8), accent], center: .center),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
            }

            VStack(spacing: 0) {
                if isCharging {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(accent)
                }
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Text(soc.map { String(format: "%.0f", $0) } ?? "--")
                        .font(.system(.title3, design: .rounded, weight: .heavy))
                        .monospacedDigit()
                    Text("%")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            soc.map { "剩余电量 \(Int($0.rounded()))%\(isCharging ? "，正在充电" : "")" } ?? "剩余电量未知"
        )
    }
}

struct BYDBatteryWidgetEntryView: View {
    @Environment(\.widgetFamily) var family
    let entry: BatteryTimelineEntry

    var body: some View {
        if let snap = entry.snapshot {
            let pred = entry.prediction ?? RangePredictionEngine.predict(snapshot: snap, prefs: entry.prefs)
            switch family {
            case .systemSmall:
                smallView(snap, pred: pred, ride: entry.rideSummary)
            case .systemMedium:
                mediumView(snap, pred: pred, ride: entry.rideSummary)
            case .accessoryCircular:
                lockCircularView(snap)
            case .accessoryRectangular:
                lockRectangularView(snap, pred: pred, ride: entry.rideSummary)
            default:
                largeView(snap, pred: pred, ride: entry.rideSummary)
            }
        } else {
            emptyWidgetView
        }
    }

    private var emptyWidgetView: some View {
        VStack(spacing: 6) {
            Image(systemName: "bolt.batteryblock.fill")
                .font(.largeTitle)
                .foregroundStyle(WidgetVisual.emerald)
            Text("打开 App 连接电池")
                .font(.system(.caption, design: .rounded, weight: .semibold))
                .foregroundStyle(.secondary)
        }
    }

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

    private func smallView(_ snap: BatterySnapshot, pred: RangePredictionResult, ride: RideWidgetSummary?) -> some View {
        let accent = WidgetVisual.accent(for: snap, prefs: entry.prefs, isStale: entry.isStale)
        let dotColor: Color = entry.freshness == .expiredCache ? .red : (entry.isStale ? .orange : .green)

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(snap.displayTitle(prefs: entry.prefs))
                    .font(.system(.caption, design: .rounded, weight: .bold))
                    .lineLimit(1)
                if entry.isPinnedBattery {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let outTemp = ride?.outdoorTempC {
                    Text(String(format: "%.0f°", outTemp))
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(.orange)
                }
            }

            HStack(spacing: 10) {
                BatterySOCRing(
                    soc: snap.validSOCExact,
                    accent: accent,
                    isCharging: snap.currentAmps > 0.25 && !entry.isStale,
                    lineWidth: 7.5
                )
                .frame(width: 55, height: 55)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(pred.expectedKm)")
                            .font(.system(.title3, design: .rounded, weight: .heavy))
                            .monospacedDigit()
                        Text("km")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    Text("\(pred.conservativeKm)~\(pred.ecoKm)km")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text(String(format: "%.1fV", snap.totalVoltage))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(accent)
                }
            }

            Spacer(minLength: 0)

            HStack {
                Text(entry.freshness == .expiredCache ? "缓存超24h" : "\(snap.timestamp, style: .relative)前")
                    .font(.system(size: 9, weight: entry.freshness == .expiredCache ? .bold : .regular))
                    .foregroundStyle(entry.freshness == .expiredCache ? .orange : .secondary)
                    .lineLimit(1)
                Spacer()
                Button(intent: RefreshBatteryIntent()) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新电池小组件")
            }
        }
    }

    private func mediumView(_ snap: BatterySnapshot, pred: RangePredictionResult, ride: RideWidgetSummary?) -> some View {
        let accent = WidgetVisual.accent(for: snap, prefs: entry.prefs, isStale: entry.isStale)
        let badgeColor: Color = entry.freshness == .expiredCache ? .orange : (entry.isStale ? .secondary : accent)

        let fourthCellTitle = pred.commuteDistanceKm >= 1.0 ? "通勤往返评估" : "累计总里程"
        let fourthCellValue: String = {
            if pred.commuteDistanceKm >= 1.0 {
                if let rem = pred.estimatedAfterCommuteSOC, pred.isCommuteSufficient {
                    return String(format: "返程余 %.0f%%", rem)
                }
                return "电量需补能"
            }
            return String(format: "%.0f km", ride?.totalOdometerKm ?? 0)
        }()

        return HStack(spacing: 14) {
            VStack(spacing: 6) {
                BatterySOCRing(
                    soc: snap.validSOCExact,
                    accent: accent,
                    isCharging: snap.currentAmps > 0.25 && !entry.isStale,
                    lineWidth: 8.5
                )
                .frame(width: 68, height: 68)

                Text(entry.isStale ? entry.freshness.badgeText : snap.friendlyStateText)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(entry.isStale ? .orange : accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background((entry.isStale ? Color.orange : accent).opacity(0.14), in: Capsule())

                Text("\(snap.timestamp, style: .relative)前")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 92)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Text(snap.displayTitle(prefs: entry.prefs))
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .lineLimit(1)
                    if entry.isPinnedBattery {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    Text(entry.freshness.badgeText)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.14), in: Capsule())
                    Spacer()
                    if let outTemp = ride?.outdoorTempC {
                        HStack(spacing: 2) {
                            Image(systemName: "sun.max.fill")
                                .font(.system(size: 9))
                            Text(String(format: "%.0f°C", outTemp))
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(.orange)
                    }
                    Button(intent: RefreshBatteryIntent()) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新电池小组件")
                }

                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow {
                        tintedPillCell(icon: "road.lanes", tint: accent, title: "续航 (\(pred.conservativeKm)~\(pred.ecoKm))", value: "约 \(pred.expectedKm) km")
                        tintedPillCell(icon: "bolt.fill", tint: .blue, title: "总压 / 剩余能量", value: String(format: "%.1fV·%.0fWh", snap.totalVoltage, snap.remainingEnergyWh))
                    }
                    GridRow {
                        tintedPillCell(icon: "thermometer.medium", tint: .orange, title: "电芯 / 室外", value: String(format: "%.0f° / %@", snap.cellTempC, ride?.outdoorTempC.map { String(format: "%.0f°C", $0) } ?? "--"))
                        tintedPillCell(icon: "checkmark.circle.fill", tint: pred.isCommuteSufficient ? WidgetVisual.emerald : .orange, title: fourthCellTitle, value: fourthCellValue)
                    }
                }
            }
        }
    }

    private func largeView(_ snap: BatterySnapshot, pred: RangePredictionResult, ride: RideWidgetSummary?) -> some View {
        let accent = WidgetVisual.accent(for: snap, prefs: entry.prefs, isStale: entry.isStale)
        let safeRatedAh = snap.effectiveRatedAh
        let cycleValueText = snap.cycleCount.map { "\($0) 次" } ?? "--"

        return VStack(alignment: .leading, spacing: 10) {
            mediumView(snap, pred: pred, ride: ride)

            Divider().opacity(0.5)

            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    tintedPillCell(icon: "battery.100", tint: accent, title: "剩余容量", value: String(format: "%.2f / %.0fAh", max(0, snap.remainingAh), safeRatedAh))
                    tintedPillCell(icon: "waveform.path.ecg", tint: .teal, title: "电芯压差", value: snap.cellDeltaMV.map { "\($0) mV" } ?? "--")
                    tintedPillCell(icon: "checkmark.shield.fill", tint: snap.hasHardwareFault ? .red : .green, title: "保护板状态", value: snap.hasHardwareFault ? "故障告警" : "健康正常")
                }
                GridRow {
                    tintedPillCell(icon: "gauge.with.dots.needle.50percent", tint: .indigo, title: "能耗基准", value: String(format: "%.1f Wh/km", pred.basisWhPerKm))
                    tintedPillCell(icon: "sparkles", tint: .cyan, title: "续航可信度", value: "\(pred.confidenceLevel.rawValue)可信度")
                    tintedPillCell(icon: "arrow.triangle.2.circlepath", tint: .purple, title: "BMS循环", value: cycleValueText)
                }
            }

            if let cells = snap.cellVoltages?.compactMap({ $0 }), !cells.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(snap.effectiveCellCount) 串锂电芯均衡谱")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if let minV = cells.min(), let maxV = cells.max() {
                            Text(String(format: "%.3fV ~ %.3fV", minV, maxV))
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(alignment: .bottom, spacing: 4) {
                        let minBase = (cells.min() ?? 3.20) - 0.015
                        let span = max((cells.max() ?? 3.35) - minBase, 0.03)
                        ForEach(Array(cells.enumerated()), id: \.offset) { idx, v in
                            let ratio = min(max((v - minBase) / span, 0.28), 1.0)
                            VStack(spacing: 2) {
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .fill(accent.opacity(entry.isStale ? 0.45 : 0.88))
                                    .frame(height: 22 * ratio)
                                Text("\(idx + 1)")
                                    .font(.system(size: 7, weight: .medium, design: .rounded))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .bottom)
                        }
                    }
                    .frame(height: 32, alignment: .bottom)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(snap.effectiveCellCount)串电芯均衡柱状图，压差 \(snap.cellDeltaMV ?? 0) 毫伏")
            }
            Spacer(minLength: 0)
        }
    }

    private func tintedPillCell(icon: String, tint: Color, title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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
        .description("支持多电池选择（长按编辑可锁定某块电池），展示电量、EWMA 续航区间与新鲜度。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryCircular,
            .accessoryRectangular
        ])
    }
}

// MARK: - 4. 离线推算版充电灵动岛与锁屏实时活动 (Live Activity)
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
