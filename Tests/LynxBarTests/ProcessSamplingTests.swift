import XCTest
@testable import LynxBar

final class ProcessSamplingTests: XCTestCase {
    func testFirstSampleHasNoBaselineAndYieldsUnknownUsage() {
        let usage = ProcessProvider.cpuUsage(
            current: 900_000_000_000,
            previous: nil,
            elapsed: 2,
            cores: 8
        )
        XCTAssertNil(usage, "无基线时必须是未知，不能把进程生命周期总时长当作本次占用")
    }

    func testSecondSampleComputesDeltaAgainstMeasuredElapsed() {
        // 8 核、2 秒窗口 => 满载分母为 16e9 ns。用掉 4e9 ns 即 25%。
        let usage = ProcessProvider.cpuUsage(
            current: 5_000_000_000,
            previous: 1_000_000_000,
            elapsed: 2,
            cores: 8
        )
        XCTAssertEqual(try XCTUnwrap(usage), 0.25, accuracy: 0.0001)
    }

    func testMeasuredElapsedIsUsedInsteadOfConfiguredInterval() {
        // 同样的 tick 差，实测经过 2.4 秒时占用应低于按 2.0 秒计算的结果。
        let assumed = ProcessProvider.cpuUsage(
            current: 5_000_000_000, previous: 1_000_000_000, elapsed: 2.0, cores: 8
        )
        let measured = ProcessProvider.cpuUsage(
            current: 5_000_000_000, previous: 1_000_000_000, elapsed: 2.4, cores: 8
        )
        XCTAssertLessThan(try XCTUnwrap(measured), try XCTUnwrap(assumed))
    }

    func testCounterGoingBackwardsYieldsZeroNotNegative() {
        let usage = ProcessProvider.cpuUsage(
            current: 1_000_000_000,
            previous: 5_000_000_000,
            elapsed: 2,
            cores: 8
        )
        XCTAssertEqual(try XCTUnwrap(usage), 0, accuracy: 0.0001)
    }

    func testNonPositiveElapsedYieldsUnknown() {
        XCTAssertNil(ProcessProvider.cpuUsage(
            current: 5_000_000_000, previous: 1_000_000_000, elapsed: 0, cores: 8
        ))
        XCTAssertNil(ProcessProvider.cpuUsage(
            current: 5_000_000_000, previous: 1_000_000_000, elapsed: -1, cores: 8
        ))
    }

    func testUsageIsClampedToOne() {
        let usage = ProcessProvider.cpuUsage(
            current: 999_000_000_000, previous: 0, elapsed: 2, cores: 8
        )
        XCTAssertEqual(try XCTUnwrap(usage), 1.0, accuracy: 0.0001)
    }

    func testRecycledPIDIsTreatedAsUnknownNotIdle() {
        // 同一个 pid，但 start time 不同 —— 是另一个进程，旧基线不适用。
        let old = ProcessProvider.ProcessIdentity(pid: 501, startTime: 1_785_000_000)
        let new = ProcessProvider.ProcessIdentity(pid: 501, startTime: 1_785_999_999)
        let baseline: [ProcessProvider.ProcessIdentity: UInt64] = [old: 900_000_000_000]

        let usage = ProcessProvider.cpuUsage(
            current: 1_000_000,
            previous: baseline[new],
            elapsed: 2,
            cores: 8
        )
        XCTAssertNil(usage, "pid 复用后必须是未知，不能因为 current < previous 就报 0%")
    }

    func testSamePIDWithSameStartTimeKeepsItsBaseline() {
        let identity = ProcessProvider.ProcessIdentity(pid: 501, startTime: 1_785_000_000)
        let baseline: [ProcessProvider.ProcessIdentity: UInt64] = [identity: 1_000_000_000]

        let usage = ProcessProvider.cpuUsage(
            current: 5_000_000_000,
            previous: baseline[identity],
            elapsed: 2,
            cores: 8
        )
        XCTAssertEqual(try XCTUnwrap(usage), 0.25, accuracy: 0.0001)
    }

    func testIdentityDistinguishesOnStartTimeAlone() {
        let a = ProcessProvider.ProcessIdentity(pid: 501, startTime: 1)
        let b = ProcessProvider.ProcessIdentity(pid: 501, startTime: 2)
        XCTAssertNotEqual(a, b)
        XCTAssertNotEqual(a.hashValue, b.hashValue)
    }

    func testPIDBufferCapacityAddsHeadroomAndRejectsNonPositiveEstimates() {
        XCTAssertEqual(ProcessProvider.pidBufferCapacity(estimatedCount: 0), 0)
        XCTAssertEqual(ProcessProvider.pidBufferCapacity(estimatedCount: -5), 0)
        XCTAssertEqual(
            ProcessProvider.pidBufferCapacity(estimatedCount: 600),
            600 + ProcessProvider.pidBufferHeadroom
        )
    }

    func testPIDBufferByteSizeScalesByInt32StrideAndSaturatesSafely() {
        XCTAssertEqual(ProcessProvider.pidBufferByteSize(slotCount: 0), 0)
        XCTAssertEqual(ProcessProvider.pidBufferByteSize(slotCount: -10), 0)
        XCTAssertEqual(
            ProcessProvider.pidBufferByteSize(slotCount: 664),
            Int32(664 * MemoryLayout<Int32>.stride)
        )
        let saturated = ProcessProvider.pidBufferByteSize(slotCount: Int.max)
        XCTAssertGreaterThan(saturated, 0)
        XCTAssertEqual(Int(saturated) % MemoryLayout<Int32>.stride, 0)
    }

    func testBoundedPIDCountClampsNegativeAndOverflowWrittenCounts() {
        XCTAssertEqual(ProcessProvider.boundedPIDCount(written: -1, capacity: 100), 0)
        XCTAssertEqual(ProcessProvider.boundedPIDCount(written: 0, capacity: 100), 0)
        XCTAssertEqual(ProcessProvider.boundedPIDCount(written: 50, capacity: 0), 0)
        XCTAssertEqual(ProcessProvider.boundedPIDCount(written: 80, capacity: 100), 80)
        XCTAssertEqual(ProcessProvider.boundedPIDCount(written: 150, capacity: 100), 100)
    }

    func testMachTicksToNanosecondsHandlesZeroDenomIdentityAndAppleSiliconRatio() {
        XCTAssertEqual(ProcessProvider.machTicksToNanoseconds(1_000, numer: 125, denom: 0), 0)
        XCTAssertEqual(ProcessProvider.machTicksToNanoseconds(0, numer: 125, denom: 3), 0)
        XCTAssertEqual(ProcessProvider.machTicksToNanoseconds(987_654, numer: 1, denom: 1), 987_654)
        // Apple Silicon 24 MHz timebase (125 / 3 ns/tick): 24_000_000 ticks == 1_000_000_000 ns (1 second).
        XCTAssertEqual(
            ProcessProvider.machTicksToNanoseconds(24_000_000, numer: 125, denom: 3),
            1_000_000_000
        )
        // Verify large non-overflowing tick counts stay exact: 300_000_000_000_000_000 / 3 * 125.
        let largeTicks: UInt64 = 300_000_000_000_000_000
        XCTAssertEqual(
            ProcessProvider.machTicksToNanoseconds(largeTicks, numer: 1, denom: 3),
            100_000_000_000_000_000
        )
    }

    func testMachTicksToNanosecondsSaturatesWithoutOverflowNearUInt64Max() {
        XCTAssertEqual(
            ProcessProvider.machTicksToNanoseconds(UInt64.max, numer: 125, denom: 3),
            UInt64.max
        )
        XCTAssertEqual(
            ProcessProvider.machTicksToNanoseconds(UInt64.max - 1, numer: UInt32.max, denom: UInt32.max - 1),
            UInt64.max
        )
        XCTAssertEqual(
            ProcessProvider.machTicksToNanoseconds(UInt64.max, numer: 1, denom: 1),
            UInt64.max
        )
    }

    func testLiveSampleIncludesCurrentProcessBeyondTruncatedQuarterBuffer() {
        let currentPID = ProcessInfo.processInfo.processIdentifier
        let result = ProcessProvider.sample(previous: [:])
        XCTAssertTrue(
            result.raw.contains(where: { $0.pid == currentPID }),
            "Live process enumeration should include the host test process itself"
        )
        XCTAssertGreaterThan(result.raw.count, 50)

        let libprocResult = ProcessProvider.sampleLibproc(previous: [:])
        XCTAssertTrue(
            libprocResult.raw.contains(where: { $0.pid == currentPID }),
            "Fallback libproc enumeration should also include the host test process itself"
        )
    }

    func testParsePSOutputHandlesPathsSpacesParensKernelTaskAndMalformedLines() {
        let output = """
          PID  %CPU    RSS COMM
            0 120.5   4096 kernel_task
           88  48.0 102400 /System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer
          412  87.6 181248 /Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/131/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)
          515  12.4   2048 /usr/local/bin/编译工具/
          600   0.0 18446744073709551615 (zsh)
          -1   10.0   1024 invalid_negative_pid
          700   NaN   1024 invalid_cpu
          701  -5.0   1024 negative_cpu
          702   1.0   bad  invalid_rss
          412  95.0 200000 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome Helper (Renderer)
        """

        let rows = ProcessProvider.parsePSOutput(output)
        XCTAssertEqual(rows.count, 5)

        XCTAssertEqual(rows[0], ProcessProvider.PSSnapshotRow(
            pid: 0, cpuPercent: 120.5, rssBytes: 4096 * 1024, name: "kernel_task"
        ))
        XCTAssertEqual(rows[1], ProcessProvider.PSSnapshotRow(
            pid: 88,
            cpuPercent: 48.0,
            rssBytes: 102400 * 1024,
            name: "WindowServer",
            executablePath: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer"
        ))
        // Duplicate PID 412 keeps latest values while preserving order.
        XCTAssertEqual(rows[2], ProcessProvider.PSSnapshotRow(
            pid: 412,
            cpuPercent: 95.0,
            rssBytes: 200000 * 1024,
            name: "Google Chrome Helper (Renderer)",
            executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome Helper (Renderer)"
        ))
        XCTAssertEqual(rows[3], ProcessProvider.PSSnapshotRow(
            pid: 515,
            cpuPercent: 12.4,
            rssBytes: 2048 * 1024,
            name: "编译工具",
            executablePath: "/usr/local/bin/编译工具"
        ))
        XCTAssertEqual(rows[4], ProcessProvider.PSSnapshotRow(
            pid: 600, cpuPercent: 0.0, rssBytes: .max, name: "(zsh)"
        ))
    }

    func testNormalizedPSCPUUsageDividesByLogicalCoresAndClamps() throws {
        XCTAssertEqual(
            try XCTUnwrap(ProcessProvider.normalizedCPUUsage(psPercent: 100.0, cores: 12)),
            1.0 / 12.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(ProcessProvider.normalizedCPUUsage(psPercent: 600.0, cores: 12)),
            0.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(ProcessProvider.normalizedCPUUsage(psPercent: 1500.0, cores: 12)),
            1.0,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            try XCTUnwrap(ProcessProvider.normalizedCPUUsage(psPercent: 0.0, cores: 12)),
            0.0,
            accuracy: 0.0001
        )
        XCTAssertNil(ProcessProvider.normalizedCPUUsage(psPercent: -1.0, cores: 12))
        XCTAssertNil(ProcessProvider.normalizedCPUUsage(psPercent: .nan, cores: 12))
        XCTAssertNil(ProcessProvider.normalizedCPUUsage(psPercent: 50.0, cores: 0))
    }

    func testMergeCombinesPSVisibilityWithLibprocIdentityAndExactMemory() throws {
        let userIdentity = ProcessProvider.ProcessIdentity(pid: 500, startTime: 1_785_000_000)
        let userKernelID = ProcessKernelIdentity(
            pid: 500,
            startTime: ProcessStartTime(seconds: 1_785_000_000, microseconds: 123_456),
            ownerUID: 501,
            parentPID: 1,
            name: "Google Chrome Helper (Aperitif"
        )
        let libprocUserRow = ProcessProvider.RawProcess(
            identity: userIdentity,
            name: "Google Chrome Helper (Aperitif",
            cpuTimeNs: 9_000_000_000,
            prevCpuTimeNs: 8_000_000_000,
            memoryBytes: 256_000_123,
            actionIdentity: userKernelID
        )
        let rootIdentity = ProcessProvider.ProcessIdentity(pid: 88, startTime: 1_784_000_000)
        let rootKernelID = ProcessKernelIdentity(
            pid: 88,
            startTime: ProcessStartTime(seconds: 1_784_000_000, microseconds: 0),
            ownerUID: 0,
            parentPID: 1,
            name: "WindowServer"
        )

        var lookedUpPIDs: [Int32] = []
        let psRows = [
            ProcessProvider.PSSnapshotRow(pid: 0, cpuPercent: 240.0, rssBytes: 10_240, name: "kernel_task"),
            ProcessProvider.PSSnapshotRow(pid: 88, cpuPercent: 120.0, rssBytes: 512 * 1024 * 1024, name: "WindowServer"),
            ProcessProvider.PSSnapshotRow(
                pid: 500,
                cpuPercent: 96.0,
                rssBytes: 250 * 1024 * 1024,
                name: "Google Chrome Helper (Renderer)"
            ),
        ]

        let merged = ProcessProvider.merge(
            psRows: psRows,
            libprocSample: (raw: [libprocUserRow], cpuTimes: [userIdentity: 9_000_000_000]),
            cores: 12,
            bsdMetadataLookup: { pid in
                lookedUpPIDs.append(pid)
                return pid == 88 ? (rootIdentity, rootKernelID) : nil
            }
        )

        XCTAssertEqual(merged.cpuTimes[userIdentity], 9_000_000_000, "Must retain libproc cpuTimes for fallback")
        XCTAssertEqual(lookedUpPIDs, [88], "Should skip PID 0 and already-known libproc PIDs")
        XCTAssertEqual(merged.raw.count, 3)

        let kernel = merged.raw[0]
        XCTAssertEqual(kernel.pid, 0)
        XCTAssertNil(kernel.identity)
        XCTAssertNil(kernel.actionIdentity)
        XCTAssertEqual(try XCTUnwrap(kernel.instantCPUUsage), 240.0 / 1200.0, accuracy: 0.0001)
        XCTAssertEqual(kernel.memoryBytes, 10_240)

        let rootProc = merged.raw[1]
        XCTAssertEqual(rootProc.pid, 88)
        XCTAssertEqual(rootProc.identity, rootIdentity)
        XCTAssertEqual(rootProc.actionIdentity?.ownerUID, 0)
        XCTAssertEqual(try XCTUnwrap(rootProc.instantCPUUsage), 120.0 / 1200.0, accuracy: 0.0001)
        XCTAssertEqual(rootProc.memoryBytes, 512 * 1024 * 1024)

        let userProc = merged.raw[2]
        XCTAssertEqual(userProc.pid, 500)
        XCTAssertEqual(userProc.identity, userIdentity)
        XCTAssertEqual(userProc.actionIdentity, userKernelID)
        XCTAssertEqual(userProc.name, "Google Chrome Helper (Renderer)", "Prefer untruncated ps basename")
        XCTAssertEqual(userProc.memoryBytes, 256_000_123, "Prefer exact libproc resident size")
        XCTAssertEqual(try XCTUnwrap(userProc.instantCPUUsage), 96.0 / 1200.0, accuracy: 0.0001)
    }

    func testResolvedCPUUsagePrefersInstantUsageAndFallsBackToLibprocDelta() throws {
        let shortLived = ProcessProvider.RawProcess(
            pid: 901,
            identity: nil,
            name: "swift-frontend",
            cpuTimeNs: 0,
            prevCpuTimeNs: nil,
            memoryBytes: 64 * 1024 * 1024,
            instantCPUUsage: 0.15
        )
        XCTAssertEqual(
            try XCTUnwrap(ProcessProvider.resolvedCPUUsage(for: shortLived, elapsed: 0, cores: 12)),
            0.15,
            accuracy: 0.0001,
            "Instant ps usage should appear immediately on first frame without waiting for a second sample"
        )

        let libprocFallback = ProcessProvider.RawProcess(
            identity: ProcessProvider.ProcessIdentity(pid: 902, startTime: 100),
            name: "fallback",
            cpuTimeNs: 5_000_000_000,
            prevCpuTimeNs: 1_000_000_000,
            memoryBytes: 1_024
        )
        XCTAssertEqual(
            try XCTUnwrap(ProcessProvider.resolvedCPUUsage(for: libprocFallback, elapsed: 2, cores: 8)),
            0.25,
            accuracy: 0.0001
        )
    }
}
