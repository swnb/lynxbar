import Foundation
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

    func testIntelTopLevelCapacityTemperatureAndBatteryPowerFallbackParseCleanly() throws {
        let properties: [String: Any] = [
            "CycleCount": 120,
            "DesignCapacity": 5_000,
            "AppleRawMaxCapacity": 4_400,
            "Temperature": 2_980,
            "PowerTelemetryData": [
                "BatteryPower": 28_500,
            ],
        ]

        let telemetry = try XCTUnwrap(BatteryProvider.hardwareTelemetry(from: properties))
        XCTAssertEqual(telemetry.cycleCount, 120)
        XCTAssertNil(telemetry.designCycleCount)
        XCTAssertEqual(try XCTUnwrap(telemetry.maximumCapacityRatio), 0.88, accuracy: 0.000_1)
        XCTAssertEqual(try XCTUnwrap(telemetry.batteryPowerWatts), 28.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(telemetry.temperatureCelsius), 29.8, accuracy: 0.01)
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
}
