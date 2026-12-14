import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class DiskSMARTTests: XCTestCase {
    // MARK: - Helpers

    /// 构造标准 512 字节 NVMe SMART Log Page (`02h`) 测试载荷。
    private func makeNVMePayload(
        criticalWarning: UInt8 = 0,
        temperatureKelvin: UInt16 = 306,
        availableSpare: UInt8 = 100,
        availableSpareThreshold: UInt8 = 99,
        percentageUsed: UInt8 = 8,
        dataUnitsReadLo: UInt64 = 958_026_725,
        dataUnitsReadHi: UInt64 = 0,
        dataUnitsWrittenLo: UInt64 = 399_122_332,
        dataUnitsWrittenHi: UInt64 = 0,
        powerCyclesLo: UInt64 = 416,
        powerOnHoursLo: UInt64 = 4_633,
        unsafeShutdownsLo: UInt64 = 32,
        mediaErrorsLo: UInt64 = 0
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: 512)
        bytes[0] = criticalWarning
        bytes[1] = UInt8(temperatureKelvin & 0xFF)
        bytes[2] = UInt8((temperatureKelvin >> 8) & 0xFF)
        bytes[3] = availableSpare
        bytes[4] = availableSpareThreshold
        bytes[5] = percentageUsed
        writeUInt128LE(&bytes, offset: 32, lo: dataUnitsReadLo, hi: dataUnitsReadHi)
        writeUInt128LE(&bytes, offset: 48, lo: dataUnitsWrittenLo, hi: dataUnitsWrittenHi)
        writeUInt128LE(&bytes, offset: 112, lo: powerCyclesLo, hi: 0)
        writeUInt128LE(&bytes, offset: 128, lo: powerOnHoursLo, hi: 0)
        writeUInt128LE(&bytes, offset: 144, lo: unsafeShutdownsLo, hi: 0)
        writeUInt128LE(&bytes, offset: 160, lo: mediaErrorsLo, hi: 0)
        return Data(bytes)
    }

    /// 写入小端 128 位无符号整数到测试字节缓冲区。
    private func writeUInt128LE(_ bytes: inout [UInt8], offset: Int, lo: UInt64, hi: UInt64) {
        for i in 0..<8 {
            bytes[offset + i] = UInt8((lo >> (i * 8)) & 0xFF)
            bytes[offset + 8 + i] = UInt8((hi >> (i * 8)) & 0xFF)
        }
    }

    /// 构造标准 512 字节 ATA SMART 属性表并可选择生成合法二进制补码校验和。
    private func makeATAPayload(
        attributes: [(id: UInt8, current: UInt8, raw48: UInt64)],
        validChecksum: Bool = true
    ) -> Data {
        var bytes = [UInt8](repeating: 0, count: 512)
        bytes[0] = 0x10 // structure revision
        for (slot, attr) in attributes.prefix(30).enumerated() {
            let offset = 2 + slot * 12
            bytes[offset] = attr.id
            bytes[offset + 3] = attr.current
            for i in 0..<6 {
                bytes[offset + 5 + i] = UInt8((attr.raw48 >> (i * 8)) & 0xFF)
            }
        }
        let sum511 = bytes.prefix(511).reduce(UInt8(0), &+)
        let expectedChecksum = UInt8(0) &- sum511
        bytes[511] = validChecksum ? expectedChecksum : (expectedChecksum &+ 1)
        return Data(bytes)
    }

    // MARK: - Formatters.decimalBytes

    /// 验证十进制 SI 字节格式化在零值、字节级与 TBW 量级上的精确输出。
    func testDecimalBytesFormatterMatchesIndustryTBWScale() {
        XCTAssertEqual(Formatters.decimalBytes(0), "0 B")
        XCTAssertEqual(Formatters.decimalBytes(512), "512 B")
        XCTAssertEqual(Formatters.decimalBytes(1_000), "1.0 KB")
        XCTAssertEqual(Formatters.decimalBytes(204_350_633_984_000), "204.4 TB")
        XCTAssertEqual(Formatters.decimalBytes(490_509_683_200_000), "490.5 TB")
    }

    // MARK: - NVMe Binary Parsing & Status Evaluation

    /// 验证真实 Apple Silicon NVMe SMART 载荷解码、剩余寿命、十进制 TBW 与切片 `Data` 偏移安全。
    func testNVMeParserDecodesAppleSiliconPayloadAndHandlesSlicedData() throws {
        let payload = makeNVMePayload()
        // 带前导字节的切片 Data，确保内部偏移基于 startIndex 而不假设从 0 开始。
        var padded = Data([0xAA, 0xBB, 0xCC])
        padded.append(payload)
        let sliced = padded.dropFirst(3)

        let disk = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: sliced,
            bsdName: "disk0",
            modelName: "APPLE SSD AP0512Z",
            firmwareRevision: "591.40.3",
            isInternal: true
        ))

        XCTAssertEqual(disk.bsdName, "disk0")
        XCTAssertEqual(disk.modelName, "APPLE SSD AP0512Z")
        XCTAssertEqual(disk.firmwareRevision, "591.40.3")
        XCTAssertTrue(disk.isInternal)
        XCTAssertEqual(disk.protocolKind, .nvme)
        XCTAssertEqual(disk.status, .healthy)
        XCTAssertEqual(disk.criticalWarningMask, 0)
        XCTAssertEqual(disk.percentageUsed, 8)
        XCTAssertEqual(disk.remainingLifePercent, 92)
        XCTAssertEqual(try XCTUnwrap(disk.remainingLifeRatio), 0.92, accuracy: 0.0001)
        XCTAssertEqual(disk.availableSparePercent, 100)
        XCTAssertEqual(disk.availableSpareThresholdPercent, 99)
        XCTAssertEqual(disk.totalBytesWritten, 399_122_332 * 512_000)
        XCTAssertEqual(disk.totalBytesRead, 958_026_725 * 512_000)
        XCTAssertEqual(disk.powerOnHours, 4_633)
        XCTAssertEqual(disk.powerCycles, 416)
        XCTAssertEqual(disk.unsafeShutdowns, 32)
        XCTAssertEqual(disk.mediaErrors, 0)
        XCTAssertEqual(try XCTUnwrap(disk.temperatureCelsius), 32.85, accuracy: 0.01)

        XCTAssertEqual(DiskPanelPresentation.smartRemainingLifeText(for: disk), "92%")
        XCTAssertEqual(DiskPanelPresentation.smartTBWValueText(for: disk), "204.4 TB")
    }

    /// 验证超过 100% 标称寿命、临界告警位、备用块阈值边界与介质错误的严重度分级。
    func testNVMeStatusThresholdsCoverOver100PercentCriticalSpareAndMediaErrors() throws {
        // 108% 已用 -> 剩余钳位 0%，状态为 warning，展示保留真实 108% 已用。
        let overRated = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(percentageUsed: 108),
            bsdName: "disk0",
            modelName: "APPLE SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertEqual(overRated.remainingLifePercent, 0)
        XCTAssertEqual(overRated.status, .warning)
        XCTAssertEqual(DiskPanelPresentation.smartRemainingLifeText(for: overRated), "0%")
        XCTAssertTrue(DiskPanelPresentation.smartWearDetailText(for: overRated).contains("108%"))

        // CRITICAL_WARNING != 0 -> critical
        let criticalFlag = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(criticalWarning: 0x04),
            bsdName: "disk0",
            modelName: "APPLE SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertEqual(criticalFlag.status, .critical)

        // availableSpare == threshold (99 == 99) 保持 healthy；strictly below (98 < 99) 升级为 critical。
        let spareAtThreshold = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(availableSpare: 99, availableSpareThreshold: 99),
            bsdName: "disk0",
            modelName: "APPLE SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertEqual(spareAtThreshold.status, .healthy)

        let spareBelowThreshold = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(availableSpare: 98, availableSpareThreshold: 99),
            bsdName: "disk0",
            modelName: "APPLE SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertEqual(spareBelowThreshold.status, .critical)

        // mediaErrors > 0 即使寿命充足也进入 warning。
        let mediaErr = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(percentageUsed: 12, mediaErrorsLo: 2),
            bsdName: "disk0",
            modelName: "APPLE SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertEqual(mediaErr.status, .warning)
    }

    /// 验证短载荷、全零载荷、非法温度与 128 位溢出寄存器值的安全过滤与降级。
    func testNVMeParserRejectsTruncatedAllZeroAndSanitizesOutOfRangeFields() throws {
        XCTAssertNil(DiskSMARTProvider.parseNVMeSMART(
            bytes: Data(repeating: 1, count: 511),
            bsdName: "disk0",
            modelName: "SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertNil(DiskSMARTProvider.parseNVMeSMART(
            bytes: Data(repeating: 0, count: 512),
            bsdName: "disk0",
            modelName: "SSD",
            firmwareRevision: nil,
            isInternal: true
        ))

        let badFields = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(
                temperatureKelvin: 0,
                dataUnitsReadLo: UInt64.max,
                dataUnitsWrittenLo: 1,
                dataUnitsWrittenHi: 1
            ),
            bsdName: "disk0",
            modelName: "SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertNil(badFields.temperatureCelsius)
        XCTAssertNil(badFields.totalBytesRead)
        XCTAssertNil(badFields.totalBytesWritten)
        XCTAssertEqual(badFields.remainingLifePercent, 92)

        let extremeTemp = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(temperatureKelvin: 500),
            bsdName: "disk0",
            modelName: "SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertNil(extremeTemp.temperatureCelsius)
    }

    // MARK: - ATA Binary Parsing

    /// 验证 ATA SMART 属性表校验和解码、打包温度低字节提取、坏校验和降级及阈值超限判定。
    func testATAParserDecodesChecksummedAttributesAndDegradesGracefully() throws {
        // 温度属性 194 常见将 min/max 打包在高位字节，低字节 0x22 = 34 °C
        let packedTemp: UInt64 = (UInt64(55) << 32) | (UInt64(18) << 16) | 34
        let table = makeATAPayload(attributes: [
            (id: 231, current: 86, raw48: 0),
            (id: 9, current: 99, raw48: 2_400),
            (id: 12, current: 100, raw48: 310),
            (id: 194, current: 66, raw48: packedTemp),
            (id: 241, current: 100, raw48: 1_000_000),
        ])

        let ataDisk = try XCTUnwrap(DiskSMARTProvider.parseATASMART(
            exceededCondition: false,
            attributeTableBytes: table,
            logicalBlockSize: 512,
            bsdName: "disk1",
            modelName: "SATA SSD",
            firmwareRevision: "1.0",
            isInternal: true
        ))
        XCTAssertEqual(ataDisk.protocolKind, .ata)
        XCTAssertEqual(ataDisk.status, .healthy)
        XCTAssertEqual(ataDisk.remainingLifePercent, 86)
        XCTAssertEqual(ataDisk.percentageUsed, 14)
        XCTAssertEqual(ataDisk.powerOnHours, 2_400)
        XCTAssertEqual(ataDisk.powerCycles, 310)
        XCTAssertEqual(try XCTUnwrap(ataDisk.temperatureCelsius), 34.0, accuracy: 0.01)
        XCTAssertEqual(ataDisk.totalBytesWritten, 512_000_000)

        // 校验和错误时忽略属性表，但保留 SMARTReturnStatus 阈值状态
        let badChecksum = makeATAPayload(
            attributes: [(id: 231, current: 86, raw48: 0)],
            validChecksum: false
        )
        let degraded = try XCTUnwrap(DiskSMARTProvider.parseATASMART(
            exceededCondition: false,
            attributeTableBytes: badChecksum,
            bsdName: "disk1",
            modelName: "SATA SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertNil(degraded.percentageUsed)
        XCTAssertEqual(degraded.status, .healthy)
        XCTAssertEqual(DiskPanelPresentation.smartWearDetailText(for: degraded), "ATA SMART")

        // exceededCondition == true 即使无属性表也必须报告 critical
        let failing = try XCTUnwrap(DiskSMARTProvider.parseATASMART(
            exceededCondition: true,
            attributeTableBytes: nil,
            bsdName: "disk1",
            modelName: "SATA SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        XCTAssertEqual(failing.status, .critical)
    }

    // MARK: - Privacy Invariant

    /// 验证 `DiskSMARTProvider.swift` 源码绝不读取硬件序列号字段。
    func testDiskSMARTProviderNeverReadsHardwareSerialNumber() throws {
        let providerURL = E2ERepoInspector.repoRootURL()
            .appendingPathComponent("Sources/LynxBar/Providers/DiskSMARTProvider.swift")
        let source = try String(contentsOf: providerURL, encoding: .utf8)
        XCTAssertFalse(
            source.contains("Serial Number"),
            "DiskSMARTProvider must never read or store hardware Serial Number"
        )
    }

    // MARK: - SystemHealth Integration

    /// 验证内置盘 SMART 告警纳入 `SystemHealthEvaluator` 且优先级高于可选 AI 告警，而外接盘告警不误报整机健康。
    func testSystemHealthEvaluatesInternalSMARTOnlyAndPrioritizesOverAI() throws {
        let now = Date(timeIntervalSince1970: 1_760_800_000)
        let cpuHistory: [MetricPoint] = stride(from: 30, through: 0, by: -2).map { (offset: Int) in
            MetricPoint(timestamp: now.addingTimeInterval(Double(-offset)), value: 0.2)
        }
        let primaryVolume = DiskVolume(
            device: "/dev/disk3s1s1",
            name: "Macintosh HD",
            mountPoint: "/",
            fileSystem: "apfs",
            totalBytes: 500_000_000_000,
            freeBytes: 250_000_000_000
        )
        let interface = NetworkProvider.Interface(
            name: "en0",
            ipv4: "192.168.1.2",
            ipv6: nil,
            macAddress: nil,
            inBytes: 1_000,
            outBytes: 500,
            isPhysical: true,
            isUp: true,
            isRunning: true,
            isPrimary: true,
            kind: .wifi,
            localizedDisplayName: "Wi-Fi"
        )
        let networkSnapshot = NetworkSnapshot(interfaces: [interface], primaryInterface: interface)

        let healthyInternal = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(percentageUsed: 8),
            bsdName: "disk0",
            modelName: "APPLE SSD",
            firmwareRevision: nil,
            isInternal: true
        ))
        let criticalExternal = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(criticalWarning: 0x04),
            bsdName: "disk4",
            modelName: "External NVMe",
            firmwareRevision: nil,
            isInternal: false
        ))

        // 健康内置盘 + 严重外接盘 -> 不触发全局内置健康告警
        let externalOnlyInput = SystemHealthInput.live(
            cpuHistory: cpuHistory,
            memoryPressure: .normal,
            diskPrimaryVolume: primaryVolume,
            diskSMARTDisks: [healthyInternal, criticalExternal],
            networkSnapshot: networkSnapshot,
            thermalState: .nominal,
            batterySnapshot: nil,
            hasObservedBatteryPowerState: false,
            aiUsage: nil,
            enabledAIProviders: [],
            pinnedAIWindowIDs: [:],
            aiRefreshInterval: .fiveMinutes,
            now: now
        )
        let externalOnlySummary = SystemHealthEvaluator.evaluate(externalOnlyInput)
        XCTAssertEqual(externalOnlySummary.severity, .healthy)
        XCTAssertTrue(externalOnlySummary.issues.isEmpty)

        // 内置盘剩余寿命 8% (warning) 与 AI 低配额同时存在 -> .diskSMARTWarning 排在 .lowAIQuota 之前
        var warningInput = SystemHealthInput(
            cpuHistory: cpuHistory,
            memoryPressure: .normal,
            diskFreeBytes: 250_000_000_000,
            diskTotalBytes: 500_000_000_000,
            hasPrimaryNetwork: true,
            now: now,
            aiLowestFreshRemainingRatio: 0.05,
            internalDiskSMARTStatus: .warning,
            internalDiskLowestRemainingLife: 0.08
        )
        let warningSummary = SystemHealthEvaluator.evaluate(warningInput)
        XCTAssertEqual(warningSummary.severity, .attention)
        XCTAssertEqual(warningSummary.issues.map(\.kind), [.diskSMARTWarning, .lowAIQuota])

        // 内置盘硬件严重告警 -> .critical
        warningInput.internalDiskSMARTStatus = .critical
        let criticalSummary = SystemHealthEvaluator.evaluate(warningInput)
        XCTAssertEqual(criticalSummary.severity, .critical)
        XCTAssertEqual(criticalSummary.issues.first?.kind, .diskSMARTCritical)
    }

    // MARK: - Live Hardware & DiskPanelView Hosting

    /// 验证实机 `DiskSMARTProvider.sample()` 若返回物理盘，所有字段均在合理物理区间内。
    func testLiveDiskSMARTSampleIsPhysicallyBoundedWhenPresent() {
        let disks = DiskSMARTProvider.sample()
        for disk in disks {
            XCTAssertFalse(disk.bsdName.isEmpty)
            XCTAssertFalse(disk.modelName.isEmpty)
            if let remaining = disk.remainingLifePercent {
                XCTAssertTrue((0...100).contains(remaining))
            }
            if let temp = disk.temperatureCelsius {
                XCTAssertTrue((1.0...125.0).contains(temp))
            }
        }
    }

    /// 验证 `DiskPanelView` 在单盘与多盘 SMART 数据下能于 `420 × 496` 尺寸稳定渲染。
    func testDiskPanelViewHostsCleanlyWithSingleAndMultiSMARTDisks() async throws {
        let suiteName = "LynxBarTests.DiskSMARTPanelHost.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let primaryVolume = DiskVolume(
            device: "/dev/disk3s1s1",
            name: "Macintosh HD",
            mountPoint: "/",
            fileSystem: "apfs",
            totalBytes: 500_000_000_000,
            freeBytes: 220_000_000_000,
            isInternal: true
        )
        let internalDisk = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(),
            bsdName: "disk0",
            modelName: "APPLE SSD AP0512Z",
            firmwareRevision: "591.40.3",
            isInternal: true
        ))
        let externalDisk = try XCTUnwrap(DiskSMARTProvider.parseNVMeSMART(
            bytes: makeNVMePayload(percentageUsed: 95),
            bsdName: "disk4",
            modelName: "Thunderbolt NVMe",
            firmwareRevision: "2.1",
            isInternal: false
        ))

        let settings = Settings(defaults: defaults)
        for smartSet in [[internalDisk], [internalDisk, externalDisk]] {
            let snapshot = DiskSnapshot(
                volumes: [primaryVolume],
                primaryVolume: primaryVolume,
                totalUsed: primaryVolume.usedBytes,
                totalCapacity: primaryVolume.totalBytes,
                smartDisks: smartSet
            )
            let vm = DiskViewModel(
                settings: settings,
                historyStore: MetricHistoryStore(fileURL: nil),
                sampler: { snapshot },
                sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
            )
            vm.startSampling()
            for _ in 0..<100 where vm.snapshot.smartDisks.isEmpty {
                try? await Task.sleep(for: .milliseconds(5))
            }
            vm.stopSampling()

            XCTAssertEqual(vm.snapshot.smartDisks.count, smartSet.count)
            let hosting = NSHostingView(
                rootView: DiskPanelView(viewModel: vm, initialMode: .storage)
                    .frame(width: 420, height: 496)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 496)
            hosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(hosting.frame.width, 420)
            XCTAssertEqual(hosting.frame.height, 496)
        }
    }
}
