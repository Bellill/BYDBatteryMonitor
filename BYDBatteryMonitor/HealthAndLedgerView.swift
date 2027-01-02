import SwiftUI
import Charts

// MARK: - Tab 1: 健康与充电（分段：电池健康 | 充电账本 | 异常档案，按电池档案隔离）
struct HealthAndLedgerView: View {
    @Binding var subTab: Int
    let prefs: VehiclePreferences
    var onSelectAnomaly: (AnomalyEvent) -> Void
    @ObservedObject var pageSwipe: PageSwipeCoordinator = PageSwipeCoordinator()
    @State private var pendingDeleteRecord: ChargingRecord? = nil

    @ObservedObject private var ble = BYDBatteryBLEManager.shared
    @ObservedObject private var charging = ChargingAndCareManager.shared
    @ObservedObject private var intel = BatteryIntelligenceCenter.shared

    /// 当用户拥有 2 块以上电池时，账本与异常页默认仅显示当前激活电池，也可一键切为全部汇总
    @State private var showAllBatteriesInList: Bool = false

    private var currentDeviceId: String? {
        ble.latestSnapshot?.deviceId ?? ble.activeProfileId
    }

    private var activeBatteryTitle: String {
        ble.activeProfile?.displayName
            ?? ble.latestSnapshot?.displayTitle(prefs: prefs)
            ?? prefs.vehicleNickname
    }

    private var activeCareState: LiFePO4CareState {
        ble.activeProfile?.careState ?? charging.careState
    }

    private var scopedChargingRecords: [ChargingRecord] {
        (showAllBatteriesInList && ble.savedProfiles.count > 1)
            ? intel.chargingLedger
            : intel.chargingRecords(for: currentDeviceId)
    }

    private var scopedAnomalyEvents: [AnomalyEvent] {
        (showAllBatteriesInList && ble.savedProfiles.count > 1)
            ? intel.anomalyHistory
            : intel.anomalyEvents(for: currentDeviceId)
    }

    private var currentBatteryHealthSamples: [BatteryHealthSample] {
        intel.healthSamples(for: currentDeviceId)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                AnimatedCapsuleSegmentBar(
                    selection: $subTab,
                    items: [
                        CapsuleSegmentItem(id: 0, title: "电池健康"),
                        CapsuleSegmentItem(id: 1, title: "充电账本", badgeCount: scopedChargingRecords.count),
                        CapsuleSegmentItem(
                            id: 2,
                            title: "异常档案",
                            badgeCount: scopedAnomalyEvents.count,
                            statusDotColor: intel.activeAnomalies.isEmpty ? nil : .red
                        )
                    ]
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, ble.savedProfiles.count > 1 ? 6 : 10)

                if ble.savedProfiles.count > 1 {
                    multiBatteryScopeBar
                }

                Group {
                    switch subTab {
                    case 1:
                        chargingLedgerListView
                    case 2:
                        anomalyArchiveListView
                    default:
                        batteryHealthScrollView
                    }
                }
                .pageSwipeMotion(pageSwipe)
                .onChange(of: subTab) { _, _ in
                    pageSwipe.isListEditing = false
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("健康与充电管家")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // MARK: - 多电池档案快捷切换与范围过滤条
    private var multiBatteryScopeBar: some View {
        HStack {
            Menu {
                ForEach(ble.savedProfiles) { profile in
                    Button {
                        ble.switchViewingProfile(to: profile)
                    } label: {
                        Label(
                            "\(profile.displayName) (\(Int(profile.ratedAh))Ah)",
                            systemImage: profile.deviceId == currentDeviceId ? "checkmark.circle.fill" : "battery.100percent"
                        )
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.batteryblock.fill")
                        .font(.caption2)
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                    Text("当前档案：\(activeBatteryTitle)")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.primary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            if subTab != 0 {
                Button {
                    showAllBatteriesInList.toggle()
                } label: {
                    Text(showAllBatteriesInList ? "显示全部电池" : "仅看当前电池")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(showAllBatteriesInList ? ConsumerTheme.chargeStart : ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background((showAllBatteriesInList ? ConsumerTheme.chargeStart : ConsumerTheme.emeraldStart).opacity(0.13), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .background(Color(.systemGroupedBackground))
    }

    // MARK: - 分段 0：双轨电池健康透视页（严格绑定当前激活电池）
    private var batteryHealthScrollView: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 16) {
                let snap = ble.latestSnapshot
                fourDimensionHealthCard(snap: snap)
                dualTrackCapacityComparisonCard(snap: snap)
                lifepo4CareCard()
                cellDeltaTrendChartCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 40)
        }
    }

    private func fourDimensionHealthCard(snap: BatterySnapshot?) -> some View {
        let samples = currentBatteryHealthSamples
        let care = activeCareState
        let restingDelta = samples.first?.restingCellDeltaMV ?? snap?.cellDeltaMV
        let loadDelta = care.maxRecordedLoadDeltaMV ?? samples.compactMap(\.maxLoadCellDeltaMV).max()
        let uncalDays = care.daysSinceFullCharge()
        let ratedAh = snap?.ratedAh ?? ble.activeProfile?.ratedAh ?? 24.0

        let capStatus: (String, Color) = {
            if let devId = currentDeviceId,
               let est = intel.latestEstimatedFullCapacityAh(for: devId) {
                let ratio = est.capacityAh / max(ratedAh, 1.0)
                if ratio >= 0.90 { return ("优良 (≥90%)", ConsumerTheme.emeraldStart) }
                if ratio >= 0.80 { return ("正常衰减", .blue) }
                return ("明显衰减", .orange)
            }
            if let soh = snap?.sohPercent {
                return (soh >= 90 ? "BMS正常" : "建议关注", soh >= 90 ? ConsumerTheme.emeraldStart : .orange)
            }
            return ("待连接评估", .secondary)
        }()

        let restStatus: (String, Color) = {
            guard let d = restingDelta else { return ("待静置采样", .secondary) }
            if d <= 15 { return ("极佳 (\(d)mV)", ConsumerTheme.emeraldStart) }
            if d <= 35 { return ("良好 (\(d)mV)", .blue) }
            return ("偏大 (\(d)mV)", .orange)
        }()

        let loadStatus: (String, Color) = {
            guard let d = loadDelta else { return ("待骑行采样", .secondary) }
            if d <= 80 { return ("稳健 (\(d)mV)", ConsumerTheme.emeraldStart) }
            if d <= 150 { return ("正常 (\(d)mV)", .blue) }
            return ("弱芯预警 (\(d)mV)", .orange)
        }()

        let balanceStatus: (String, Color) = {
            guard let days = uncalDays else { return ("待记录满充", .secondary) }
            if days <= 20 { return ("已校准 (\(days)天前)", ConsumerTheme.emeraldStart) }
            return ("需满充 (\(days)天)", .orange)
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("\(activeBatteryTitle) · 四维透明健康体检", systemImage: "checkmark.shield.fill")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(ConsumerTheme.emeraldStart)
                    .lineLimit(1)
                Spacer()
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                healthDimensionPill(title: "容量保持状态", status: capStatus.0, color: capStatus.1)
                healthDimensionPill(title: "静置电芯一致性", status: restStatus.0, color: restStatus.1)
                healthDimensionPill(title: "带载放电稳定性", status: loadStatus.0, color: loadStatus.1)
                healthDimensionPill(title: "满充均衡校准", status: balanceStatus.0, color: balanceStatus.1)
            }
        }
        .padding(16)
        .consumerCard()
    }

    private func healthDimensionPill(title: String, status: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(status)
                    .font(.system(.caption, design: .rounded, weight: .bold))
                    .foregroundStyle(color == .secondary ? .secondary : .primary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func dualTrackCapacityComparisonCard(snap: BatterySnapshot?) -> some View {
        let estCapInfo = currentDeviceId.flatMap { intel.latestEstimatedFullCapacityAh(for: $0) }
        let ratedAh = snap?.ratedAh ?? ble.activeProfile?.ratedAh ?? 24.0
        let nominalV = snap?.nominalPlatformVoltage ?? Double(ble.activeProfile?.cellCount ?? 15) * 3.2
        let care = activeCareState

        return VStack(alignment: .leading, spacing: 12) {
            Text("容量与寿命双轨对照（严格区分原始读数与估算值）")
                .font(.system(.subheadline, design: .rounded, weight: .bold))

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("BMS 保护板原始值")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(.blue)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.12), in: Capsule())

                    dualTrackRow(label: "报告 SOH", value: snap?.sohPercent.map { String(format: "%.1f%%", $0) } ?? "未读取")
                    dualTrackRow(label: "循环次数", value: snap?.cycleCount.map { "\($0) 次" } ?? "需完整页同步")
                    dualTrackRow(label: "额定容量", value: String(format: "%.1f Ah (%.0fWh)", ratedAh, ratedAh * nominalV))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 8) {
                    Text("本电池算法估算值")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())

                    if let est = estCapInfo {
                        let pct = (est.capacityAh / max(ratedAh, 1.0)) * 100.0
                        dualTrackRow(label: "推算满电容量", value: String(format: "%.1f Ah (%.0f%%)", est.capacityAh, pct))
                        dualTrackRow(label: "有效深充样本", value: "\(est.sampleCount) 次 (跨度≥50%)")
                    } else {
                        dualTrackRow(label: "推算满电容量", value: "待深充采集")
                        Text("单次充电跨度 ≥50% 后自动反推，不编造数值")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }

                    if let whKm = care.ewmaWhPerKm {
                        dualTrackRow(label: "独立 EWMA 电耗", value: String(format: "%.1f Wh/km", whKm))
                    } else {
                        dualTrackRow(label: "独立 EWMA 电耗", value: "待带电骑行学习")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(16)
        .consumerCard()
    }

    private func dualTrackRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.caption, design: .rounded, weight: .bold))
                .monospacedDigit()
        }
    }

    private func lifepo4CareCard() -> some View {
        let care = activeCareState
        let days = care.daysSinceFullCharge()
        let needBalance = (days ?? 0) >= 20
        let statusTitle: String = {
            if let d = days {
                return d == 0 ? "本电池今日已完成满充均衡" : "本电池距上次满充均衡 \(d) 天"
            }
            return "本电池尚未记录满充校准日期"
        }()
        let subHint: String = {
            if needBalance {
                return "磷酸铁锂长期浅充易产生库仑计漂移（导致续航置信度下降），建议近期充满至跳灯一次以触发被动均衡。"
            }
            let loadText = care.maxRecordedLoadDeltaMV.map { "历史最大带载压差 \($0) mV" } ?? "骑行时保持蓝牙连接可捕捉动态带载压差"
            return "建议每 20 天左右满充一次校准 SOC · \(loadText)"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(statusTitle, systemImage: needBalance ? "battery.75percent" : "leaf.circle.fill")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(needBalance ? .orange : ConsumerTheme.emeraldStart)
                Spacer()
                Button("标记今日已满充") {
                    charging.markFullChargedToday(for: currentDeviceId)
                    ble.reloadProfiles()
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(ConsumerTheme.emeraldStart)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(ConsumerTheme.emeraldStart.opacity(0.12), in: Capsule())
                .buttonStyle(.plain)
            }
            Text(subHint)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .consumerCard()
    }

    private var cellDeltaTrendChartCard: some View {
        let samples = currentBatteryHealthSamples
        let chronological = Array(samples.prefix(30).reversed())

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本电池压差长期演变趋势")
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                Spacer()
                Text("已归档 \(samples.count) 天")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if chronological.count >= 2 {
                Chart {
                    ForEach(chronological) { item in
                        if let rest = item.restingCellDeltaMV {
                            LineMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", rest),
                                series: .value("类型", "静置压差")
                            )
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                            PointMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", rest)
                            )
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                        }
                        if let load = item.maxLoadCellDeltaMV {
                            LineMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", load),
                                series: .value("类型", "带载压差")
                            )
                            .foregroundStyle(.orange)
                            PointMark(
                                x: .value("日期", item.dayKey),
                                y: .value("压差(mV)", load)
                            )
                            .foregroundStyle(.orange)
                        }
                    }
                }
                .frame(height: 170)

                HStack(spacing: 16) {
                    Label("绿线：静置最小压差 (mV)", systemImage: "circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                    Label("橙线：骑行带载最大压差 (mV)", systemImage: "circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("该电池累计 2 天以上连接记录后解锁压差趋势图")
                        .font(.caption.bold())
                    Text("每块电池独立建档按天采样，不同电池之间的压差与容量数据互不混杂。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
        }
        .padding(16)
        .consumerCard()
    }

    // MARK: - 分段 1：在线 + 离线双模充电历史账本
    private var chargingLedgerListView: some View {
        let records = scopedChargingRecords
        let totalKwh = records.reduce(0.0) { $0 + ($1.estimatedChargedWh / 1000.0) }
        let estCost = totalKwh * prefs.electricityPricePerKwh

        return List {
            if let session = charging.activeSession,
               (showAllBatteriesInList || session.deviceId == nil || session.deviceId == currentDeviceId) {
                Section {
                    ChargingCountdownCard(session: session)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            Section {
                HStack {
                    ledgerSummaryStat(title: "充电次数", value: "\(records.count) 次")
                    Divider().frame(height: 28)
                    ledgerSummaryStat(title: "累计补能估算", value: String(format: "%.2f 度", totalKwh))
                    Divider().frame(height: 28)
                    ledgerSummaryStat(title: "估算电费", value: String(format: "¥%.1f", estCost))
                }
                .padding(16)
                .consumerCard()
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                if records.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bolt.batteryblock")
                            .font(.system(size: 40))
                            .foregroundStyle(ConsumerTheme.chargeStart.opacity(0.8))
                        Text("当前筛选范围暂无充电账本")
                            .font(.subheadline.bold())
                        Text("每块电池均维护独立的离车容量锚点——即使交替使用多块电池隔夜充电，重连时也会精准记入对应电池账本。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(22)
                    .consumerCard()
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(records) { rec in
                        chargingRecordRow(rec)
                            .contextMenu {
                                Button(role: .destructive) {
                                    pendingDeleteRecord = rec
                                } label: {
                                    Label("删除此条补能记录", systemImage: "trash")
                                }
                            }
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    .onDelete { idxSet in
                        for i in idxSet {
                            intel.deleteChargingRecord(records[i])
                        }
                    }
                }
            } header: {
                HStack {
                    Text(showAllBatteriesInList && ble.savedProfiles.count > 1 ? "全部电池补能明细" : "\(activeBatteryTitle) · 补能明细")
                        .font(.system(.subheadline, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if let amp = activeCareState.typicalChargerAmps {
                        Text(String(format: "常用约 %.1fA", amp))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if !records.isEmpty {
                        Button(pageSwipe.isListEditing ? "完成" : "管理") {
                            withAnimation(.snappy) { pageSwipe.isListEditing.toggle() }
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(pageSwipe.isListEditing ? .red : ConsumerTheme.chargeStart)
                        .padding(.leading, 6)
                    }
                }
                .textCase(nil)
            }
        }
        .environment(\.editMode, .constant(pageSwipe.isListEditing ? .active : .inactive))
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .confirmationDialog("删除这条充电记录？", isPresented: Binding(get: { pendingDeleteRecord != nil }, set: { if !$0 { pendingDeleteRecord = nil } }), titleVisibility: .visible) {
            Button("确认删除", role: .destructive) {
                if let target = pendingDeleteRecord { intel.deleteChargingRecord(target) }
                pendingDeleteRecord = nil
            }
            Button("取消", role: .cancel) { pendingDeleteRecord = nil }
        }
    }

    private func ledgerSummaryStat(title: String, value: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.headline, design: .rounded, weight: .bold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }

    private func chargingRecordRow(_ rec: ChargingRecord) -> some View {
        let isLive = (rec.source == .liveBLE)
        let badgeColor: Color = isLive ? ConsumerTheme.chargeStart : .teal
        let kwh = rec.estimatedChargedWh / 1000.0
        let battLabel = BatteryProfileStore.profile(for: rec.deviceId)?.displayName ?? rec.deviceName

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(rec.source.label)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.14), in: Capsule())

                if ble.savedProfiles.count > 1 {
                    Text(battLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.primary.opacity(0.05), in: Capsule())
                        .lineLimit(1)
                }

                if rec.isFullBalanced {
                    Text("满充均衡")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(ConsumerTheme.emeraldStart)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(ConsumerTheme.emeraldStart.opacity(0.14), in: Capsule())
                }

                Spacer()

                Text(rec.endTime.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .lastTextBaseline) {
                Text(String(format: "%.0f%% → %.0f%%", rec.startSOC, rec.endSOC))
                    .font(.system(.title3, design: .rounded, weight: .heavy))
                    .monospacedDigit()

                Spacer()

                Text(String(format: "+%.2f Ah (约 %.2f 度)", rec.chargedAh, kwh))
                    .font(.system(.subheadline, design: .rounded, weight: .bold))
                    .foregroundStyle(ConsumerTheme.chargeStart)
            }

            HStack {
                Text(String(format: "电压 %.2fV → %.2fV", rec.startVoltage, rec.endVoltage))
                Spacer()
                if let peakW = rec.peakChargingWatts {
                    Text(String(format: "峰值 %.0fW", peakW))
                } else {
                    Text("离车期间完成补能")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .consumerCard()
    }

    // MARK: - 分段 2：五要素电池异常黑匣子档案
    private var anomalyArchiveListView: some View {
        let events = scopedAnomalyEvents
        let scopeDevId: String? = (showAllBatteriesInList && ble.savedProfiles.count > 1) ? nil : currentDeviceId

        return List {
            Section {
                if events.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 42))
                            .foregroundStyle(ConsumerTheme.emeraldStart)
                        Text("电池运行记录健康，无异常告警")
                            .font(.subheadline.bold())
                        Text("系统会在连接期间实时巡检 BMS 故障寄存器、零下充电、高低温、单串欠压/过压及动态带载压差，一旦触发将在此留存五要素诊断档案。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                    .consumerCard()
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(events) { event in
                        Button {
                            onSelectAnomaly(event)
                        } label: {
                            anomalyHistoryCard(event)
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
            } header: {
                HStack {
                    Text("历史异常诊断黑匣子（点击查看五要素详情）")
                        .font(.system(.caption, design: .rounded, weight: .bold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if events.contains(where: \.isAcknowledged) {
                        Button("清理已读") {
                            intel.clearAcknowledgedAnomalies(for: scopeDevId)
                        }
                        .font(.caption.bold())
                    }
                }
                .textCase(nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func anomalyHistoryCard(_ event: AnomalyEvent) -> some View {
        let color = ConsumerTheme.severityColor(event.severity)
        let battLabel = BatteryProfileStore.profile(for: event.deviceId)?.displayName ?? event.deviceName

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(event.severity.label)
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(color, in: Capsule())

                if ble.savedProfiles.count > 1 {
                    Text(battLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let hex = event.rawFaultHex {
                    Text("0x\(hex)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }

                Spacer()

                if event.isAcknowledged {
                    Text("已读")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Text(event.timestamp.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(event.whatHappened)
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .foregroundStyle(.primary)

            Text("异常参数：\(event.triggerParameter)")
                .font(.caption)
                .foregroundStyle(color)

            Text("建议行动：\(event.recommendedAction)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(14)
        .consumerCard()
    }
}
