import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class BatteryRedesignTests: XCTestCase {
    func testAppleSiliconSmartBatteryParsesSignedTwoComplementCurrentAndNestedDictionaries() throws {
        let dischargingAmperage = NSNumber(value: UInt64(bitPattern: Int64(-1_300)))
        let properties: [String: Any] = [
            "CycleCount": 334,
            "DesignCycleCount9C": 1_000,
            "Voltage": 12_619,
            "InstantAmperage": dischargingAmperage,
            "BatteryData": [
                "DesignCapacity": 8_579,
                "NominalChargeCapacity": 7_050,
                "AppleRawMaxCapacity": 6_806,
            ],
            "PowerTelemetryData": [
                "SystemLoad": 33_287,
                "BatteryPower": NSNumber(value: UInt64(bitPattern: Int64(-16_405))),
            ],
            "AdapterDetails": [
                "Watts": 65,
            ],
        ]

        let telemetry = try XCTUnwrap(BatteryProvider.hardwareTelemetry(from: properties))
        XCTAssertEqual(telemetry.cycleCount, 334)
        XCTAssertEqual(telemetry.designCycleCount, 1_000)
        XCTAssertEqual(
            try XCTUnwrap(telemetry.maximumCapacityRatio),
            7_050.0 / 8_579.0,
            accuracy: 0.000_1
        )
        let watts = try XCTUnwrap(telemetry.batteryPowerWatts)
        XCTAssertLessThan(watts, 0)
        XCTAssertEqual(watts, -16.4047, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(telemetry.systemLoadWatts), 33.287, accuracy: 0.001)
        XCTAssertEqual(telemetry.adapterWatts, 65)
        XCTAssertNil(telemetry.temperatureCelsius)
    }

    func testIntelTopLevelCapacityDecikelvinTemperatureAndVirtualTemperaturePrecedence() throws {
        // Intel / macOS SBS Temperature is decikelvin (0.1 K): 2982 dK == 25.05 °C
        let intelProps: [String: Any] = [
            "CycleCount": 120,
            "DesignCycleCount9C": 0,
            "BatteryData": [
                "DesignCycleCount9C": 1_000,
            ],
            "DesignCapacity": 5_000,
            "AppleRawMaxCapacity": 4_400,
            "Temperature": 2_982,
            "PowerTelemetryData": [
                "BatteryPower": 28_500,
            ],
        ]

        let intel = try XCTUnwrap(BatteryProvider.hardwareTelemetry(from: intelProps))
        XCTAssertEqual(intel.cycleCount, 120)
        XCTAssertEqual(intel.designCycleCount, 1_000, "Zero top-level DesignCycleCount9C must fall back to BatteryData")
        XCTAssertEqual(try XCTUnwrap(intel.maximumCapacityRatio), 0.88, accuracy: 0.000_1)
        XCTAssertEqual(try XCTUnwrap(intel.batteryPowerWatts), 28.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(intel.temperatureCelsius), 25.05, accuracy: 0.01)

        // Apple Silicon VirtualTemperature is centi-Celsius (0.01 °C) and takes precedence over decikelvin Temperature
        let appleSiliconTempProps: [String: Any] = [
            "Temperature": 2_954,
            "VirtualTemperature": 2_219,
            "DesignCapacity": 5_000,
            "NominalChargeCapacity": 5_400, // 108% brand-new factory headroom
        ]
        let asTelemetry = try XCTUnwrap(BatteryProvider.hardwareTelemetry(from: appleSiliconTempProps))
        XCTAssertEqual(try XCTUnwrap(asTelemetry.temperatureCelsius), 22.19, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(asTelemetry.maximumCapacityRatio), 1.08, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(BatteryPanelPresentation.maxCapacityPercent(for: asTelemetry)), 1.0, accuracy: 0.000_1)
    }

    func testInvalidAndOutOfRangeHardwareFieldsReturnNil() {
        let invalidProperties: [String: Any] = [
            "CycleCount": -5,
            "DesignCycleCount9C": 0,
            "Voltage": 999_999,
            "InstantAmperage": NSNumber(value: true),
            "Temperature": 0,
            "BatteryData": [
                "DesignCapacity": 0,
                "NominalChargeCapacity": 5_000,
            ],
            "PowerTelemetryData": [
                "SystemLoad": 999_999_999,
                "BatteryPower": 999_999_999,
            ],
            "AdapterDetails": [
                "Watts": 0,
            ],
        ]

        XCTAssertNil(BatteryProvider.hardwareTelemetry(from: invalidProperties))
        XCTAssertNil(BatteryProvider.hardwareTelemetry(from: [:]))
    }

    func testBatteryLevelSeriesPersistsAndReloadsAcrossHistoryStore() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarBatteryHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("history-v3.plist")
        let anchor = Date(timeIntervalSince1970: 1_760_100_000)

        let writer = MetricHistoryStore(fileURL: fileURL)
        await writer.load()
        await writer.record(.batteryLevel, value: 0.90, at: anchor.addingTimeInterval(-3_600))
        await writer.record(.batteryLevel, value: 0.78, at: anchor.addingTimeInterval(-1_800))
        await writer.record(.batteryLevel, value: 0.65, at: anchor)
        try await writer.flush()

        let reader = MetricHistoryStore(fileURL: fileURL)
        await reader.load()
        let result = await reader.query(.batteryLevel, range: .fiveHours, now: anchor)
        XCTAssertEqual(result.points.count, 3)
        XCTAssertEqual(try XCTUnwrap(result.points.first?.value), 0.90, accuracy: 0.000_1)
        XCTAssertEqual(try XCTUnwrap(result.points.last?.value), 0.65, accuracy: 0.000_1)
    }

    func testZeroPollingNotificationRefreshRecordsBatteryLevelAndSupportsRangeSelection() async throws {
        let suiteName = "LynxBarTests.BatteryRedesign.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarBatteryVMTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = MetricHistoryStore(fileURL: directory.appendingPathComponent("history-v3.plist"))
        let anchor = Date(timeIntervalSince1970: 1_760_200_000)
        await store.record(.batteryLevel, value: 0.85, at: anchor.addingTimeInterval(-1_800))

        let settings = Settings(defaults: defaults)
        let viewModel = BatteryViewModel(
            settings: settings,
            historyStore: store,
            sampler: {
                BatterySnapshot(
                    availability: .available,
                    name: "InternalBattery-0",
                    level: 0.72,
                    chargeState: .discharging,
                    powerSource: .battery
                )
            },
            now: { anchor }
        )

        XCTAssertEqual(viewModel.samplingMode, .stopped)
        viewModel.refreshPowerStatusFromNotification()

        for _ in 0..<200 where viewModel.historyResult.points.count < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertEqual(viewModel.samplingMode, .stopped)
        XCTAssertEqual(viewModel.selectedRange, .fiveHours)
        XCTAssertEqual(viewModel.historyResult.points.count, 2)
        XCTAssertEqual(try XCTUnwrap(BatteryViewModel.chargeDelta(in: viewModel.historyResult)), -0.13, accuracy: 0.001)

        viewModel.selectRange(.hour)
        for _ in 0..<200 where viewModel.historyResult.range != .hour {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(viewModel.selectedRange, .hour)
        XCTAssertEqual(viewModel.historyResult.range, .hour)
        XCTAssertEqual(viewModel.historyResult.points.count, 2)
    }

    func testChargeDeltaRejectsShortSpanSinglePointAndNonFiniteValues() {
        let base = Date(timeIntervalSince1970: 1_760_300_000)
        let shortSpan = MetricHistoryResult(
            range: .hour,
            points: [
                MetricPoint(timestamp: base, value: 0.80),
                MetricPoint(timestamp: base.addingTimeInterval(30), value: 0.78),
            ],
            availableDuration: 30,
            isWarmingUp: true
        )
        XCTAssertNil(BatteryViewModel.chargeDelta(in: shortSpan))

        let singlePoint = MetricHistoryResult(
            range: .hour,
            points: [MetricPoint(timestamp: base, value: 0.80)],
            availableDuration: 0,
            isWarmingUp: true
        )
        XCTAssertNil(BatteryViewModel.chargeDelta(in: singlePoint))

        let withNaN = MetricHistoryResult(
            range: .hour,
            points: [
                MetricPoint(timestamp: base, value: .nan),
                MetricPoint(timestamp: base.addingTimeInterval(120), value: 0.60),
                MetricPoint(timestamp: base.addingTimeInterval(600), value: 0.75),
            ],
            availableDuration: 600,
            isWarmingUp: true
        )
        XCTAssertEqual(BatteryViewModel.chargeDelta(in: withNaN) ?? 0, 0.15, accuracy: 0.000_1)
    }

    func testLiveBatterySampleHardwareTelemetryIsPhysicallyBoundedWhenPresent() {
        let snapshot = BatteryProvider.sample()
        guard snapshot.availability == .available, let hardware = snapshot.hardware else { return }

        if let cycles = hardware.cycleCount {
            XCTAssertTrue((0...20_000).contains(cycles))
        }
        if let ratio = hardware.maximumCapacityRatio {
            XCTAssertTrue((0.01...1.05).contains(ratio))
        }
        if let watts = hardware.batteryPowerWatts {
            XCTAssertTrue(watts.isFinite && abs(watts) <= 300)
        }
        if let load = hardware.systemLoadWatts {
            XCTAssertTrue(load.isFinite && (0...400).contains(load))
        }
        if let adapter = hardware.adapterWatts {
            XCTAssertTrue((1...500).contains(adapter))
        }
    }

    func testBatteryPanelPresentationFormatsPowerSummariesAcrossChargeStates() {
        let discharging = BatterySnapshot(
            availability: .available,
            level: 0.68,
            chargeState: .discharging,
            powerSource: .battery,
            hardware: BatteryHardwareTelemetry(batteryPowerWatts: -14.23)
        )
        XCTAssertEqual(BatteryPanelPresentation.powerSummary(for: discharging), "−14.2 W")

        let charging = BatterySnapshot(
            availability: .available,
            level: 0.55,
            chargeState: .charging,
            powerSource: .ac,
            hardware: BatteryHardwareTelemetry(batteryPowerWatts: 28.4, adapterWatts: 65)
        )
        let expectedAdapter = String(format: NSLocalizedString("%lldW adapter", comment: ""), Int64(65))
        XCTAssertEqual(
            BatteryPanelPresentation.powerSummary(for: charging),
            "+28.4 W · \(expectedAdapter)"
        )

        let fullOnAC = BatterySnapshot(
            availability: .available,
            level: 1.0,
            chargeState: .charged,
            powerSource: .ac,
            hardware: BatteryHardwareTelemetry(systemLoadWatts: 33.287, adapterWatts: 65)
        )
        let expectedSystem = String(format: NSLocalizedString("System %.1f W", comment: ""), 33.287)
        XCTAssertEqual(
            BatteryPanelPresentation.powerSummary(for: fullOnAC),
            "\(expectedSystem) · \(expectedAdapter)"
        )

        let noHardware = BatterySnapshot(
            availability: .available,
            level: 0.70,
            chargeState: .discharging,
            powerSource: .battery
        )
        XCTAssertNil(BatteryPanelPresentation.powerSummary(for: noHardware))
    }

    func testBatteryPanelPresentationFormatsDeltaCapacityAndCycles() {
        let base = Date(timeIntervalSince1970: 1_760_400_000)
        let dropResult = MetricHistoryResult(
            range: .fiveHours,
            points: [
                MetricPoint(timestamp: base, value: 0.92),
                MetricPoint(timestamp: base.addingTimeInterval(3_600), value: 0.80),
            ],
            availableDuration: 3_600,
            isWarmingUp: true
        )
        XCTAssertEqual(BatteryPanelPresentation.chargeDeltaLabel(for: dropResult), "−12%")

        let gainResult = MetricHistoryResult(
            range: .hour,
            points: [
                MetricPoint(timestamp: base, value: 0.50),
                MetricPoint(timestamp: base.addingTimeInterval(900), value: 0.68),
            ],
            availableDuration: 900,
            isWarmingUp: true
        )
        XCTAssertEqual(BatteryPanelPresentation.chargeDeltaLabel(for: gainResult), "+18%")

        let overDesignHardware = BatteryHardwareTelemetry(
            cycleCount: 334,
            designCycleCount: 1_000,
            maximumCapacityRatio: 1.03
        )
        XCTAssertEqual(
            BatteryPanelPresentation.maxCapacityPercent(for: overDesignHardware) ?? 0,
            1.0,
            accuracy: 0.000_1
        )
        XCTAssertEqual(BatteryPanelPresentation.cycleSummary(for: overDesignHardware), "334 / 1000")
        XCTAssertEqual(BatteryPanelPresentation.signedWatts(-9.6), "−9.6 W")
        XCTAssertEqual(BatteryPanelPresentation.signedWatts(0.01), "0.0 W")
        XCTAssertNotNil(BatteryPanelPresentation.batterySettingsURL)
    }

    func testBatteryViewModelHistoryUpdatesSurviveBackwardWallClockStep() async throws {
        let suiteName = "LynxBarTests.BatteryClockStep.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MetricHistoryStore(fileURL: nil)
        let anchor = Date(timeIntervalSince1970: 1_760_450_000)
        let viewModel = BatteryViewModel(
            settings: Settings(defaults: defaults),
            historyStore: store,
            now: { anchor }
        )

        viewModel.apply(BatterySnapshot(availability: .available, level: 0.80), at: anchor)
        for _ in 0..<200 where viewModel.historyResult.points.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(try XCTUnwrap(viewModel.historyResult.points.last?.value), 0.80, accuracy: 0.001)

        // Simulate backward wall-clock step (-120s): newer apply must still commit via monotonic query sequence
        let steppedBack = anchor.addingTimeInterval(-120)
        viewModel.apply(BatterySnapshot(availability: .available, level: 0.74), at: steppedBack)
        for _ in 0..<200 {
            if let last = viewModel.historyResult.points.last?.value, abs(last - 0.74) < 0.01 {
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(viewModel.historyResult.points.contains { abs($0.value - 0.74) < 0.01 })
    }

    func testBatteryPanelViewUsesLynxProgressBarAndHostsCleanlyAt420Width() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/LynxBar/Modules/Battery/BatteryPanelView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertTrue(source.contains("LynxProgressBar("))
        XCTAssertFalse(source.contains("ProgressView("))

        let suiteName = "LynxBarTests.BatteryPanelHost.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        let viewModel = BatteryViewModel(settings: settings)
        viewModel.apply(
            BatterySnapshot(
                availability: .available,
                name: "InternalBattery-0",
                level: 0.82,
                chargeState: .charged,
                powerSource: .ac,
                health: .good,
                hardware: BatteryHardwareTelemetry(
                    cycleCount: 334,
                    designCycleCount: 1_000,
                    maximumCapacityRatio: 0.82,
                    batteryPowerWatts: 0,
                    systemLoadWatts: 33.3,
                    adapterWatts: 65
                )
            ),
            at: Date(timeIntervalSince1970: 1_760_500_000)
        )
        let accessory = AccessoryPowerViewModel(settings: settings)
        let process = ProcessViewModel(settings: settings)

        let hosting = NSHostingView(
            rootView: BatteryPanelView(
                viewModel: viewModel,
                accessoryPower: accessory,
                processViewModel: process,
                onOpenCPU: {},
                onOpenSettings: {}
            )
            .frame(width: 420, height: 496)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 496)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.width, 420)
        XCTAssertEqual(hosting.frame.height, 496)
    }
}
