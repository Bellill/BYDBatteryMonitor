import XCTest
@testable import BYDBatteryMonitor

@MainActor
final class FinalReleaseAuditTests: XCTestCase {
    func testCleanPolylineDistanceRejectsPreRideTeleportAndPreservesTrue1Km() {
        let t0 = Date(timeIntervalSince1970: 1_798_854_819)
        var track = [TrackPoint(lat: 30.1683, lon: 120.1950, alt: 10, speedKmh: 0, timestamp: t0.addingTimeInterval(-120))]
        for s in 0...9 {
            track.append(TrackPoint(lat: 30.1850 + Double(s) * 0.001, lon: 120.1950, alt: 10, speedKmh: 26, timestamp: t0.addingTimeInterval(Double(s * 16))))
        }
        XCTAssertEqual(RidingManager.computeCleanPolylineDistanceKm(points: track), 1.001, accuracy: 0.03)
    }

    func testRepairAnomalousRideSummaryRestoresValidAvgBelowMaxSpeed() {
        let mgr = RidingManager.shared
        let orig = mgr.rideSummaries
        defer { mgr.rideSummaries = orig }
        let id = UUID(), t0 = Date(timeIntervalSince1970: 1_798_854_819)
        let pts = (0...9).map { TrackPoint(lat: 30.1850 + Double($0) * 0.001, lon: 120.1950, alt: 10, speedKmh: 26, timestamp: t0.addingTimeInterval(Double($0 * 16))) }
        mgr.saveTrackPoints(pts, for: id)
        mgr.rideSummaries = [RideSummary(id: id, startTime: t0, endTime: t0.addingTimeInterval(161), distanceKm: 2.86, elapsedSeconds: 161, movingSeconds: 147, maxSpeedKmh: 30.8, avgSpeedKmh: 70.0, climbMeters: 0, outdoorTempC: 4.6, startSOC: 33, endSOC: 31, consumedAh: 0.48)]
        mgr.repairAnomalousRideSummariesIfNeeded()
        let fixed = mgr.rideSummaries.first { $0.id == id }
        XCTAssertEqual(fixed?.distanceKm ?? 0, 1.001, accuracy: 0.03)
        XCTAssertLessThanOrEqual(fixed?.avgSpeedKmh ?? 99, fixed?.maxSpeedKmh ?? 0)
    }

    func testResetTestAlertsNeverOverwritesRealHardwareBatteryTelemetry() {
        let realId = UUID().uuidString
        let snap = BatterySnapshot(deviceId: realId, deviceName: "RealBYD", batterySN: "R017739B24G9YA304499", socExact: 31.4, socPercent: 31, sohPercent: 98.5, totalVoltage: 48.15, currentAmps: 0, remainingAh: 7.54, ratedAh: 24, cellTempC: 4.6, mosTempC: 6.2, maxCellVoltage: 3.255, minCellVoltage: 3.170, hasHardwareFault: false, cycleCount: 42, cellCount: 15, cellVoltages: Array(repeating: 3.21, count: 15), rawFaultHex: nil, timestamp: Date())
        SharedSnapshotStore.save(snap, makeActive: false, forceReloadWidget: false)
        defer { SharedSnapshotStore.removeSnapshot(for: realId) }
        BYDBatteryBLEManager.shared.resetTestAlertsAndRestoreHealthy()
        XCTAssertEqual(SharedSnapshotStore.load(for: realId)?.socExact ?? 0, 31.4, accuracy: 0.01)
    }

    func testAppBundleContainsValidPrivacyManifestWithRequiredReasonAPIs() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: try Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        let reasons = Set(((plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]]) ?? []).flatMap { ($0["NSPrivacyAccessedAPITypeReasons"] as? [String]) ?? [] })
        XCTAssertTrue(reasons.isSuperset(of: ["CA92.1", "1C8F.1", "C617.1"]))
    }

    func testScenePhaseLifecycleTransitionsUpdateForegroundFlagCleanly() {
        BYDBatteryBLEManager.shared.handleScenePhase(isActive: false, isRiding: false)
        XCTAssertFalse(BYDBatteryBLEManager.shared.isForegroundActive)
        BYDBatteryBLEManager.shared.handleScenePhase(isActive: true, isRiding: false)
        XCTAssertTrue(BYDBatteryBLEManager.shared.isForegroundActive)
    }

    func testPageSwipeChainCoversAllTabsAndBoundaries() {
        XCTAssertNil(PageSwipeCoordinator.nextDestination(forward: false, tab: 0, healthSub: 0, rideSub: 0))
        var cur = (tab: 0, healthSub: 0, rideSub: 0)
        var visited: [String] = ["0-0-0"]
        while let next = PageSwipeCoordinator.nextDestination(forward: true, tab: cur.tab, healthSub: cur.healthSub, rideSub: cur.rideSub) {
            cur = next
            visited.append("\(cur.tab)-\(cur.healthSub)-\(cur.rideSub)")
        }
        XCTAssertEqual(visited.count, 7)
        XCTAssertEqual(cur.tab, 3)
        XCTAssertNil(PageSwipeCoordinator.nextDestination(forward: true, tab: 3, healthSub: 2, rideSub: 1))
    }
    func testRealVehicleOperationalStatusBitsAreNotMisclassifiedAsFaults() {
        // 1) 实车 -24.76A 大电流放电 byte[10]=0x01 (0000000000000100) -> 不应报硬件故障
        var dischargePage = F403PacketFixture.makeStandard124Page()
        F403PacketFixture.writeU16LE(4603, into: &dischargePage, at: 20)
        F403PacketFixture.writeI16LE(-2476, into: &dischargePage, at: 24)
        F403PacketFixture.writeU16LE(274, into: &dischargePage, at: 48)
        dischargePage[10] = 0x01
        let dischargeSnap = YadiCalibratedDecoder.decode(bytes: dischargePage, deviceId: "REAL-BYD", deviceName: "小毛驴")
        XCTAssertNotNil(dischargeSnap)
        XCTAssertEqual(dischargeSnap?.rawFaultHex, "0000000000000100")
        XCTAssertEqual(dischargeSnap?.hasHardwareFault, false)

        // 2) 实车 100% 满电截止 byte[6]=0x10 (0000100000000000) -> 不应报硬件故障
        var fullPage = F403PacketFixture.makeStandard124Page()
        F403PacketFixture.writeU16LE(5024, into: &fullPage, at: 20)
        F403PacketFixture.writeI16LE(-20, into: &fullPage, at: 24)
        F403PacketFixture.writeU16LE(1000, into: &fullPage, at: 48)
        fullPage[6] = 0x10
        let fullSnap = YadiCalibratedDecoder.decode(bytes: fullPage, deviceId: "REAL-BYD", deviceName: "小毛驴")
        XCTAssertEqual(fullSnap?.rawFaultHex, "0000100000000000")
        XCTAssertEqual(fullSnap?.hasHardwareFault, false)

        // 3) 真实保护板故障位 byte[5]=0x04 -> 必须继续触发严重硬件告警
        var realFaultPage = F403PacketFixture.makeStandard124Page(faultByte5: 0x04)
        realFaultPage[10] = 0x01
        let faultSnap = YadiCalibratedDecoder.decode(bytes: realFaultPage, deviceId: "REAL-BYD", deviceName: "小毛驴")
        XCTAssertEqual(faultSnap?.hasHardwareFault, true)
    }
}
