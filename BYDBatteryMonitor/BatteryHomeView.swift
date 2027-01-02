import SwiftUI

// MARK: - 1. Tab 0: 电池总览（默认首页 —— 支持顶栏多电池快捷切换）
struct BatteryHomeView: View {
    @Binding var prefs: VehiclePreferences
    var onOpenScanner: () -> Void
    var onJumpToChargingLedger: () -> Void
    var onSelectAnomaly: (AnomalyEvent) -> Void
    @ObservedObject var pageSwipe: PageSwipeCoordinator = PageSwipeCoordinator()

    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var ride = RidingManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared
    @ObservedObject private var intel = BatteryIntelligenceCenter.shared

    @State private var showAllCellsDetail = false

    private var activeEffectivePrefs: VehiclePreferences {
        ble.activeProfile?.effectivePreferences(base: prefs) ?? prefs
    }

    private var isActiveSnapshotLiveConnected: Bool {
        guard ble.isConnected, let snap = ble.latestSnapshot else { return false }
        return ble.boundDeviceUUIDString == nil || snap.deviceId == ble.boundDeviceUUIDString
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    homeTopBar

                    if let offlineRecord = intel.recentOfflineChargeNotice {
                        offlineChargeRecognizedBanner(offlineRecord)
                    }

                    if let topAlert = intel.activeAnomalies.first {
                        activeAnomalyBanner(topAlert, totalCount: intel.activeAnomalies.count)
                    }

                    if let snap = ble.latestSnapshot {
                        let refSpeed = ride.lifetimeStats.lastAvgSpeedKmh > 5 ? ride.lifetimeStats.lastAvgSpeedKmh : 22.0
                        let activeCare = ble.activeProfile?.careState ?? charging.careState
                        let prediction = RangePredictionEngine.predict(
                            snapshot: snap,
                            prefs: activeEffectivePrefs,
                            care: activeCare,
                            referenceAvgSpeedKmh: refSpeed
                        )

                        batteryHeroDecisionCard(snap: snap, prediction: prediction)

                        if let session = charging.activeSession,
                           (session.deviceId == nil || session.deviceId == snap.deviceId) {
                            ChargingCountdownCard(session: session)
                        }

                        coreElectricalVitalsGrid(snap: snap, prediction: prediction)
                        cellEqualizerCard(snap)
                    } else {
                        friendlyEmptyBatteryCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .pageSwipeMotion(pageSwipe)
            }
            .refreshable {
                ble.manualRefreshNow()
                ride.requestLocationAndRefreshWeather()
                try? await Task.sleep(nanoseconds: 450_000_000)
            }
            .background(Color(.systemGroupedBackground))
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    // MARK: - 顶栏（单电池一键重连 / 多电池弹出档案切换菜单）
    private var homeTopBar: some View {
        let currentTitle = ble.activeProfile?.displayName
            ?? ble.latestSnapshot?.displayTitle(prefs: prefs)
            ?? prefs.vehicleNickname

        return HStack(spacing: 10) {
            if ble.savedProfiles.count > 1 {
                Menu {
                    Section("切换已保存的电池档案 (\(ble.savedProfiles.count))") {
                        ForEach(ble.savedProfiles) { profile in
                            let cachedSOC = SharedSnapshotStore.load(for: profile.deviceId)?.validSOCExact
                            let socLabel = cachedSOC.map { String(format: "%.0f%%", $0) } ?? "--"
                            let safeAh = Int((profile.validRatedAh ?? 24.0).rounded())
                            let isCurrent = (profile.deviceId == (ble.latestSnapshot?.deviceId ?? ble.activeProfileId))

                            Button {
                                ble.switchViewingProfile(to: profile)
                            } label: {
                                Label(
                                    "\(profile.displayName)（\(socLabel) · \(safeAh)Ah）",
                                    systemImage: isCurrent ? "checkmark.circle.fill" : "battery.100percent"
                                )
                            }
                        }
                    }

                    Divider()

                    Button {
                        ble.manualRefreshNow()
                    } label: {
                        Label(ble.isConnected ? "立即刷新当前电池" : "尝试蓝牙重连当前电池", systemImage: "arrow.clockwise")
                    }

                    Button {
                        onOpenScanner()
                    } label: {
                        Label("搜索并添加新电池...", systemImage: "plus.magnifyingglass")
                    }
                } label: {
                    topBarTitleLabel(title: currentTitle, showMultiBadge: true)
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    if ble.boundDeviceUUIDString == nil || ble.isConnected {
                        onOpenScanner()
                    } else {
                        ble.manualRefreshNow()
                    }
                } label: {
                    topBarTitleLabel(title: currentTitle, showMultiBadge: false)
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            Button {
                ride.requestLocationAndRefreshWeather()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: ride.weatherSymbol)
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                    if let temp = ride.outdoorTempC {
                        Text(String(format: "%.1f°C · %@", temp, ride.weatherText))
                            .font(.system(.caption, design: .rounded, weight: .semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text(ride.weatherText == "--" ? "获取天气" : ride.weatherText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().stroke(Color.primary.opacity(0.05), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("室外天气 \(ride.outdoorTempC.map { String(format: "%.1f度", $0) } ?? "未同步")，点击刷新")

            Button {
                onOpenScanner()
            } label: {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ConsumerTheme.emeraldStart)
                    .frame(width: 34, height: 34)
                    .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    .overlay(Circle().stroke(Color.primary.opacity(0.05), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("搜索附近蓝牙电池")
        }
        .padding(.top, 4)
    }

    private func topBarTitleLabel(title: String, showMultiBadge: Bool) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill((isActiveSnapshotLiveConnected ? Color.green : Color.orange).opacity(0.20))
                    .frame(width: 22, height: 22)
                Circle()
                    .fill(isActiveSnapshotLiveConnected ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.system(.headline, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if showMultiBadge {
                        HStack(spacing: 2) {
                            Text("\(ble.savedProfiles.count)电")
                                .font(.system(size: 9, weight: .heavy, design: .rounded))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .heavy))
                        }
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ConsumerTheme.emeraldStart.opacity(0.14), in: Capsule())
                    }
                }
                HStack(spacing: 4) {
                    if isActiveSnapshotLiveConnected {
                        Text("蓝牙在线")
                        if let rssi = ble.currentRSSI {
                            Text("(\(rssi)dBm)")
                        }
                    } else if showMultiBadge {
                        Text("点此切换电池档案或重连")
                    } else {
                        Text(ble.boundDeviceUUIDString == nil ? "点此搜索并绑定电池" : "未在车旁 · 点此重连")
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - 离线补能与异常置顶横幅
    private func offlineChargeRecognizedBanner(_ rec: ChargingRecord) -> some View {
        let battTitle = BatteryProfileStore.profile(for: rec.deviceId)?.displayName ?? rec.deviceName
        return HStack(spacing: 10) {
            Image(systemName: "bolt.badge.checkmark.fill")
                .font(.title3)
                .foregroundStyle(ConsumerTheme.chargeStart)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "%@ 识别到离车充电 +%.1f Ah（约 %.2f 度）", battTitle, rec.chargedAh, rec.estimatedChargedWh / 1000.0))
                    .font(.system(.caption, design: .rounded, weight: .bold))
                Text(String(format: "电量由 %.0f%% 补至 %.0f%% · 已归档至独立充电账本", rec.startSOC, rec.endSOC))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("查看") {
                intel.clearRecentOfflineChargeNotice()
                onJumpToChargingLedger()
            }
            .font(.caption.bold())
            .buttonStyle(.borderedProminent)
            .tint(ConsumerTheme.chargeStart)

            Button {
                intel.clearRecentOfflineChargeNotice()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭充电提醒横幅")
        }
        .padding(13)
        .consumerCard()
    }

    private func activeAnomalyBanner(_ top: AnomalyEvent, totalCount: Int) -> some View {
        let color = ConsumerTheme.severityColor(top.severity)
        return Button {
            onSelectAnomaly(top)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.20))
                        .frame(width: 38, height: 38)
                    Image(systemName: top.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(top.severity.label)
                            .font(.system(size: 10, weight: .heavy))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.22), in: Capsule())
                        if totalCount > 1 {
                            Text("共 \(totalCount) 项异常")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.white)

                    Text(top.whatHappened)
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.leading)

                    Text("\(top.triggerParameter) · 点击查看原因与安全处理建议")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(14)
            .background(
                LinearGradient(
                    colors: [color, color.opacity(0.82)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 首屏核心决策主卡（SOC 未知时诚实展示 --.-% 而非伪造 0.0%）
    private func batteryHeroDecisionCard(snap: BatterySnapshot, prediction: RangePredictionResult) -> some View {
        let effPrefs = activeEffectivePrefs
        return TimelineView(.periodic(from: .now, by: 30.0)) { context in
            let now = context.date
            let freshness = snap.freshness(isConnected: isActiveSnapshotLiveConnected, now: now)
            let validSOC = snap.validSOCExact
            let barRatio: Double = {
                if let s = validSOC {
                    return s > 0 ? min(max(s / 100.0, 0.04), 1.0) : 0.0
                }
                return min(max(snap.remainingAh / snap.effectiveRatedAh, 0.0), 1.0)
            }()

            ZStack(alignment: .topTrailing) {
                Circle()
                    .fill(Color.white.opacity(0.10))
                    .frame(width: 180, height: 180)
                    .offset(x: 55, y: -65)

                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(freshness == .live ? Color.green : (freshness.isStaleForDisplay ? Color.yellow : Color.white))
                                .frame(width: 7, height: 7)
                            Text(freshness.badgeText)
                                .font(.system(size: 11, weight: .heavy))
                            Text("·")
                            if freshness == .live {
                                Text("3秒实时同步")
                                    .font(.system(size: 11, weight: .medium))
                            } else {
                                Text("\(snap.timestamp, style: .relative)前 (\(snap.timestamp.formatted(date: .omitted, time: .shortened)))")
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(freshness.isStaleForDisplay ? 0.26 : 0.16), in: Capsule())

                        Spacer()

                        Button {
                            ble.manualRefreshNow()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .bold))
                                Text(isActiveSnapshotLiveConnected ? "刷新" : "重连")
                                    .font(.system(size: 12, weight: .bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.22), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(alignment: .lastTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snap.friendlyStateText)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                Text(validSOC.map { String(format: "%.1f", $0) } ?? "--.-")
                                    .font(.system(size: 54, weight: .heavy, design: .rounded))
                                    .monospacedDigit()
                                    .minimumScaleFactor(0.7)
                                    .lineLimit(1)
                                    .foregroundStyle(.white)
                                Text("%")
                                    .font(.title2.bold())
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 4) {
                            HStack(spacing: 4) {
                                Text("可信度:\(prediction.confidenceLevel.rawValue)")
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(Color.white.opacity(0.20), in: Capsule())
                                Text("约可骑 \(prediction.estimatedRideMinutes) 分钟")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.86))
                            }
                            .foregroundStyle(.white)

                            HStack(alignment: .firstTextBaseline, spacing: 3) {
                                Text("预计")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                Text("\(prediction.expectedKm)")
                                    .font(.system(size: 36, weight: .heavy, design: .rounded))
                                    .monospacedDigit()
                                    .minimumScaleFactor(0.75)
                                    .lineLimit(1)
                                    .foregroundStyle(.white)
                                Text("km")
                                    .font(.headline)
                                    .foregroundStyle(.white.opacity(0.88))
                            }

                            Text("区间 \(prediction.conservativeKm) ~ \(prediction.ecoKm) km（保守~省电）")
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.black.opacity(0.20))
                            if barRatio > 0 {
                                Capsule()
                                    .fill(Color.white)
                                    .frame(width: geo.size.width * barRatio)
                            }
                        }
                    }
                    .frame(height: 9)

                    VStack(alignment: .leading, spacing: 6) {
                        if prediction.commuteDistanceKm >= 1.0 {
                            HStack(spacing: 6) {
                                Image(systemName: prediction.isCommuteSufficient ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.caption.bold())
                                    .foregroundStyle(prediction.isCommuteSufficient ? .white : .yellow)
                                Text(prediction.commuteSummaryText)
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                Spacer()
                            }
                        }

                        HStack {
                            Text(prediction.confidenceReason)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                            Spacer()
                            if freshness == .expiredCache {
                                Text("缓存超24h，留意静置损耗")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.yellow)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.16), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
                .padding(20)
            }
            .background(ConsumerTheme.heroGradient(for: snap, prefs: effPrefs))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .shadow(color: ConsumerTheme.accentColor(for: snap, prefs: effPrefs).opacity(0.24), radius: 14, x: 0, y: 7)
        }
    }

    // MARK: - 2x2 核心电学磁贴与 15 串均衡谱
    private func coreElectricalVitalsGrid(snap: BatterySnapshot, prediction: RangePredictionResult) -> some View {
        let avgCellV = snap.totalVoltage / Double(max(1, snap.effectiveCellCount))
        let powerTitle = snap.currentAmps > 0.25 ? "充电功率 / 电流" : (snap.currentAmps < -0.25 ? "放电功率 / 电流" : "实时功率 / 电流")
        let powerSub: String = {
            if abs(snap.currentAmps) <= 0.25 {
                return String(format: "静置待机 (%+.2f A)", snap.currentAmps)
            }
            return String(format: "%+.2f A · 倍率 %.2fC", snap.currentAmps, snap.currentCRate)
        }()
        let outTempStr = ride.outdoorTempC.map { String(format: "%.1f°C", $0) } ?? "--"
        let safeRatedAh = snap.effectiveRatedAh

        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            IconMetricCard(
                icon: "bolt.circle.fill",
                tint: .blue,
                title: "电池总压",
                value: String(format: "%.2f V", snap.totalVoltage),
                subtitle: String(format: "%d串均压 %.3f V (原始)", snap.effectiveCellCount, avgCellV)
            )
            IconMetricCard(
                icon: "gauge.with.dots.needle.67percent",
                tint: snap.currentAmps < -0.25 ? .orange : ConsumerTheme.chargeStart,
                title: powerTitle,
                value: String(format: "%.0f W", snap.powerWatts),
                subtitle: powerSub
            )
            IconMetricCard(
                icon: "battery.75percent",
                tint: ConsumerTheme.emeraldStart,
                title: "剩余能量 / 容量",
                value: String(format: "%.0f Wh", snap.remainingEnergyWh),
                subtitle: String(format: "%.2f / %.0f Ah · 均耗 %.1fWh/km", max(0, snap.remainingAh), safeRatedAh, prediction.basisWhPerKm)
            )
            IconMetricCard(
                icon: "thermometer.medium",
                tint: .orange,
                title: "电芯 / 室外温度",
                value: String(format: "%.1f° / %@", snap.cellTempC, outTempStr),
                subtitle: String(format: "主板 MOS %.1f°C · 温度系数 %.0f%%", snap.mosTempC, prediction.tempFactor * 100.0)
            )
        }
    }

    private func cellEqualizerCard(_ snap: BatterySnapshot) -> some View {
        let validCells = snap.cellVoltages?.compactMap { $0 } ?? []
        let count = snap.effectiveCellCount

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("电芯一致性透视（\(count) 串磷酸铁锂）")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                    if let minV = snap.minCellVoltage, let maxV = snap.maxCellVoltage, let delta = snap.cellDeltaMV {
                        Text(String(format: "最低 %.3fV ~ 最高 %.3fV · 压差 %d mV", minV, maxV, delta))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    } else if let delta = snap.cellDeltaMV {
                        Text("单串最大压差 \(delta) mV")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !validCells.isEmpty {
                    Button {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.82)) {
                            showAllCellsDetail.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(showAllCellsDetail ? "收起毫伏" : "\(count)串明细")
                                .font(.system(size: 11, weight: .semibold))
                            Image(systemName: showAllCellsDetail ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if !validCells.isEmpty {
                let minV = validCells.min() ?? 3.20
                let maxV = validCells.max() ?? 3.35
                let minBase = minV - 0.015
                let span = max(maxV - minBase, 0.03)

                HStack(alignment: .bottom, spacing: 5) {
                    ForEach(Array(validCells.enumerated()), id: \.offset) { idx, v in
                        let ratio = min(max((v - minBase) / span, 0.28), 1.0)
                        let isWeakMin = (maxV - minV >= 0.030) && abs(v - minV) < 0.0005
                        let isPeakMax = (maxV - minV >= 0.005) && abs(v - maxV) < 0.0005
                        let barColors: [Color] = isWeakMin
                            ? [.orange, .red]
                            : (isPeakMax ? [.cyan, ConsumerTheme.emeraldStart] : [ConsumerTheme.emeraldStart, ConsumerTheme.emeraldEnd])

                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(LinearGradient(colors: barColors, startPoint: .top, endPoint: .bottom))
                                .frame(height: 46 * ratio)
                            Text("\(idx + 1)")
                                .font(.system(size: 9, weight: isWeakMin ? .heavy : .medium, design: .rounded))
                                .foregroundStyle(isWeakMin ? .red : .secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .bottom)
                    }
                }
                .frame(height: 64, alignment: .bottom)
                .padding(.horizontal, 6)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    String(format: "%d串电芯电压均衡柱状图，最低 %.3f 伏，最高 %.3f 伏，压差 %d 毫伏",
                           count, minV, maxV, snap.cellDeltaMV ?? 0)
                )

                if showAllCellsDetail, let cells = snap.cellVoltages {
                    Divider()
                    VStack(spacing: 8) {
                        ForEach(Array(cells.enumerated()), id: \.offset) { idx, voltage in
                            let isUnder = (voltage ?? 3.2) < 2.85
                            HStack(spacing: 10) {
                                Text(String(format: "第 %02d 串", idx + 1))
                                    .font(.system(size: 12, weight: .medium, design: .rounded))
                                    .foregroundStyle(isUnder ? .red : .secondary)
                                    .frame(width: 54, alignment: .leading)

                                GeometryReader { geo in
                                    let v = voltage ?? 0
                                    let ratio = voltage != nil ? min(max((v - 2.75) / (3.65 - 2.75), 0.06), 1.0) : 0.0
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.primary.opacity(0.07))
                                        if ratio > 0 {
                                            Capsule()
                                                .fill(isUnder ? Color.red : ConsumerTheme.emeraldStart.opacity(0.85))
                                                .frame(width: geo.size.width * ratio)
                                        }
                                    }
                                }
                                .frame(height: 8)

                                Text(voltage.map { String(format: "%.3f V", $0) } ?? "--")
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isUnder ? .red : .primary)
                                    .frame(width: 58, alignment: .trailing)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.top, 2)
                }
            } else {
                Text("靠近电动车完成一次 124B 完整同步后，将在此展示各串电芯一致性柱状图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .consumerCard()
    }

    private var friendlyEmptyBatteryCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "antenna.radiowaves.left.and.right.circle.fill")
                .font(.system(size: 48))
                .foregroundStyle(ConsumerTheme.emeraldStart)
            Text("欢迎使用智能电池管家")
                .font(.system(.title3, design: .rounded, weight: .bold))
            Text("请先在微信后台彻底划掉可能抢占单路蓝牙的原厂小程序，走到电动车 1~2 米内点击下方按钮搜索并绑定您的电池（支持绑定多块电池独立管理）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            Button {
                onOpenScanner()
            } label: {
                Label("搜索并绑定蓝牙电池", systemImage: "magnifyingglass")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
            }
            .buttonStyle(.borderedProminent)
            .tint(ConsumerTheme.emeraldStart)
        }
        .frame(maxWidth: .infinity)
        .padding(26)
        .consumerCard()
    }
}

// MARK: - 2. 可搜索多车型蓝牙设备选择面板
struct BatteryScannerSheet: View {
    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @State private var searchText: String = ""
    @State private var filterRecommendedOnly: Bool = true
    @Environment(\.dismiss) private var dismiss

    private var filteredDevices: [DiscoveredBLEBattery] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let savedIDs = Set(ble.savedProfiles.map(\.deviceId))
        return ble.discoveredDevices.filter { item in
            let isKnown = (item.id.uuidString == ble.boundDeviceUUIDString) || savedIDs.contains(item.id.uuidString)
            if filterRecommendedOnly && !item.isLikelyCompatibleBMS && !isKnown {
                return false
            }
            guard !keyword.isEmpty else { return true }
            return item.name.lowercased().contains(keyword)
                || (item.batterySN?.lowercased().contains(keyword) ?? false)
                || item.shortUUID.lowercased().contains(keyword)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("设备筛选", selection: $filterRecommendedOnly) {
                        Text("推荐 BMS 电池").tag(true)
                        Text("附近全部蓝牙 (\(ble.discoveredDevices.count))").tag(false)
                    }
                    .pickerStyle(.segmented)

                    if let compatErr = ble.lastCompatibilityError {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(compatErr)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        HStack(spacing: 8) {
                            if ble.isScanningList {
                                ProgressView().controlSize(.small)
                            } else {
                                Circle()
                                    .fill(ble.isConnected ? Color.green : Color.secondary)
                                    .frame(width: 8, height: 8)
                            }
                            Text(ble.isScanningList ? "正在搜索附近蓝牙广播，请靠近电池 1~2 米..." : ble.connectionStatusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section {
                    if filteredDevices.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text(ble.isScanningList ? "正在检索附近的电池信号..." : "未找到匹配的蓝牙设备")
                                .font(.subheadline.bold())
                            Text("请确认微信后台已彻底关闭占用蓝牙的电池小程序。若您的车型使用自定义名称，可切换查看全部蓝牙设备。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)

                            if filterRecommendedOnly && !ble.discoveredDevices.isEmpty {
                                Button("查看附近全部 \(ble.discoveredDevices.count) 个蓝牙设备") {
                                    filterRecommendedOnly = false
                                }
                                .font(.caption.bold())
                                .buttonStyle(.borderedProminent)
                                .tint(ConsumerTheme.emeraldStart)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 18)
                    } else {
                        ForEach(filteredDevices) { item in
                            Button {
                                ble.selectAndConnect(item)
                            } label: {
                                deviceRow(item)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text(filterRecommendedOnly ? "识别到的疑似锂电 BMS 设备" : "周围全部可连接蓝牙外设")
                } footer: {
                    Text("连接新电池后会自动为其创建独立档案，不会覆盖您原有电池的能耗模型与健康记录。")
                }
            }
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "搜索蓝牙名称、电池SN尾号或UUID"
            )
            .navigationTitle("搜索并选择电池")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        ble.stopInteractiveDeviceScan()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ble.isScanningList ? "停止" : "重新扫描") {
                        if ble.isScanningList {
                            ble.stopInteractiveDeviceScan()
                        } else {
                            ble.startInteractiveDeviceScan()
                        }
                    }
                }
            }
            .onAppear { ble.startInteractiveDeviceScan() }
            .onDisappear { ble.stopInteractiveDeviceScan() }
            .onChange(of: ble.latestSnapshot?.timestamp) { _, newValue in
                if newValue != nil && ble.isConnected {
                    dismiss()
                }
            }
        }
    }

    private func deviceRow(_ item: DiscoveredBLEBattery) -> some View {
        let isBound = (item.id.uuidString == ble.boundDeviceUUIDString)
        let isSavedProfile = ble.savedProfiles.contains { $0.deviceId == item.id.uuidString }
        let signalColor: Color = item.rssi >= -68 ? ConsumerTheme.emeraldStart : (item.rssi >= -82 ? .orange : .secondary)

        return HStack(spacing: 12) {
            VStack(spacing: 2) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(signalColor)
                Text("\(item.rssi)dBm")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 48)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)

                    if isBound {
                        Text(ble.isConnected ? "当前已连接" : "当前绑定")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ConsumerTheme.chargeStart, in: Capsule())
                    } else if isSavedProfile {
                        Text("已存档案")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.teal.opacity(0.14), in: Capsule())
                    } else if item.isLikelyCompatibleBMS {
                        Text("推荐 BMS")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(ConsumerTheme.emeraldStart.opacity(0.14), in: Capsule())
                    }
                }

                if let sn = item.batterySN {
                    Text("SN: \(sn)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text("识别码: \(item.shortUUID)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            Image(systemName: isBound && ble.isConnected ? "checkmark.circle.fill" : "chevron.right")
                .font(.subheadline)
                .foregroundStyle(isBound && ble.isConnected ? ConsumerTheme.emeraldStart : .secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
