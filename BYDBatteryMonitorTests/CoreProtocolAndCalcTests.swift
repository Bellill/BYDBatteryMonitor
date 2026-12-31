import XCTest
@testable import BYDBatteryMonitor

// MARK: - 0. 亚迪/弗迪 F403 协议标准 CRC-16 测试帧构造器
enum F403PacketFixture {
    static func writeU16LE(_ value: UInt16, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8(value & 0x00FF)
        buf[offset + 1] = UInt8((value >> 8) & 0x00FF)
    }

    static func writeI16LE(_ value: Int16, into buf: inout [UInt8], at offset: Int) {
        writeU16LE(UInt16(bitPattern: value), into: &buf, at: offset)
    }

    static func writeU32LE(_ value: UInt32, into buf: inout [UInt8], at offset: Int) {
        buf[offset] = UInt8(value & 0xFF)
        buf[offset + 1] = UInt8((value >> 8) & 0xFF)
        buf[offset + 2] = UInt8((value >> 16) & 0xFF)
        buf[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    /// 构造完整的 124 字节寄存器镜像（默认对应 15 串 24Ah 磷酸铁锂健康电池）
    static func makeStandard124Page(
        totalVoltageCentiV: UInt16 = 4985,
        currentCentiA: Int16 = -1250,
        cellTempDeciC: Int16 = 185,
        mosTempDeciC: Int16 = 212,
        maxCellMV: UInt16 = 3325,
        minCellMV: UInt16 = 3320,
        socPermille: UInt16 = 765,
        sohPermille: UInt16 = 995,
        remainingmAh: UInt32 = 18360,
        ratedmAh: UInt32 = 24000,
        faultByte5: UInt8 = 0x00,
        cycleCount: UInt16 = 28,
        cellCount: UInt8 = 15,
        uniformCellMV: UInt16 = 3323
    ) -> [UInt8] {
        var page = [UInt8](repeating: 0, count: 124)
        page[5] = faultByte5
        writeU16LE(totalVoltageCentiV, into: &page, at: 20)
        writeI16LE(currentCentiA, into: &page, at: 24)
        writeI16LE(cellTempDeciC, into: &page, at: 28)
        writeI16LE(mosTempDeciC, into: &page, at: 32)
        writeU16LE(maxCellMV, into: &page, at: 34)
        writeU16LE(minCellMV, into: &page, at: 36)
        writeU16LE(socPermille, into: &page, at: 48)
        writeU16LE(sohPermille, into: &page, at: 50)
        writeU32LE(remainingmAh, into: &page, at: 52)
        writeU32LE(ratedmAh, into: &page, at: 56)

        writeU16LE(cycleCount, into: &page, at: 60)
        page[63] = cellCount
        let safeWriteCount = min(Int(cellCount), 24)
        for i in 0..<safeWriteCount where (68 + 2 * i + 1) < page.count {
            var mv = uniformCellMV
            if i == 0 { mv = maxCellMV }
            if i == 6 { mv = minCellMV }
            writeU16LE(mv, into: &page, at: 68 + 2 * i)
        }
        return page
    }

    /// 将某一段 payload 封装为带 F4 03 <len> 头与 Modbus CRC-16 尾的 ASCII Hex Data
    static func wrapASCIIHexFrame(payload: [UInt8], corruptCRC: Bool = false, lowercase: Bool = false) -> Data {
        var raw: [UInt8] = [0xF4, 0x03, UInt8(payload.count)]
        raw.append(contentsOf: payload)
        var crc = YadiF403PageSession.calculateCRC16Modbus(raw)
        if corruptCRC {
            crc ^= 0xFFFF
        }
        raw.append(UInt8(crc & 0x00FF))
        raw.append(UInt8((crc >> 8) & 0x00FF))

        let fmt = lowercase ? "%02x" : "%02X"
        let hexString = raw.map { String(format: fmt, $0) }.joined()
        return Data((hexString + "\r\n").utf8)
    }
}

// MARK: - 1. BMSProtocolParserTests（协议解码、粘包分片、CRC、断路极值与只读安全审计）
@MainActor
final class BMSProtocolParserTests: XCTestCase {

    func testAllReadBlockCommandsAreStrictlyReadOnlyFunction03WithValidCRC() {
        // TC-SEC-01: 验证全部发送至 BMS 的串口指令 100% 为功能码 0x03 只读查询，且自带合法 Modbus CRC-16
        for block in YadiReadBlock.allCases {
            let ascii = block.commandASCII
            XCTAssertEqual(ascii.count, 14, "标准 F403 读寄存器请求应为 7 字节 (14 个 Hex 字符)")
            XCTAssertTrue(ascii.hasPrefix("F403"), "指令必须以从机地址 F4 + 只读功能码 03 开头，严禁 06/10 写指令")

            var rawBytes: [UInt8] = []
            var idx = ascii.startIndex
            while idx < ascii.endIndex {
                let next = ascii.index(idx, offsetBy: 2)
                let byte = UInt8(ascii[idx..<next], radix: 16)
                XCTAssertNotNil(byte)
                if let b = byte { rawBytes.append(b) }
                idx = next
            }
            XCTAssertEqual(rawBytes.count, 7)
            XCTAssertEqual(rawBytes[0], 0xF4)
            XCTAssertEqual(rawBytes[1], 0x03, "功能码必须恒为 0x03 (Read Holding Registers)")
            XCTAssertTrue(YadiF403PageSession.verifyCRC16Modbus(rawBytes), "请求帧 \(ascii) CRC-16 校验必须合法")
        }
    }

    func testDecodeValid60BAnd124BFramesWithSignedNegativeValues() {
        // TC-PROTO-01: 验证正负电流、零下负温、电压倍率、mAh->Ah 换算与 15 串单体电压精确性
        let page = F403PacketFixture.makeStandard124Page(
            totalVoltageCentiV: 4865,
            currentCentiA: -1540,
            cellTempDeciC: -35,
            mosTempDeciC: -10,
            maxCellMV: 3250,
            minCellMV: 3210,
            socPermille: 624,
            sohPermille: 980,
            remainingmAh: 14976,
            ratedmAh: 24000,
            faultByte5: 0x04,
            cycleCount: 42,
            cellCount: 15,
            uniformCellMV: 3240
        )

        let fast60 = Array(page[0..<60])
        let snap60 = YadiCalibratedDecoder.decode(bytes: fast60, deviceId: "DEV-A", deviceName: "FD-A", batterySN: "SN123456789012")
        XCTAssertNotNil(snap60)
        XCTAssertEqual(snap60?.totalVoltage ?? 0, 48.65, accuracy: 0.001)
        XCTAssertEqual(snap60?.currentAmps ?? 0, -15.40, accuracy: 0.001)
        XCTAssertEqual(snap60?.cellTempC ?? 0, -3.5, accuracy: 0.01)
        XCTAssertEqual(snap60?.mosTempC ?? 0, -1.0, accuracy: 0.01)
        XCTAssertEqual(snap60?.socExact ?? 0, 62.4, accuracy: 0.01)
        XCTAssertEqual(snap60?.socPercent, 62)
        XCTAssertEqual(snap60?.sohPercent ?? 0, 98.0, accuracy: 0.01)
        XCTAssertEqual(snap60?.remainingAh ?? 0, 14.976, accuracy: 0.0001)
        XCTAssertEqual(snap60?.ratedAh ?? 0, 24.0, accuracy: 0.0001)
        XCTAssertTrue(snap60?.hasHardwareFault == true)
        XCTAssertEqual(snap60?.rawFaultHex, "0004000000000000")
        XCTAssertNil(snap60?.cycleCount)
        XCTAssertNil(snap60?.cellVoltages)

        let snap124 = YadiCalibratedDecoder.decode(bytes: page, deviceId: "DEV-A", deviceName: "FD-A", previousSnapshot: snap60)
        XCTAssertNotNil(snap124)
        XCTAssertEqual(snap124?.cycleCount, 42)
        XCTAssertEqual(snap124?.cellCount, 15)
        XCTAssertEqual(snap124?.cellVoltages?.count, 15)
        XCTAssertEqual(snap124?.cellVoltages?[0] ?? 0, 3.250, accuracy: 0.0005)
        XCTAssertEqual(snap124?.cellVoltages?[6] ?? 0, 3.210, accuracy: 0.0005)
        XCTAssertEqual(snap124?.cellDeltaMV, 40)
        XCTAssertEqual(snap124?.batterySN, "SN123456789012", "同一 deviceId 应继承已有 SN")
    }

    func testRejectEmptyTruncatedOversizedAndOutOfBoundsCellCount() {
        // TC-PROTO-02 & TC-PROTO-07: 验证空包、截断包、超长包及非法电芯串数 (0 或 30) 不会越界崩溃
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: [], deviceId: "D", deviceName: "N"))
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: [UInt8](repeating: 1, count: 59), deviceId: "D", deviceName: "N"))
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: [UInt8](repeating: 1, count: 61), deviceId: "D", deviceName: "N"))
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: [UInt8](repeating: 1, count: 123), deviceId: "D", deviceName: "N"))
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: [UInt8](repeating: 1, count: 256), deviceId: "D", deviceName: "N"))

        var zeroCells = F403PacketFixture.makeStandard124Page()
        zeroCells[63] = 0
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: zeroCells, deviceId: "D", deviceName: "N"))

        var thirtyCells = F403PacketFixture.makeStandard124Page()
        thirtyCells[63] = 30
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: thirtyCells, deviceId: "D", deviceName: "N"))
    }

    func testRejectSensorOpenCircuitExtremesAndReversedCellExtrema() {
        // TC-PROTO-05 & TC-PROTO-06 (BUG-02 回归验证): 拦截 0x8000 / 0xFFFF / 0xFFFFFFFF 故障极值与反转单串极值
        var badTemp = F403PacketFixture.makeStandard124Page()
        F403PacketFixture.writeI16LE(Int16.min, into: &badTemp, at: 28) // -3276.8°C
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: badTemp, deviceId: "D", deviceName: "N"))

        var badCurrent = F403PacketFixture.makeStandard124Page()
        F403PacketFixture.writeI16LE(Int16.min, into: &badCurrent, at: 24) // Int16.min 溢出测试
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: badCurrent, deviceId: "D", deviceName: "N"))

        var badCapacity = F403PacketFixture.makeStandard124Page()
        F403PacketFixture.writeU32LE(0xFFFF_FFFF, into: &badCapacity, at: 52) // 429万 Ah
        XCTAssertNil(YadiCalibratedDecoder.decode(bytes: badCapacity, deviceId: "D", deviceName: "N"))

        // 循环次数 0xFFFF 与 SOC 0xFFFF 应置为 nil，且反转的 maxCell < minCell 不得产生负压差
        let uninitFields = F403PacketFixture.makeStandard124Page(
            maxCellMV: 3100,
            minCellMV: 3350,
            socPermille: 0xFFFF,
            cycleCount: 0xFFFF
        )
        let decoded = YadiCalibratedDecoder.decode(bytes: uninitFields, deviceId: "D", deviceName: "N")
        XCTAssertNotNil(decoded)
        XCTAssertNil(decoded?.socExact, "超出 100.0% 的原始 SOC 必须置为 nil")
        XCTAssertNil(decoded?.cycleCount, "0xFFFF 未初始化循环次数必须置为 nil 而非 65535")
        if let delta = decoded?.cellDeltaMV {
            XCTAssertGreaterThanOrEqual(delta, 0, "压差绝不允许出现负毫伏值")
        }
    }

    func testCrossBattery60BFrameDoesNotInheritPreviousBatteryCellsOrSN() {
        // TC-PROTO-09: 切换电池连接时，新电池 B 的首帧 60B 绝不继承旧电池 A 的 15 串数组、循环数或 SN
        let pageA = F403PacketFixture.makeStandard124Page(cycleCount: 88)
        let snapA = YadiCalibratedDecoder.decode(bytes: pageA, deviceId: "BAT-A", deviceName: "A", batterySN: "SN-AAA")
        XCTAssertEqual(snapA?.cycleCount, 88)

        let fastB = Array(F403PacketFixture.makeStandard124Page(socPermille: 910)[0..<60])
        let snapB = YadiCalibratedDecoder.decode(bytes: fastB, deviceId: "BAT-B", deviceName: "B", batterySN: nil, previousSnapshot: snapA)
        XCTAssertNotNil(snapB)
        XCTAssertNil(snapB?.batterySN)
        XCTAssertNil(snapB?.cycleCount)
        XCTAssertNil(snapB?.cellVoltages)
    }

    func testPageSessionHandlesFragmentedMTU20StickyFakeHeaderAndBadCRC() {
        // TC-PROTO-03 & TC-PROTO-04 (BUG-11 回归验证): 模拟 BLE 20 字节分片、大小写混杂、伪帧头 F40399 粘连与坏 CRC 拦截
        let session = YadiF403PageSession()
        session.deviceId = "MOCK-BLE-01"
        session.deviceName = "FD9Y0449"
        session.autoPollInterval = nil

        var sentCommands: [String] = []
        var fastSnapshots: [BatterySnapshot] = []
        var fullSnapshots: [BatterySnapshot] = []

        session.onWriteCommand = { data in
            if let cmd = String(data: data, encoding: .utf8) {
                sentCommands.append(cmd)
            }
        }
        session.onSnapshotDecoded = { snap, isFull in
            if isFull { fullSnapshots.append(snap) } else { fastSnapshots.append(snap) }
        }

        let page = F403PacketFixture.makeStandard124Page(socPermille: 835, cycleCount: 19)
        let frame1 = F403PacketFixture.wrapASCIIHexFrame(payload: Array(page[0..<60]), lowercase: true)
        let frame2 = F403PacketFixture.wrapASCIIHexFrame(payload: Array(page[60..<119]))
        let frame3 = F403PacketFixture.wrapASCIIHexFrame(payload: Array(page[119..<124]))

        session.startReadingPage()
        // 等待同步/微延迟调度发出 Block1
        let exp1 = expectation(description: "Block1 command sent")
        Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            exp1.fulfill()
        }
        wait(for: [exp1], timeout: 1.0)
        XCTAssertEqual(sentCommands.first, YadiReadBlock.block1.commandASCII)

        // 在真实帧前拼接垃圾残帧 + 伪帧头 "F40399AA"，并按 BLE MTU=20 字节切片逐包喂入
        var noisyStream = Data("00FF F40399AA ".utf8)
        noisyStream.append(frame1)
        var offset = 0
        while offset < noisyStream.count {
            let end = min(offset + 20, noisyStream.count)
            session.didReceiveNotification(noisyStream.subdata(in: offset..<end))
            offset = end
        }
        XCTAssertEqual(fastSnapshots.count, 1, "滑过伪帧头 F40399 后应立即成功解出 60B 快帧，不应锁死排空")
        XCTAssertEqual(fastSnapshots.first?.socExact ?? 0, 83.5, accuracy: 0.01)

        // 等待 0.28s 最小发包间隔后发出 Block2
        let exp2 = expectation(description: "Block2 sent")
        Task {
            try? await Task.sleep(nanoseconds: 340_000_000)
            exp2.fulfill()
        }
        wait(for: [exp2], timeout: 1.0)
        XCTAssertEqual(sentCommands.count, 2)
        session.didReceiveNotification(frame2)

        // 等待发出 Block3 并喂入最后 5 字节帧
        let exp3 = expectation(description: "Block3 sent")
        Task {
            try? await Task.sleep(nanoseconds: 340_000_000)
            exp3.fulfill()
        }
        wait(for: [exp3], timeout: 1.0)
        XCTAssertEqual(sentCommands.count, 3)
        session.didReceiveNotification(frame3)

        XCTAssertEqual(fullSnapshots.count, 1, "三块拼齐后应产出 124B 完整快照")
        XCTAssertEqual(fullSnapshots.first?.cycleCount, 19)
        XCTAssertEqual(fullSnapshots.first?.cellVoltages?.count, 15)

        // 验证坏 CRC 帧绝对不会触发解码回调
        session.startReadingPage()
        let exp4 = expectation(description: "Restart Block1")
        Task {
            try? await Task.sleep(nanoseconds: 340_000_000)
            exp4.fulfill()
        }
        wait(for: [exp4], timeout: 1.0)
        let badCRCFrame = F403PacketFixture.wrapASCIIHexFrame(payload: Array(page[0..<60]), corruptCRC: true)
        session.didReceiveNotification(badCRCFrame)
        XCTAssertEqual(fastSnapshots.count, 1, "CRC 错误帧必须被丢弃并进入排空")
        XCTAssertTrue(session.isSessionDraining)
        session.stop()
    }
}

// MARK: - 2. BatteryCalculatorTests（电学指标、SOC/零容量边界、低温折算与 EWMA 引擎）
@MainActor
final class BatteryCalculatorTests: XCTestCase {

    func testElectricalFormulasAndChargeStateBoundaries() {
        // TC-CALC-01 & TC-CALC-02
        let discharging = BatterySnapshot(
            deviceId: "CALC-1",
            deviceName: "FD",
            batterySN: nil,
            socExact: 50.0,
            socPercent: 50,
            sohPercent: 100.0,
            totalVoltage: 48.0,
            currentAmps: -12.0,
            remainingAh: 12.0,
            ratedAh: 24.0,
            cellTempC: 25.0,
            mosTempC: 26.0,
            maxCellVoltage: 3.210,
            minCellVoltage: 3.200,
            hasHardwareFault: false,
            cycleCount: 10,
            cellCount: 15,
            cellVoltages: nil,
            timestamp: Date()
        )
        XCTAssertEqual(discharging.powerWatts, 576.0, accuracy: 0.01)
        XCTAssertEqual(discharging.currentCRate, 0.50, accuracy: 0.001)
        XCTAssertEqual(discharging.nominalPlatformVoltage, 48.0, accuracy: 0.01)
        XCTAssertEqual(discharging.remainingEnergyWh, 576.0, accuracy: 0.01)
        XCTAssertEqual(discharging.ratedEnergyWh, 1152.0, accuracy: 0.01)
        XCTAssertEqual(discharging.cellDeltaMV, 10)
        XCTAssertEqual(discharging.chargeStateText, "放电中")

        var resting = discharging
        resting = BatterySnapshot(
            deviceId: "CALC-1", deviceName: "FD", batterySN: nil,
            socExact: 0.0, socPercent: 0, sohPercent: nil,
            totalVoltage: 45.0, currentAmps: 0.10, remainingAh: 0.0, ratedAh: 24.0,
            cellTempC: 20.0, mosTempC: 20.0, maxCellVoltage: nil, minCellVoltage: nil,
            hasHardwareFault: false, timestamp: Date()
        )
        XCTAssertEqual(resting.chargeStateText, "静置中")
        XCTAssertEqual(RangePredictionEngine.predict(snapshot: resting, care: LiFePO4CareState()).expectedKm, 0)
    }

    func testZeroRatedCapacityAndInvalidSOCNeverProduceNaNOrInfinity() {
        // TC-CALC-03 & TC-CALC-04 (BUG-07 回归验证): ratedAh = 0、remainingAh < 0、SOC < 0 或 > 100 时严禁产生 NaN/Inf
        let zeroCapProfile = BatteryDeviceProfile(
            deviceId: "ZERO-AH-DEV",
            bleRawName: "Zero",
            customNickname: "零容量边界",
            batterySN: nil,
            ratedAh: 0.0,
            cellCount: 15,
            fullChargeRangeKm: 75.0,
            dailyCommuteRoundTripKm: 25.0,
            careState: LiFePO4CareState(),
            lastConnectedAt: Date()
        )
        BatteryProfileStore.updateProfile(zeroCapProfile, reloadWidget: false)
        defer { BatteryProfileStore.deleteProfile(deviceId: "ZERO-AH-DEV") }

        let extremeSnap = BatterySnapshot(
            deviceId: "ZERO-AH-DEV",
            deviceName: "Zero",
            batterySN: nil,
            socExact: 135.0, // 非法 >100%
            socPercent: 135,
            sohPercent: nil,
            totalVoltage: 0.0,
            currentAmps: 5.0,
            remainingAh: -3.0, // 非法负容量
            ratedAh: 0.0,      // 0 容量除零陷阱
            cellTempC: 22.0,
            mosTempC: 22.0,
            maxCellVoltage: nil,
            minCellVoltage: nil,
            hasHardwareFault: false,
            timestamp: Date()
        )

        XCTAssertNil(extremeSnap.validSOCExact, ">100% 的 SOC 必须被判定为无效")
        XCTAssertGreaterThan(extremeSnap.effectiveRatedAh, 1.0, "安全额定容量必须自动兜底为正值")
        XCTAssertFalse(extremeSnap.currentCRate.isNaN || extremeSnap.currentCRate.isInfinite)

        let pred = RangePredictionEngine.predict(snapshot: extremeSnap)
        XCTAssertEqual(pred.expectedKm, 0)
        XCTAssertFalse(pred.basisWhPerKm.isNaN || pred.basisWhPerKm.isInfinite)
        if let afterSOC = pred.estimatedAfterCommuteSOC {
            XCTAssertFalse(afterSOC.isNaN || afterSOC.isInfinite, "通勤剩余 SOC 绝不能出现 Inf/NaN")
        }

        let negativeSOCSnap = BatterySnapshot(
            deviceId: "NEG-SOC", deviceName: "Neg", batterySN: nil,
            socExact: -5.0, socPercent: -5, sohPercent: nil,
            totalVoltage: 48.0, currentAmps: 0, remainingAh: 12.0, ratedAh: 24.0,
            cellTempC: 20.0, mosTempC: 20.0, maxCellVoltage: nil, minCellVoltage: nil,
            hasHardwareFault: false, timestamp: Date()
        )
        XCTAssertNil(negativeSOCSnap.validSOCExact, "<0% 的 SOC 必须被判定为无效")
    }

    func testWinterTemperatureCompensationCurveContinuity() {
        // TC-CALC-06: 验证 20°C / 10°C / 0°C / -10°C 温度折算系数连续无跳变
        let prefs = VehiclePreferences(fullChargeRangeKm: 80.0, winterTempCompensation: true)
        let care = LiFePO4CareState()

        func factor(at temp: Double) -> Double {
            let s = BatterySnapshot(
                deviceId: "TEMP-TEST", deviceName: "T", batterySN: nil,
                socExact: 100, socPercent: 100, sohPercent: 100,
                totalVoltage: 50, currentAmps: 0, remainingAh: 24, ratedAh: 24,
                cellTempC: temp, mosTempC: temp, maxCellVoltage: nil, minCellVoltage: nil,
                hasHardwareFault: false, timestamp: Date()
            )
            return RangePredictionEngine.predict(snapshot: s, prefs: prefs, care: care).tempFactor
        }

        XCTAssertEqual(factor(at: 25.0), 1.00, accuracy: 0.001)
        XCTAssertEqual(factor(at: 20.0), 1.00, accuracy: 0.001)
        XCTAssertEqual(factor(at: 10.0), 0.90, accuracy: 0.001)
        XCTAssertEqual(factor(at: 0.0),  0.80, accuracy: 0.001)
        XCTAssertEqual(factor(at: -0.01), 0.7999, accuracy: 0.005, "0°C 临界点两侧必须平滑连续")
        XCTAssertEqual(factor(at: -10.0), 0.72, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(factor(at: -30.0), 0.70, "极端严寒折算下限保护为 0.70")
    }

    func testEWMAOutlierRejectionAndIsolatedProfileIngestion() {
        // TC-CALC-07: 验证 <1km 短途或异常能耗 (>0.85 Ah/km) 被拒绝，合法样本仅写入对应电池档案
        let devId = "UNIT-EWMA-BAT"
        var snap = BatterySnapshot.sampleFromRealCapture
        snap = BatterySnapshot(
            deviceId: devId, deviceName: "EWMA", batterySN: nil,
            socExact: 80, socPercent: 80, sohPercent: 100,
            totalVoltage: 49.5, currentAmps: 0, remainingAh: 19.2, ratedAh: 24.0,
            cellTempC: 22, mosTempC: 22, maxCellVoltage: nil, minCellVoltage: nil,
            hasHardwareFault: false, timestamp: Date()
        )
        BatteryProfileStore.ensureProfile(for: snap)
        defer { BatteryProfileStore.deleteProfile(deviceId: devId) }

        // 1) 距离不足 1km -> 忽略
        RangePredictionEngine.ingestValidRideSample(for: devId, distanceKm: 0.6, consumedAh: 0.2, nominalVoltage: 48.0)
        XCTAssertNil(BatteryProfileStore.profile(for: devId)?.careState.ewmaAhPerKm)

        // 2) 能耗异常偏高 (2.0 Ah/km > 0.85) -> 忽略
        RangePredictionEngine.ingestValidRideSample(for: devId, distanceKm: 5.0, consumedAh: 10.0, nominalVoltage: 48.0)
        XCTAssertNil(BatteryProfileStore.profile(for: devId)?.careState.ewmaAhPerKm)

        // 3) 合法通勤样本 (10km 消耗 3.2Ah -> 0.32 Ah/km = 15.36 Wh/km) -> 成功吸纳
        RangePredictionEngine.ingestValidRideSample(for: devId, distanceKm: 10.0, consumedAh: 3.2, nominalVoltage: 48.0)
        let care = BatteryProfileStore.profile(for: devId)?.careState
        XCTAssertEqual(care?.ewmaAhPerKm ?? 0, 0.32, accuracy: 0.001)
        XCTAssertEqual(care?.ewmaWhPerKm ?? 0, 15.36, accuracy: 0.05)
        XCTAssertEqual(care?.learnedTripCount, 1)
    }
}

// MARK: - 3. BatterySnapshotTests（5 级数据新鲜度时间窗与国内坐标纠偏验证）
@MainActor
final class BatterySnapshotTests: XCTestCase {

    func testSnapshotFreshnessFiveTierTransitions() {
        // TC-UI-01: 验证实时在线 / 刚刚同步(<5m) / 近期缓存(5~15m) / 停车缓存(15m~24h) / 陈旧缓存(>24h)
        let anchor = Date()
        let snap = BatterySnapshot.sampleFromRealCapture

        XCTAssertEqual(snap.freshness(isConnected: true, now: snap.timestamp.addingTimeInterval(5)), .live)
        XCTAssertEqual(snap.freshness(isConnected: false, now: snap.timestamp.addingTimeInterval(120)), .recent)
        XCTAssertEqual(snap.freshness(isConnected: false, now: snap.timestamp.addingTimeInterval(600)), .warmCache)
        XCTAssertFalse(snap.freshness(isConnected: false, now: snap.timestamp.addingTimeInterval(600)).isStaleForDisplay)

        let offline = snap.freshness(isConnected: false, now: snap.timestamp.addingTimeInterval(16 * 60))
        XCTAssertEqual(offline, .offlineCache)
        XCTAssertTrue(offline.isStaleForDisplay)

        let expired = snap.freshness(isConnected: false, now: snap.timestamp.addingTimeInterval(25 * 3600))
        XCTAssertEqual(expired, .expiredCache)
        XCTAssertTrue(expired.isStaleForDisplay)
        _ = anchor
    }

    func testGCJ02CoordinateConversionInsideAndOutsideChina() {
        // 杭州西湖附近 WGS-84 坐标应产生合理的火星坐标偏移 (约百米级，不越界)
        let hz = ChinaCoordinateConverter.wgs84ToGcj02(lat: 30.2590, lon: 120.1380)
        XCTAssertNotEqual(hz.lat, 30.2590)
        XCTAssertNotEqual(hz.lon, 120.1380)
        XCTAssertEqual(hz.lat, 30.2590, accuracy: 0.01)
        XCTAssertEqual(hz.lon, 120.1380, accuracy: 0.01)

        // 海外坐标应保持原值不偏移
        let overseas = ChinaCoordinateConverter.wgs84ToGcj02(lat: 37.3349, lon: -122.0090)
        XCTAssertEqual(overseas.lat, 37.3349, accuracy: 0.000001)
        XCTAssertEqual(overseas.lon, -122.0090, accuracy: 0.000001)
    }
}
