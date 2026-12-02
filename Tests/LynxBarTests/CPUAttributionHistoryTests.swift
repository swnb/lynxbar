import Foundation
import XCTest
@testable import LynxBar

/// 验证 CPU 近期大头应用归因解析、时间格式化与两层有界持久化聚合桶的行为契约。
final class CPUAttributionHistoryTests: XCTestCase {
    private let anchor = Date(timeIntervalSince1970: 2_100_000_000)

    /// 嵌套 Helper（如 Chrome/Electron Renderer Helper）必须向上归并到最外层 `.app` 宿主应用。
    func testNestedHelperProcessCollapsesToOutermostAppBundle() {
        let helperPath = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/130/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        let mainPath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

        let outerFromHelper = AppAttributionResolver.outermostAppBundlePath(forExecutablePath: helperPath)
        let outerFromMain = AppAttributionResolver.outermostAppBundlePath(forExecutablePath: mainPath)
        XCTAssertEqual(outerFromHelper, "/Applications/Google Chrome.app")
        XCTAssertEqual(outerFromMain, "/Applications/Google Chrome.app")

        let stubMeta: (String) -> AppBundleMetadata = { path in
            XCTAssertEqual(path, "/Applications/Google Chrome.app")
            return AppBundleMetadata(bundleIdentifier: "com.google.Chrome", displayName: "Google Chrome")
        }

        let helperIdentity = AppAttributionResolver.resolve(
            executablePath: helperPath,
            processName: "Google Chrome Helper (Renderer)",
            ownerUID: 501,
            bundleMetadataProvider: stubMeta
        )
        let mainIdentity = AppAttributionResolver.resolve(
            executablePath: mainPath,
            processName: "Google Chrome",
            ownerUID: 501,
            bundleMetadataProvider: stubMeta
        )

        XCTAssertEqual(helperIdentity.key, mainIdentity.key)
        XCTAssertEqual(helperIdentity.key, AppAttributionKey(rawKey: "bundle:com.google.chrome", kind: .application))
        XCTAssertEqual(helperIdentity.displayName, "Google Chrome")
        XCTAssertEqual(helperIdentity.bundlePath, "/Applications/Google Chrome.app")
    }

    /// 普通路径中不含 `Contents` 的 `.app` 目录不能被误判为 macOS 应用包；CLI 工具按规范化路径归因。
    func testCommandLineToolAndSystemDaemonAttributionBoundaries() {
        let nonBundleToolPath = "/Users/dev/my.app/bin/rustc"
        XCTAssertNil(AppAttributionResolver.outermostAppBundlePath(forExecutablePath: nonBundleToolPath))

        let cliIdentity = AppAttributionResolver.resolve(
            executablePath: nonBundleToolPath,
            processName: "rustc",
            ownerUID: 501
        )
        XCTAssertEqual(cliIdentity.key, AppAttributionKey(rawKey: "exec:/Users/dev/my.app/bin/rustc", kind: .commandLine))
        XCTAssertEqual(cliIdentity.displayName, "rustc")
        XCTAssertNil(cliIdentity.bundlePath)

        let rootDaemon = AppAttributionResolver.resolve(
            executablePath: "/System/Library/CoreServices/WindowServer",
            processName: "WindowServer",
            ownerUID: 88
        )
        XCTAssertEqual(rootDaemon.key, AppAttributionKey(rawKey: "proc:windowserver", kind: .systemDaemon))
        XCTAssertEqual(rootDaemon.displayName, "WindowServer")

        let unprivilegedNoPath = AppAttributionResolver.resolve(
            executablePath: nil,
            processName: "kernel_task",
            ownerUID: nil
        )
        XCTAssertEqual(unprivilegedNoPath.key, AppAttributionKey(rawKey: "proc:kernel_task", kind: .systemDaemon))
    }

    /// 累计 CPU 时间格式化须覆盖零值、非法值、亚秒、秒、分与小时边界。
    func testCPUTimeFormatterHandlesAllRanges() {
        XCTAssertEqual(Formatters.cpuTime(-5), "0s")
        XCTAssertEqual(Formatters.cpuTime(.nan), "0s")
        XCTAssertEqual(Formatters.cpuTime(0), "0s")
        XCTAssertEqual(Formatters.cpuTime(0.4), "<1s")
        XCTAssertEqual(Formatters.cpuTime(42), "42s")
        XCTAssertEqual(Formatters.cpuTime(120), "2m")
        XCTAssertEqual(Formatters.cpuTime(860), "14m 20s")
        XCTAssertEqual(Formatters.cpuTime(7_200), "2h")
        XCTAssertEqual(Formatters.cpuTime(8_100), "2h 15m")
    }

    /// 部分观测窗口的 `windowAverageRatio` 分母必须使用实际观测时长，绝不将未采样空白期稀释成 0。
    func testPartialWindowUsesObservedDurationDenominatorWithoutDilution() {
        var archive = MetricHistoryArchive()
        let chromeKey = AppAttributionKey(rawKey: "bundle:com.google.chrome", kind: .application)
        let rustKey = AppAttributionKey(rawKey: "exec:/usr/local/bin/rustc", kind: .commandLine)

        // 在 1 小时窗口内仅实际观测 10 分钟（10 个 60 秒步长），10 核机器：
        // Chrome 每 60s 消耗 120 CPU-s（占整机 20%）；rustc 每 60s 消耗 60 CPU-s（占整机 10%）。
        for step in 0..<10 {
            let end = anchor.addingTimeInterval(-Double(9 - step) * 60)
            let start = end.addingTimeInterval(-60)
            let chromeNs: UInt64 = 120 * 1_000_000_000
            let rustNs: UInt64 = 60 * 1_000_000_000
            archive.recordCPUAttribution(
                CPUAttributionDelta(
                    start: start,
                    end: end,
                    logicalCores: 10,
                    contributions: [
                        AppCPUDeltaContribution(
                            key: chromeKey,
                            displayName: "Google Chrome",
                            bundlePath: "/Applications/Google Chrome.app",
                            cpuTimeNs: chromeNs,
                            instantRatio: 0.28,
                            processCount: 12
                        ),
                        AppCPUDeltaContribution(
                            key: rustKey,
                            displayName: "rustc",
                            bundlePath: nil,
                            cpuTimeNs: rustNs,
                            instantRatio: 0.14,
                            processCount: 4
                        ),
                    ],
                    totalTrackedCPUTimeNs: chromeNs + rustNs
                )
            )
        }

        let ranking = archive.queryCPUAttribution(range: .hour, now: anchor, limit: 10)
        XCTAssertEqual(ranking.status, .partial)
        XCTAssertEqual(ranking.observedDuration, 600, accuracy: 0.01)
        XCTAssertEqual(ranking.entries.count, 2)

        let first = ranking.entries[0]
        XCTAssertEqual(first.key, chromeKey)
        XCTAssertEqual(first.cpuSeconds, 1_200, accuracy: 0.01)
        // 1200 CPU-s / (600s * 10 cores) = 0.20（若误用 3600s 分母会错误稀释成 0.033）
        XCTAssertEqual(first.windowAverageRatio, 0.20, accuracy: 0.001)
        XCTAssertEqual(first.shareOfTotalCPU, 2.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(first.peakRatio, 0.28, accuracy: 0.001)
        XCTAssertEqual(first.maxProcessCount, 12)

        let second = ranking.entries[1]
        XCTAssertEqual(second.key, rustKey)
        XCTAssertEqual(second.cpuSeconds, 600, accuracy: 0.01)
        XCTAssertEqual(second.windowAverageRatio, 0.10, accuracy: 0.001)
        XCTAssertEqual(second.shareOfTotalCPU, 1.0 / 3.0, accuracy: 0.001)
    }

    /// 每桶超出 Top-16 的长尾进程必须计入 `otherCPUTimeNs`，既保容量有界又不丢失总消耗分母。
    func testPerBucketTopKCapSpillsOverflowIntoOtherWithoutLosingShareAccuracy() {
        var archive = MetricHistoryArchive()
        let start = anchor.addingTimeInterval(-30)
        var contributions: [AppCPUDeltaContribution] = []
        var totalNs: UInt64 = 0

        for idx in 1...24 {
            let cpuNs = UInt64(idx) * 1_000_000_000
            totalNs += cpuNs
            contributions.append(
                AppCPUDeltaContribution(
                    key: AppAttributionKey(rawKey: "exec:/bin/tool-\(idx)", kind: .commandLine),
                    displayName: "tool-\(idx)",
                    bundlePath: nil,
                    cpuTimeNs: cpuNs,
                    instantRatio: 0.05,
                    processCount: 1
                )
            )
        }

        archive.recordCPUAttribution(
            CPUAttributionDelta(
                start: start,
                end: anchor,
                logicalCores: 8,
                contributions: contributions,
                totalTrackedCPUTimeNs: totalNs
            )
        )

        let ranking = archive.queryCPUAttribution(range: .hour, now: anchor, limit: 24)
        XCTAssertEqual(ranking.entries.count, MetricHistoryArchive.cpuAttributionTopKPerBucket)
        XCTAssertEqual(ranking.entries.first?.displayName, "tool-24")
        // 被裁切的 tool-1...tool-8 合计 (1+2+...+8) = 36 CPU-s
        XCTAssertEqual(ranking.otherCPUSeconds, 36, accuracy: 0.001)
        // tool-24 占比 = 24 / (24*25/2) = 24 / 300 = 0.08
        XCTAssertEqual(ranking.entries[0].shareOfTotalCPU, 24.0 / 300.0, accuracy: 0.0001)
    }

    /// 两层持久化归因桶必须按 1 小时（1m 桶）与 24 小时（5m 桶）严格有界裁剪。
    func testPersistedAttributionBucketsStayStrictlyBoundedOverThirtyHours() {
        var archive = MetricHistoryArchive()
        let key = AppAttributionKey(rawKey: "bundle:com.apple.dt.xcode", kind: .application)

        for minute in 0..<(30 * 60) {
            let end = anchor.addingTimeInterval(Double(minute) * 60)
            let start = end.addingTimeInterval(-60)
            archive.recordCPUAttribution(
                CPUAttributionDelta(
                    start: start,
                    end: end,
                    logicalCores: 12,
                    contributions: [
                        AppCPUDeltaContribution(
                            key: key,
                            displayName: "Xcode",
                            bundlePath: "/Applications/Xcode.app",
                            cpuTimeNs: 10 * 1_000_000_000,
                            instantRatio: 0.1,
                            processCount: 3
                        ),
                    ],
                    totalTrackedCPUTimeNs: 10 * 1_000_000_000
                )
            )
        }

        XCTAssertLessThanOrEqual(archive.persistedCPUAttribution1mBucketCount(), 61)
        XCTAssertLessThanOrEqual(archive.persistedCPUAttribution5mBucketCount(), 289)

        let finalNow = anchor.addingTimeInterval(Double(30 * 60 - 1) * 60)
        let dayRanking = archive.queryCPUAttribution(range: .day, now: finalNow, limit: 10)
        XCTAssertEqual(dayRanking.status, .complete)
        XCTAssertEqual(dayRanking.observedDuration, HistoryRange.day.duration, accuracy: 0.1)
    }

    /// `1m` 实时归因不落盘，持久化归因可完整经过 `MetricHistoryStore` binary plist 往返恢复，且兼容无归因字段的旧版 v2 归档。
    func testStorePersistenceRoundTripAndLegacySchemaTwoCompatibility() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("history-v3.plist")

        let writer = MetricHistoryStore(fileURL: fileURL)
        await writer.load()
        let key = AppAttributionKey(rawKey: "bundle:com.microsoft.vscode", kind: .application)
        await writer.recordCPUAttribution(
            CPUAttributionDelta(
                start: anchor.addingTimeInterval(-30),
                end: anchor,
                logicalCores: 10,
                contributions: [
                    AppCPUDeltaContribution(
                        key: key,
                        displayName: "Visual Studio Code",
                        bundlePath: "/Applications/Visual Studio Code.app",
                        cpuTimeNs: 45 * 1_000_000_000,
                        instantRatio: 0.15,
                        processCount: 8
                    ),
                ],
                totalTrackedCPUTimeNs: 45 * 1_000_000_000
            )
        )
        try await writer.flush()

        let reader = MetricHistoryStore(fileURL: fileURL)
        await reader.load()
        let liveAfterRestart = await reader.queryCPUAttribution(range: .minute, now: anchor, limit: 10)
        XCTAssertEqual(liveAfterRestart.status, .collecting)
        XCTAssertTrue(liveAfterRestart.entries.isEmpty)

        let hourAfterRestart = await reader.queryCPUAttribution(range: .hour, now: anchor, limit: 10)
        XCTAssertEqual(hourAfterRestart.status, .partial)
        XCTAssertEqual(hourAfterRestart.entries.count, 1)
        XCTAssertEqual(hourAfterRestart.entries[0].displayName, "Visual Studio Code")
        XCTAssertEqual(hourAfterRestart.entries[0].cpuSeconds, 45, accuracy: 0.01)

        // 验证旧版 schemaVersion = 2 且缺少 cpuAttribution* 字段的 JSON 归档可直接向后兼容解码。
        let legacyJSON = #"{"schemaVersion":2,"series":[]}"#
        let decodedLegacy = try JSONDecoder().decode(MetricHistoryArchive.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.queryCPUAttribution(range: .hour, now: anchor).status, .collecting)
        XCTAssertEqual(decodedLegacy.persistedCPUAttribution1mBucketCount(), 0)
        XCTAssertEqual(decodedLegacy.persistedCPUAttribution5mBucketCount(), 0)
    }

    /// 回归锁：5 分钟周期归因增量必须按时间交集比例分摊至所跨越的 1 分钟桶，防止 1h 窗口覆盖度被压低且均值虚高 5 倍。
    func testFiveMinuteCadenceDeltasProrateAcrossOneMinuteBucketsWithoutInflatingAverage() {
        var archive = MetricHistoryArchive()
        let key = AppAttributionKey(rawKey: "bundle:com.example.steady", kind: .application)
        let origin = Date(timeIntervalSince1970: 1_760_100_000) // 对齐 300s 边界
        let cores = 10

        // 连续 12 个 5 分钟增量（共 1 小时），应用持续占整机 20% CPU（每 300s 消耗 600 核秒 = 600e9 ns）。
        for step in 0..<12 {
            let start = origin.addingTimeInterval(Double(step) * 300)
            let end = start.addingTimeInterval(300)
            archive.recordCPUAttribution(
                CPUAttributionDelta(
                    start: start,
                    end: end,
                    logicalCores: cores,
                    contributions: [
                        AppCPUDeltaContribution(
                            key: key,
                            displayName: "Steady App",
                            bundlePath: "/Applications/Steady.app",
                            cpuTimeNs: 600 * 1_000_000_000,
                            instantRatio: 0.20,
                            processCount: 2
                        ),
                    ],
                    totalTrackedCPUTimeNs: 600 * 1_000_000_000
                )
            )
        }

        let queryNow = origin.addingTimeInterval(3_600)
        let ranking = archive.queryCPUAttribution(range: .hour, now: queryNow, limit: 10)
        XCTAssertEqual(ranking.status, .complete)
        XCTAssertEqual(ranking.observedDuration, 3_600, accuracy: 1.0)
        XCTAssertEqual(ranking.entries.count, 1)
        XCTAssertEqual(ranking.entries[0].windowAverageRatio, 0.20, accuracy: 0.005)
        XCTAssertEqual(ranking.entries[0].cpuSeconds, 7_200, accuracy: 1.0)
    }

    /// 回归锁：1 分钟实时查询必须按 `[now - 60, now]` 裁剪跨界增量，避免 300s 增量结束于窗口内时均值虚高。
    func testOneMinuteLiveQueryClipsStraddlingDeltaProportionally() {
        var archive = MetricHistoryArchive()
        let key = AppAttributionKey(rawKey: "bundle:com.example.clip", kind: .application)
        let now = Date(timeIntervalSince1970: 1_760_200_000)

        // 一个跨度 300s、结束于 10s 前的增量（其中仅有 50s 落在 `[now - 60, now]` 内），持续占整机 20% CPU。
        archive.recordCPUAttribution(
            CPUAttributionDelta(
                start: now.addingTimeInterval(-310),
                end: now.addingTimeInterval(-10),
                logicalCores: 10,
                contributions: [
                    AppCPUDeltaContribution(
                        key: key,
                        displayName: "Clipped App",
                        bundlePath: "/Applications/Clipped.app",
                        cpuTimeNs: 600 * 1_000_000_000,
                        instantRatio: 0.20,
                        processCount: 1
                    ),
                ],
                totalTrackedCPUTimeNs: 600 * 1_000_000_000
            )
        )

        let ranking = archive.queryCPUAttribution(range: .minute, now: now, limit: 10)
        XCTAssertEqual(ranking.observedDuration, 50, accuracy: 0.5)
        XCTAssertEqual(ranking.entries.count, 1)
        XCTAssertEqual(ranking.entries[0].windowAverageRatio, 0.20, accuracy: 0.005)
        XCTAssertEqual(ranking.entries[0].cpuSeconds, 100, accuracy: 0.5)
    }

    /// 回归锁：系统时钟回拨写入早期时间桶时，分桶数组须保持有序合并而非追加重复乱序桶；
    /// 且无 ownerUID 的系统路径进程应归类为 `.systemDaemon`。
    func testBackwardClockRollbackAndSystemPathWithoutOwnerUID() {
        var archive = MetricHistoryArchive()
        let key = AppAttributionKey(rawKey: "proc:windowserver", kind: .systemDaemon)
        let base = Date(timeIntervalSince1970: 1_760_300_000)

        for offset in [300.0, 120.0, 120.0, 360.0] {
            let start = base.addingTimeInterval(offset)
            archive.recordCPUAttribution(
                CPUAttributionDelta(
                    start: start,
                    end: start.addingTimeInterval(30),
                    logicalCores: 8,
                    contributions: [
                        AppCPUDeltaContribution(
                            key: key,
                            displayName: "WindowServer",
                            bundlePath: nil,
                            cpuTimeNs: 10_000_000_000,
                            instantRatio: 0.05,
                            processCount: 1
                        ),
                    ],
                    totalTrackedCPUTimeNs: 10_000_000_000
                )
            )
        }

        // 120s 重复两次应合并到同一桶，总计 3 个唯一 1m 桶（120 / 300 / 360）。
        XCTAssertEqual(archive.persistedCPUAttribution1mBucketCount(), 3)

        let systemIdentity = AppAttributionResolver.resolve(
            executablePath: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer",
            processName: "WindowServer",
            ownerUID: nil
        )
        XCTAssertEqual(systemIdentity.key.kind, .systemDaemon)
        XCTAssertEqual(systemIdentity.key.rawKey, "proc:windowserver")
    }
}
