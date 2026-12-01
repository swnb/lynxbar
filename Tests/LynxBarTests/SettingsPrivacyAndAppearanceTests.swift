import AppKit
import Combine
import XCTest
@testable import LynxBar

@MainActor
final class SettingsPrivacyAndAppearanceTests: XCTestCase {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suiteName = "com.swnb.LynxBarTests.privacyAppearance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    /// Verifies that `showPublicIP` defaults to `false` when `"network.showPublicIP"` is absent.
    func testShowPublicIPDefaultsToFalseWhenKeyAbsent() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(defaults.object(forKey: "network.showPublicIP"))
        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.showPublicIP)
    }

    /// Verifies that explicit stored boolean preferences for `showPublicIP` are preserved.
    func testShowPublicIPPreservesExplicitStoredValues() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: "network.showPublicIP")
        XCTAssertTrue(Settings(defaults: defaults).showPublicIP)

        defaults.set(false, forKey: "network.showPublicIP")
        let settings = Settings(defaults: defaults)
        XCTAssertFalse(settings.showPublicIP)

        settings.showPublicIP = true
        XCTAssertTrue(Settings(defaults: defaults).showPublicIP)
    }

    /// Verifies that `appearanceMode` defaults to `.system` when absent or given an unrecognized raw value.
    func testAppearanceModeDefaultsToSystemWhenAbsentOrInvalid() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(defaults.object(forKey: "general.appearanceMode"))
        XCTAssertEqual(Settings(defaults: defaults).appearanceMode, .system)

        defaults.set("sepia", forKey: "general.appearanceMode")
        XCTAssertEqual(Settings(defaults: defaults).appearanceMode, .system)
    }

    /// Verifies that updating `appearanceMode` persists across separate `Settings(defaults:)` instances.
    func testAppearanceModePersistsAcrossSettingsInstances() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        for mode in [AppAppearanceMode.dark, .light, .system] {
            settings.appearanceMode = mode
            XCTAssertEqual(Settings(defaults: defaults).appearanceMode, mode)
        }
    }

    /// Verifies that `AppAppearanceMode` maps `.system`, `.dark`, and `.light` to the expected AppKit appearances.
    func testAppAppearanceModeNSAppearanceMapping() {
        XCTAssertEqual(AppAppearanceMode.allCases, [.system, .dark, .light])
        XCTAssertNil(AppAppearanceMode.system.appearanceName)
        XCTAssertNil(AppAppearanceMode.system.nsAppearance)
        XCTAssertEqual(AppAppearanceMode.dark.appearanceName, .darkAqua)
        XCTAssertEqual(AppAppearanceMode.dark.nsAppearance?.name, .darkAqua)
        XCTAssertEqual(AppAppearanceMode.light.appearanceName, .aqua)
        XCTAssertEqual(AppAppearanceMode.light.nsAppearance?.name, .aqua)
    }

    /// Verifies that `aiUsageEnabled` defaults to `false` and preserves explicit stored values.
    func testAIUsageEnabledDefaultsToFalseAndPreservesExplicitValues() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(defaults.object(forKey: "aiUsage.enabled"))
        XCTAssertFalse(Settings(defaults: defaults).aiUsageEnabled)

        defaults.set(true, forKey: "aiUsage.enabled")
        XCTAssertTrue(Settings(defaults: defaults).aiUsageEnabled)

        defaults.set(false, forKey: "aiUsage.enabled")
        XCTAssertFalse(Settings(defaults: defaults).aiUsageEnabled)
    }

    /// Verifies that `aiQuotaDisplayStyle` defaults to `.remaining` and persists updates.
    func testAIQuotaDisplayStyleDefaultsToRemainingAndPersists() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(defaults.object(forKey: "aiUsage.displayStyle"))
        XCTAssertEqual(Settings(defaults: defaults).aiQuotaDisplayStyle, .remaining)

        defaults.set("unknown-style", forKey: "aiUsage.displayStyle")
        XCTAssertEqual(Settings(defaults: defaults).aiQuotaDisplayStyle, .remaining)

        let settings = Settings(defaults: defaults)
        settings.aiQuotaDisplayStyle = .used
        XCTAssertEqual(Settings(defaults: defaults).aiQuotaDisplayStyle, .used)
        settings.aiQuotaDisplayStyle = .remaining
        XCTAssertEqual(Settings(defaults: defaults).aiQuotaDisplayStyle, .remaining)
    }

    /// Verifies that `aiUsageSectionVisible` defaults to `true` and preserves explicit stored values.
    func testAIUsageSectionVisibleDefaultsToTrueAndPreservesExplicitValues() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(defaults.object(forKey: "module.aiUsage.visible"))
        XCTAssertTrue(Settings(defaults: defaults).aiUsageSectionVisible)

        let settings = Settings(defaults: defaults)
        settings.aiUsageSectionVisible = false
        XCTAssertFalse(Settings(defaults: defaults).aiUsageSectionVisible)
    }

    /// Verifies that `updateInterval` validates persisted and assigned values via `SamplingPolicy.liveInterval`
    /// without double-emitting its publisher.
    func testUpdateIntervalValidatesOnLoadAndWriteWithSinglePublication() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(0.0, forKey: "updateInterval")
        XCTAssertEqual(Settings(defaults: defaults).updateInterval, 2.0)

        defaults.set(-5.0, forKey: "updateInterval")
        XCTAssertEqual(Settings(defaults: defaults).updateInterval, 2.0)

        defaults.set(10.0, forKey: "updateInterval")
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.updateInterval, 10.0)

        var emitted: [TimeInterval] = []
        let cancellable = settings.$updateInterval.dropFirst().sink { emitted.append($0) }
        defer { cancellable.cancel() }

        settings.updateInterval = 99.0
        XCTAssertEqual(settings.updateInterval, 2.0)
        XCTAssertEqual(emitted, [2.0])
        XCTAssertEqual(defaults.double(forKey: "updateInterval"), 2.0)

        settings.updateInterval = 5.0
        XCTAssertEqual(settings.updateInterval, 5.0)
        XCTAssertEqual(emitted, [2.0, 5.0])
        XCTAssertEqual(Settings(defaults: defaults).updateInterval, 5.0)
    }

    /// Verifies that `processTopN` clamps out-of-range values to `5...20` on load and write with single emission.
    func testProcessTopNClampsToValidRangeOnLoadAndWrite() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(0, forKey: "process.topN")
        XCTAssertEqual(Settings(defaults: defaults).processTopN, 5)

        defaults.set(-10, forKey: "process.topN")
        XCTAssertEqual(Settings(defaults: defaults).processTopN, 5)

        defaults.set(100, forKey: "process.topN")
        XCTAssertEqual(Settings(defaults: defaults).processTopN, 20)

        defaults.set(15, forKey: "process.topN")
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.processTopN, 15)

        var emitted: [Int] = []
        let cancellable = settings.$processTopN.dropFirst().sink { emitted.append($0) }
        defer { cancellable.cancel() }

        settings.processTopN = 999
        XCTAssertEqual(settings.processTopN, 20)
        XCTAssertEqual(emitted, [20])
        XCTAssertEqual(defaults.integer(forKey: "process.topN"), 20)
    }

    /// Verifies that `menuBarSlots` normalizes duplicates/overflow before publishing without double-emission.
    func testMenuBarSlotsNormalizesBeforePublishingWithoutDoubleEmission() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = Settings(defaults: defaults)
        var emitted: [[MenuBarStatusSlot]] = []
        let cancellable = settings.$menuBarSlots.dropFirst().sink { emitted.append($0) }
        defer { cancellable.cancel() }

        settings.menuBarSlots = [.cpu, .cpu, .gpu, .memory, .disk]
        XCTAssertEqual(settings.menuBarSlots, [.cpu, .gpu, .memory])
        XCTAssertEqual(emitted, [[.cpu, .gpu, .memory]])
        XCTAssertEqual(defaults.stringArray(forKey: "menuBar.slots"), ["cpu", "gpu", "memory"])
    }

    /// 验证 `cpuAttributionInterval` 默认为 `.thirtySeconds`，非法值回落默认档位，合法修改可持久化且仅广播一次。
    func testCPUAttributionIntervalDefaultsValidatesAndPersists() {
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(Settings(defaults: defaults).cpuAttributionInterval, .thirtySeconds)

        defaults.set(999.0, forKey: "scheduledRefresh.cpuAttributionInterval")
        XCTAssertEqual(Settings(defaults: defaults).cpuAttributionInterval, .thirtySeconds)

        let settings = Settings(defaults: defaults)
        var emitted: [ScheduledRefreshInterval] = []
        let cancellable = settings.$cpuAttributionInterval.dropFirst().sink { emitted.append($0) }
        defer { cancellable.cancel() }

        settings.cpuAttributionInterval = .oneHour // 不在允许列表内
        XCTAssertEqual(settings.cpuAttributionInterval, .thirtySeconds)
        XCTAssertEqual(emitted, [.thirtySeconds])

        settings.cpuAttributionInterval = .oneMinute
        XCTAssertEqual(Settings(defaults: defaults).cpuAttributionInterval, .oneMinute)
        XCTAssertEqual(emitted, [.thirtySeconds, .oneMinute])

        settings.cpuAttributionInterval = .off
        XCTAssertEqual(Settings(defaults: defaults).cpuAttributionInterval, .off)
        XCTAssertEqual(emitted, [.thirtySeconds, .oneMinute, .off])
    }

    /// 验证 `en.lproj` 与 `zh-Hans.lproj` 两份 `Localizable.strings` 可被系统解析且键集合完全一致。
    func testEnglishAndChineseLocalizableStringsHaveFullKeyParity() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let enURL = repoRoot.appendingPathComponent("Sources/LynxBar/Resources/en.lproj/Localizable.strings")
        let zhURL = repoRoot.appendingPathComponent("Sources/LynxBar/Resources/zh-Hans.lproj/Localizable.strings")

        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enURL) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: zhURL) as? [String: String])

        let enKeys = Set(enDict.keys)
        let zhKeys = Set(zhDict.keys)
        XCTAssertEqual(enKeys.subtracting(zhKeys), [], "Missing keys in zh-Hans.lproj/Localizable.strings")
        XCTAssertEqual(zhKeys.subtracting(enKeys), [], "Missing keys in en.lproj/Localizable.strings")
        XCTAssertTrue(enKeys.contains("CPU top apps history"))
        XCTAssertTrue(enKeys.contains("Enable Show public IP in Privacy"))
        XCTAssertTrue(enKeys.contains("Recent top apps"))
        XCTAssertTrue(enKeys.contains("Ethernet"))
    }
}
