import AppKit
import Combine
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

@MainActor
final class SettingsGovernanceTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "LynxBarTests.SettingsGovernance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    func testMetricHistoryStoreStatsExportJSONAndClearAll() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarHistoryGovTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let fileURL = directory.appendingPathComponent("history-v3.plist")
        let store = MetricHistoryStore(fileURL: fileURL)
        await store.load()

        let anchor = Date(timeIntervalSince1970: 1_760_950_000)
        await store.record(.cpuUsage, value: 0.42, at: anchor.addingTimeInterval(-600))
        await store.record(.gpuUsage, value: 0.55, at: anchor)
        await store.recordDiskTransfer(DiskTransferDelta(
            start: anchor.addingTimeInterval(-2),
            end: anchor,
            readBytes: 2_048,
            writeBytes: 4_096
        ))
        await store.recordCPUAttribution(CPUAttributionDelta(
            start: anchor.addingTimeInterval(-30),
            end: anchor,
            logicalCores: 8,
            contributions: [
                AppCPUDeltaContribution(
                    key: AppAttributionKey(rawKey: "bundle:com.example.secretapp", kind: .application),
                    displayName: "SecretApp",
                    bundlePath: "/Users/alice/Applications/SecretApp.app",
                    cpuTimeNs: 12_000_000_000,
                    instantRatio: 0.25,
                    processCount: 2
                ),
                AppCPUDeltaContribution(
                    key: AppAttributionKey(rawKey: "exec:/Users/alice/private-bin/mytool", kind: .commandLine),
                    displayName: "mytool",
                    bundlePath: nil,
                    cpuTimeNs: 4_000_000_000,
                    instantRatio: 0.10,
                    processCount: 1
                ),
            ],
            totalTrackedCPUTimeNs: 16_000_000_000
        ))
        try await store.flush()

        let populatedStats = await store.storageStats()
        XCTAssertEqual(populatedStats.fileURL, fileURL)
        XCTAssertGreaterThan(try XCTUnwrap(populatedStats.fileSizeBytes), 0)
        XCTAssertGreaterThan(populatedStats.seriesBucketCount, 0)
        XCTAssertEqual(populatedStats.transferBucketCount, 1)
        XCTAssertGreaterThan(populatedStats.cpuAttributionBucketCount, 0)
        XCTAssertNotNil(populatedStats.oldestSampleAt)
        XCTAssertNotNil(populatedStats.newestSampleAt)

        // Export JSON must be valid JSON and must not leak local user filesystem paths
        let jsonData = try await store.exportJSONData(exportedAt: anchor, appVersion: "1.0.0-test")
        let jsonText = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertFalse(jsonText.contains(directory.path), "Exported JSON must not leak local host directory paths")
        XCTAssertFalse(jsonText.contains("/Users/alice"), "Exported JSON must strip host home paths from CPU attribution entries")
        XCTAssertFalse(jsonText.contains("bundlePath"), "Exported JSON must omit local bundlePath fields")
        XCTAssertTrue(jsonText.contains("exec:mytool"), "Exported JSON should keep sanitized executable basename")
        XCTAssertTrue(jsonText.contains("SecretApp"))
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(parsed["schemaVersion"] as? Int, 2)
        XCTAssertEqual(parsed["appVersion"] as? String, "1.0.0-test")
        XCTAssertEqual(parsed["transferBucketCount"] as? Int, 1)
        XCTAssertGreaterThan(parsed["cpuAttributionBucketCount"] as? Int ?? 0, 0)
        XCTAssertNotNil(parsed["archive"])

        // Clear removes both in-memory buckets and disk file cleanly
        try await store.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        let clearedStats = await store.storageStats()
        XCTAssertNil(clearedStats.fileSizeBytes)
        XCTAssertEqual(clearedStats.totalBucketCount, 0)

        // Calling clearAll again on an already-missing file must succeed idempotently
        try await store.clearAll()
    }

    func testSettingsResetToDefaultsRestoresAllPreferencesWithoutTouchingHistory() {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)

        settings.menuBarDisplayMode = .focus
        settings.menuBarSlots = [.aiUsage]
        settings.updateInterval = 10
        settings.cpuEnabled = false
        settings.memoryEnabled = false
        settings.diskEnabled = false
        settings.networkEnabled = false
        settings.gpuEnabled = false
        settings.batteryEnabled = false
        settings.aiUsageSectionVisible = false
        settings.diskCapacityCadence = .oneDay
        settings.standardBLEBatteryEnabled = true
        settings.pairedAppleDeviceBatteryEnabled = true
        settings.showPublicIP = true
        settings.claudeUsageEnabled = true
        settings.codexUsageEnabled = true
        settings.antigravityUsageEnabled = true
        settings.aiQuotaDisplayStyle = .used
        settings.setPinnedAIWindowID("weekly7d", for: .claude)
        settings.aiUsageRefreshInterval = .oneHour
        settings.publicIPRefreshInterval = .sixHours
        settings.batteryBackgroundRefreshInterval = .fifteenMinutes
        settings.gpuBackgroundRefreshInterval = .fifteenMinutes
        settings.cpuAttributionInterval = .off
        settings.diskActivityBackgroundInterval = .off
        settings.diskCleanupWhitelistPaths = ["/tmp/protected-cache"]
        settings.diskCleanupWorkspaceRoots = ["/tmp/workspace-a"]
        settings.processTopN = 20
        settings.appearanceMode = .dark
        settings.launchAtLogin = true

        settings.resetToDefaults(syncLaunchAtLogin: false)

        let reloaded = Settings(defaults: defaults)
        XCTAssertEqual(reloaded.menuBarDisplayMode, .compact)
        XCTAssertEqual(reloaded.menuBarSlots, MenuBarStatusSlot.recommended)
        XCTAssertEqual(reloaded.updateInterval, 2.0)
        XCTAssertTrue(reloaded.cpuEnabled)
        XCTAssertTrue(reloaded.memoryEnabled)
        XCTAssertTrue(reloaded.diskEnabled)
        XCTAssertTrue(reloaded.networkEnabled)
        XCTAssertTrue(reloaded.gpuEnabled)
        XCTAssertTrue(reloaded.batteryEnabled)
        XCTAssertTrue(reloaded.aiUsageSectionVisible)
        XCTAssertEqual(reloaded.diskCapacityCadence, .tenMinutes)
        XCTAssertFalse(reloaded.standardBLEBatteryEnabled)
        XCTAssertFalse(reloaded.pairedAppleDeviceBatteryEnabled)
        XCTAssertFalse(reloaded.showPublicIP)
        XCTAssertFalse(reloaded.claudeUsageEnabled)
        XCTAssertFalse(reloaded.codexUsageEnabled)
        XCTAssertFalse(reloaded.antigravityUsageEnabled)
        XCTAssertFalse(reloaded.aiUsageEnabled)
        XCTAssertEqual(reloaded.aiQuotaDisplayStyle, .remaining)
        XCTAssertTrue(reloaded.aiPinnedWindowIDs.isEmpty)
        XCTAssertEqual(reloaded.aiUsageRefreshInterval, ScheduledRefreshModule.aiUsage.defaultInterval)
        XCTAssertEqual(reloaded.publicIPRefreshInterval, .tenMinutes)
        XCTAssertEqual(reloaded.batteryBackgroundRefreshInterval, ScheduledRefreshModule.battery.defaultInterval)
        XCTAssertEqual(reloaded.gpuBackgroundRefreshInterval, ScheduledRefreshModule.gpu.defaultInterval)
        XCTAssertEqual(reloaded.cpuAttributionInterval, ScheduledRefreshModule.cpuAttribution.defaultInterval)
        XCTAssertEqual(reloaded.diskActivityBackgroundInterval, ScheduledRefreshModule.diskActivity.defaultInterval)
        XCTAssertTrue(reloaded.diskCleanupWhitelistPaths.isEmpty)
        XCTAssertTrue(reloaded.diskCleanupWorkspaceRoots.isEmpty)
        XCTAssertEqual(reloaded.processTopN, 10)
        XCTAssertEqual(reloaded.appearanceMode, .system)
        XCTAssertFalse(reloaded.launchAtLogin)
    }

    func testMenuBarPreviewReflectsModeSlotsAndAIPrivacyAndSettingsViewHostsCleanly() {
        let compact = SettingsMenuBarPreview.presentation(
            mode: .compact,
            slots: [.cpu, .disk, .network],
            aiQuotaDisplayStyle: .remaining,
            anyAIUsageEnabled: false,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertTrue(compact.title.contains("CPU 24%"))
        XCTAssertTrue(compact.title.contains("DSK 68%"))
        XCTAssertTrue(compact.title.contains("NET"))

        let minimal = SettingsMenuBarPreview.presentation(
            mode: .minimal,
            slots: [.cpu, .disk, .network],
            aiQuotaDisplayStyle: .remaining,
            anyAIUsageEnabled: false,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertFalse(minimal.title.contains("CPU"))

        let aiOffPreview = SettingsMenuBarPreview.presentation(
            mode: .focus,
            slots: [.aiUsage],
            aiQuotaDisplayStyle: .remaining,
            anyAIUsageEnabled: false,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertTrue(aiOffPreview.title.contains("AI —"))

        let aiOnRemaining = SettingsMenuBarPreview.presentation(
            mode: .focus,
            slots: [.aiUsage],
            aiQuotaDisplayStyle: .remaining,
            anyAIUsageEnabled: true,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertTrue(aiOnRemaining.title.contains("AI 78%"))

        let aiOnUsed = SettingsMenuBarPreview.presentation(
            mode: .focus,
            slots: [.aiUsage],
            aiQuotaDisplayStyle: .used,
            anyAIUsageEnabled: true,
            locale: Locale(identifier: "en_US")
        )
        XCTAssertTrue(aiOnUsed.title.contains("AI 22%"))

        let filename = SettingsHistoryPresentation.defaultExportFilename(
            at: Date(timeIntervalSince1970: 1_760_950_000),
            calendar: Calendar(identifier: .gregorian)
        )
        XCTAssertTrue(filename.hasPrefix("lynxbar-history-"))
        XCTAssertTrue(filename.hasSuffix(".json"))

        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        let store = MetricHistoryStore(fileURL: nil)
        let hosting = NSHostingView(
            rootView: SettingsView(settings: settings, historyStore: store)
                .frame(width: 420, height: 496)
        )
        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 496)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.width, 420)
        XCTAssertEqual(hosting.frame.height, 496)
    }

    func testExportJSONSanitizesAppPathsEmptyExecMergesCollidingBasenamesAndUsesMachineVersion() async throws {
        let store = MetricHistoryStore(fileURL: nil)
        let anchor = Date(timeIntervalSince1970: 1_760_960_000)

        await store.recordCPUAttribution(CPUAttributionDelta(
            start: anchor.addingTimeInterval(-30),
            end: anchor,
            logicalCores: 8,
            contributions: [
                AppCPUDeltaContribution(
                    key: AppAttributionKey(rawKey: "app:/users/alice/projects/client-x/build/Tool.app", kind: .application),
                    displayName: "./secret/Tool.app",
                    bundlePath: "/Users/alice/projects/client-x/build/Tool.app",
                    cpuTimeNs: 5_000_000_000,
                    instantRatio: 0.15,
                    processCount: 1
                ),
                AppCPUDeltaContribution(
                    key: AppAttributionKey(rawKey: "exec:/Users/alice/.venv/bin/python3", kind: .commandLine),
                    displayName: "python3",
                    bundlePath: nil,
                    cpuTimeNs: 3_000_000_000,
                    instantRatio: 0.10,
                    processCount: 1
                ),
                AppCPUDeltaContribution(
                    key: AppAttributionKey(rawKey: "exec:/usr/bin/python3", kind: .commandLine),
                    displayName: "python3",
                    bundlePath: nil,
                    cpuTimeNs: 4_000_000_000,
                    instantRatio: 0.20,
                    processCount: 2
                ),
                AppCPUDeltaContribution(
                    key: AppAttributionKey(rawKey: "exec:", kind: .commandLine),
                    displayName: "anon",
                    bundlePath: nil,
                    cpuTimeNs: 1_000_000_000,
                    instantRatio: 0.05,
                    processCount: 1
                ),
            ],
            totalTrackedCPUTimeNs: 13_000_000_000
        ))

        let jsonData = try await store.exportJSONData(exportedAt: anchor)
        let jsonText = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertFalse(jsonText.lowercased().contains("alice"), "Exported JSON must strip usernames from app:/exec:/bundlePath")
        XCTAssertFalse(jsonText.contains("client-x"))
        XCTAssertFalse(jsonText.contains("./secret"))
        XCTAssertFalse(jsonText.contains("bundlePath"))
        XCTAssertTrue(jsonText.contains("app:Tool.app"))
        XCTAssertTrue(jsonText.contains("exec:unknown"))

        // Verify machine-readable version (no localized "Version" / "版本" prefix)
        let parsed = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        let exportedVersion = try XCTUnwrap(parsed["appVersion"] as? String)
        XCTAssertEqual(exportedVersion, AppInfo.machineVersionString)
        XCTAssertFalse(exportedVersion.contains("Version"))
        XCTAssertFalse(exportedVersion.contains("版本"))

        // Verify colliding sanitized exec:python3 entries were merged cleanly without duplicate keys
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(MetricHistoryExportPayload.self, from: jsonData)
        let exportedRanking = decoded.archive.queryCPUAttribution(range: .hour, now: anchor, limit: 10)
        let pythonEntries = exportedRanking.entries.filter { $0.key.rawKey == "exec:python3" }
        XCTAssertEqual(pythonEntries.count, 1)
        XCTAssertEqual(try XCTUnwrap(pythonEntries.first).cpuSeconds, 7.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(pythonEntries.first).maxProcessCount, 2)
    }

    func testSettingsResetToDefaultsDisablesPrivacyAndReplacesSlotsBeforeExpandingDisplayMode() {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        settings.menuBarDisplayMode = .minimal
        settings.menuBarSlots = [.cpu, .accessoryBattery, .aiUsage]
        settings.standardBLEBatteryEnabled = true
        settings.pairedAppleDeviceBatteryEnabled = true
        settings.claudeUsageEnabled = true

        var observedForbiddenVisibleSlot = false
        var observedPrivacyStillOnWhenModeExpanded = false

        let c1 = settings.$menuBarDisplayMode.dropFirst().sink { mode in
            let visible = MenuBarConfiguration(mode: mode, slots: settings.menuBarSlots).visibleSlots
            if visible.contains(.accessoryBattery) || visible.contains(.aiUsage) {
                observedForbiddenVisibleSlot = true
            }
            if mode == .compact,
               settings.standardBLEBatteryEnabled || settings.pairedAppleDeviceBatteryEnabled || settings.anyAIUsageEnabled {
                observedPrivacyStillOnWhenModeExpanded = true
            }
        }
        let c2 = settings.$menuBarSlots.dropFirst().sink { slots in
            let visible = MenuBarConfiguration(mode: settings.menuBarDisplayMode, slots: slots).visibleSlots
            if visible.contains(.accessoryBattery) || visible.contains(.aiUsage) {
                observedForbiddenVisibleSlot = true
            }
        }
        defer {
            c1.cancel()
            c2.cancel()
        }

        settings.resetToDefaults(syncLaunchAtLogin: false)

        XCTAssertFalse(observedForbiddenVisibleSlot, "Resetting defaults must never transiently expose disabled accessory/AI slots")
        XCTAssertFalse(observedPrivacyStillOnWhenModeExpanded, "Opt-in privacy toggles must be turned off before expanding display mode")
    }

    func testViewModelsClearHistoryStateSynchronouslyClearsOverviewAndDetailHistories() async {
        let defaults = makeIsolatedDefaults()
        let settings = Settings(defaults: defaults)
        let store = MetricHistoryStore(fileURL: nil)
        let anchor = Date(timeIntervalSince1970: 1_760_970_000)

        await store.record(.cpuUsage, value: 0.40, at: anchor)
        await store.record(.memoryUsage, value: 0.55, at: anchor)
        await store.record(.memorySwapUsed, value: 1_048_576, at: anchor)
        await store.record(.networkDownload, value: 500_000, at: anchor)
        await store.record(.networkUpload, value: 100_000, at: anchor)
        await store.record(.diskCapacityUsage, value: 0.60, at: anchor)
        await store.record(.gpuUsage, value: 0.30, at: anchor)
        await store.record(.batteryLevel, value: 0.80, at: anchor)

        let cpu = CPUViewModel(settings: settings, historyStore: store)
        let memory = MemoryViewModel(settings: settings, historyStore: store, now: { anchor })
        let network = NetworkViewModel(settings: settings, historyStore: store, now: { anchor })
        let disk = DiskViewModel(settings: settings, historyStore: store, now: { anchor })
        let gpu = GPUViewModel(settings: settings, historyStore: store, now: { anchor })
        let battery = BatteryViewModel(settings: settings, historyStore: store, now: { anchor })
        let process = ProcessViewModel(settings: settings, now: { anchor }, historyStore: store)

        gpu.apply(
            GPUSnapshot(
                availability: .available,
                devices: [
                    GPUDeviceSnapshot(
                        id: 1,
                        name: "Apple M3",
                        hasUnifiedMemory: true,
                        recommendedMaxWorkingSetBytes: 8_000_000_000
                    ),
                ],
                usage: 0.30
            ),
            at: anchor
        )
        battery.apply(BatterySnapshot(availability: .available, level: 0.80), at: anchor)

        cpu.clearHistoryState()
        memory.clearHistoryState()
        network.clearHistoryState()
        disk.clearHistoryState()
        gpu.clearHistoryState()
        battery.clearHistoryState()
        process.clearHistoryState()

        XCTAssertTrue(cpu.historyResult.points.isEmpty)
        XCTAssertTrue(cpu.recentHistory.points.isEmpty)
        XCTAssertTrue(memory.historyResult.points.isEmpty)
        XCTAssertTrue(memory.swapHistoryResult.points.isEmpty)
        XCTAssertTrue(memory.recentHistory.points.isEmpty)
        XCTAssertTrue(network.downHistoryResult.points.isEmpty)
        XCTAssertTrue(network.upHistoryResult.points.isEmpty)
        XCTAssertTrue(network.downRecentHistory.points.isEmpty)
        XCTAssertTrue(network.upRecentHistory.points.isEmpty)
        XCTAssertTrue(disk.historyResult.points.isEmpty)
        XCTAssertNil(disk.capacityDeltaBytes)
        XCTAssertTrue(disk.readHistoryResult.points.isEmpty)
        XCTAssertTrue(disk.writeHistoryResult.points.isEmpty)
        XCTAssertTrue(gpu.historyResult.points.isEmpty)
        XCTAssertTrue(battery.historyResult.points.isEmpty)
        XCTAssertTrue(process.recentAppsRanking.entries.isEmpty)
    }
}
