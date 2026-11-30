import AppKit
import XCTest
@testable import LynxBar

@MainActor
final class GPUAndBatteryModuleTests: XCTestCase {
    func testModuleVisibilityDefaultsAndPersistence() {
        let suiteName = "LynxBarTests.GPUBatterySettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        XCTAssertTrue(settings.gpuEnabled)
        XCTAssertTrue(settings.batteryEnabled)

        settings.gpuEnabled = false
        settings.batteryEnabled = false

        let restored = Settings(defaults: defaults)
        XCTAssertFalse(restored.gpuEnabled)
        XCTAssertFalse(restored.batteryEnabled)
    }

    func testGPUHistoryKeepsValidZeroAndPrunesWithoutFabricatingUnavailableSample() {
        let settings = isolatedSettings()
        let viewModel = GPUViewModel(settings: settings)
        let anchor = Date(timeIntervalSince1970: 10_000)

        viewModel.apply(
            GPUSnapshot(availability: .available, devices: [], usage: 0),
            at: anchor.addingTimeInterval(-59)
        )
        XCTAssertEqual(viewModel.history, [0])

        viewModel.apply(
            GPUSnapshot(availability: .available, devices: [], usage: nil),
            at: anchor.addingTimeInterval(2)
        )
        XCTAssertTrue(viewModel.history.isEmpty)
        XCTAssertNil(viewModel.snapshot.usage)
    }

    func testBatteryUnavailableSnapshotDoesNotFabricateCharge() {
        let settings = isolatedSettings()
        let viewModel = BatteryViewModel(settings: settings)
        let anchor = Date(timeIntervalSince1970: 20_000)

        viewModel.apply(
            BatterySnapshot(availability: .available, level: 0.64),
            at: anchor
        )
        viewModel.apply(BatterySnapshot(), at: anchor.addingTimeInterval(1))

        XCTAssertEqual(viewModel.snapshot.availability, .noInternalBattery)
        XCTAssertNil(viewModel.snapshot.level)
    }

    func testDashboardDefinesGPUAndBatteryDestinations() {
        XCTAssertTrue(DashboardSection.allCases.contains(.gpu))
        XCTAssertTrue(DashboardSection.allCases.contains(.battery))
        XCTAssertFalse(DashboardSection.gpu.systemName.isEmpty)
        XCTAssertFalse(DashboardSection.battery.systemName.isEmpty)
    }

    func testBatterySymbolResolverReturnsValidMacOSSFSymbolsForAllStates() {
        let states: [BatteryChargeState] = [.charging, .charged, .discharging, .notCharging, .unknown]
        let levels: [Double?] = [nil, 0, 0.1, 0.25, 0.5, 0.75, 1.0]

        for state in states {
            for level in levels {
                let snapshot = BatterySnapshot(
                    availability: level == nil ? .noInternalBattery : .available,
                    level: level,
                    chargeState: state,
                    powerSource: state == .discharging ? .battery : .ac
                )
                let symbol = BatterySymbolResolver.batterySymbolName(for: snapshot)
                XCTAssertNotNil(
                    NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
                    "SF Symbol \(symbol) must exist on macOS for state=\(state), level=\(String(describing: level))"
                )
                if state == .charging {
                    XCTAssertEqual(symbol, "battery.100percent.bolt")
                }
            }

            if let badge = BatterySymbolResolver.chargeBadgeSymbolName(for: state) {
                XCTAssertNotNil(
                    NSImage(systemSymbolName: badge, accessibilityDescription: nil),
                    "Badge SF Symbol \(badge) must exist on macOS"
                )
            }
        }

        for source in [BatteryPowerSource.ac, .battery, .unknown] {
            for state in states {
                let icon = BatterySymbolResolver.powerSourceSymbolName(for: source, chargeState: state)
                XCTAssertNotNil(
                    NSImage(systemSymbolName: icon, accessibilityDescription: nil),
                    "Power source SF Symbol \(icon) must exist on macOS"
                )
            }
        }
    }

    func testBatteryViewModelTracksActiveSamplingState() async {
        let settings = isolatedSettings()
        let viewModel = BatteryViewModel(
            settings: settings,
            sampler: {
                BatterySnapshot(
                    availability: .available,
                    level: 0.72,
                    chargeState: .charging,
                    powerSource: .ac
                )
            },
            sleeper: { _ in try await Task.sleep(for: .seconds(60)) }
        )

        XCTAssertFalse(viewModel.isSampling)
        viewModel.startSampling()
        XCTAssertTrue(viewModel.isSampling)
        for _ in 0..<200 where viewModel.lastNumericSampleAt == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(viewModel.snapshot.chargeState, .charging)

        viewModel.stopSampling()
        XCTAssertFalse(viewModel.isSampling)
        XCTAssertEqual(viewModel.snapshot.chargeState, .charging)
    }

    func testLiveProvidersReturnInternallyConsistentSnapshots() {
        let gpu = GPUProvider.sample()
        if gpu.availability == .available {
            XCTAssertFalse(gpu.devices.isEmpty)
        } else {
            XCTAssertTrue(gpu.devices.isEmpty)
            XCTAssertNil(gpu.usage)
        }
        if let usage = gpu.usage {
            XCTAssertTrue((0...1).contains(usage))
        }

        let battery = BatteryProvider.sample()
        if battery.availability == .available {
            if let level = battery.level {
                XCTAssertTrue((0...1).contains(level))
            }
        } else {
            XCTAssertNil(battery.level)
        }

        print(
            "Live GPU devices=\(gpu.devices.map(\.name)), usage=\(String(describing: gpu.usage)); "
                + "battery=\(battery.availability), level=\(String(describing: battery.level))"
        )
    }

    private func isolatedSettings() -> Settings {
        let suiteName = "LynxBarTests.GPUBatteryViewModel.\(UUID().uuidString)"
        return Settings(defaults: UserDefaults(suiteName: suiteName)!)
    }
}
