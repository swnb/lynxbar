import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import LynxBar

/// 验证进程执行上下文（`KERN_PROCARGS2` 参数解析、`envp` 隔离红线、`PROC_PIDVNODEPATHINFO` 工作目录、
/// `CommandLineDirectoryLedger` 会话内存台账以及 6 个进程详情弹窗渲染）的完整行为契约。
@MainActor
final class ProcessExecutionContextTests: XCTestCase {
    /// 线程安全的测试时钟盒，供 `ProcessViewModel` 驱动确定性采样帧时间。
    private final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ initial: Date) {
            self.current = initial
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            current = current.addingTimeInterval(seconds)
        }
    }

    /// 构造模拟 XNU `sysctl(KERN_PROCARGS2)` 内存布局的原始字节数组。
    private nonisolated static func makeProcArgs2Buffer(
        argc: Int32,
        execPath: String,
        paddingNULCount: Int = 4,
        argv: [String],
        envp: [String] = []
    ) -> [UInt8] {
        var bytes: [UInt8] = []
        let rawArgc = UInt32(bitPattern: argc)
        bytes.append(UInt8(rawArgc & 0xFF))
        bytes.append(UInt8((rawArgc >> 8) & 0xFF))
        bytes.append(UInt8((rawArgc >> 16) & 0xFF))
        bytes.append(UInt8((rawArgc >> 24) & 0xFF))

        bytes.append(contentsOf: execPath.utf8)
        bytes.append(0)
        if paddingNULCount > 0 {
            bytes.append(contentsOf: repeatElement(UInt8(0), count: paddingNULCount))
        }

        for arg in argv {
            bytes.append(contentsOf: arg.utf8)
            bytes.append(0)
        }
        for env in envp {
            bytes.append(contentsOf: env.utf8)
            bytes.append(0)
        }
        return bytes
    }

    /// 轮询等待异步条件在主线程满足。
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// 验证 `parseProcArgs2Buffer` 能正确解析多参数 `rustc`、跨越多字节 `\0` 对齐填充、过滤 `-psn_0_*`，且绝不解码末尾 `envp` 机密环境变量。
    func testParseProcArgs2BufferDecodesMultiArgRustcPaddingPSNAndNeverTouchesEnvp() throws {
        let execPath = "/Users/alice/.rustup/toolchains/stable-aarch64-apple-darwin/bin/rustc"
        let argv = [
            execPath,
            "-psn_0_409600",
            "--crate-name",
            "lynxbar_engine",
            "--edition=2021",
            "/Users/alice/My Project/源码/lib's.rs",
            "--out-dir=/Users/alice/My Project/target/debug/deps",
        ]
        let envp = [
            "ANTHROPIC_API_KEY=sk-ant-api03-TOP-SECRET-VALUE",
            "GITHUB_TOKEN=ghp_SUPER_SECRET_TOKEN_999",
            "OPENAI_API_KEY=sk-proj-NEVER-READ-ME",
        ]

        let buffer = Self.makeProcArgs2Buffer(
            argc: Int32(argv.count),
            execPath: execPath,
            paddingNULCount: 7,
            argv: argv,
            envp: envp
        )

        let parsed = try XCTUnwrap(ProcessExecutionContextInspector.parseProcArgs2Buffer(buffer))
        XCTAssertEqual(parsed.executablePath, execPath)
        XCTAssertFalse(parsed.isTruncated)
        XCTAssertEqual(parsed.argv, argv)
        XCTAssertEqual(
            parsed.userArguments,
            [
                "--crate-name",
                "lynxbar_engine",
                "--edition=2021",
                "/Users/alice/My Project/源码/lib's.rs",
                "--out-dir=/Users/alice/My Project/target/debug/deps",
            ]
        )

        let summary = try XCTUnwrap(parsed.argumentsSummary(homeDirectory: "/Users/alice"))
        let fullCommand = parsed.shellEscapedCommand
        for secretFragment in [
            "ANTHROPIC_API_KEY",
            "sk-ant-api03",
            "GITHUB_TOKEN",
            "ghp_SUPER_SECRET",
            "OPENAI_API_KEY",
            "sk-proj-NEVER",
        ] {
            XCTAssertFalse(parsed.argv.joined(separator: " ").contains(secretFragment))
            XCTAssertFalse(summary.contains(secretFragment))
            XCTAssertFalse(fullCommand.contains(secretFragment))
        }
    }

    /// 验证 `parseProcArgs2Buffer` 在 `maxArguments` 与 `maxTotalUTF8Bytes` 超限时安全截断于 UTF-8 字符边界，并拒绝损坏或空缓冲区。
    func testParseProcArgs2BufferEnforcesBudgetsOnUTF8BoundaryAndRejectsMalformedBuffers() throws {
        let argv = ["rustc", "--crate-name", "demo", "--cfg", "feature=\"编译目标🚀测试\""]
        let buffer = Self.makeProcArgs2Buffer(
            argc: Int32(argv.count),
            execPath: "/usr/local/bin/rustc",
            paddingNULCount: 3,
            argv: argv,
            envp: ["SECRET_KEY=never_decode"]
        )

        let argLimited = try XCTUnwrap(
            ProcessExecutionContextInspector.parseProcArgs2Buffer(
                buffer,
                maxArguments: 3,
                maxTotalUTF8Bytes: 16_384
            )
        )
        XCTAssertEqual(argLimited.argv, ["rustc", "--crate-name", "demo"])
        XCTAssertTrue(argLimited.isTruncated)
        XCTAssertEqual(argLimited.argumentsSummary(), "--crate-name demo …")

        // 设定恰好落在多字节中文/Emoji 中间的字节上限，断言不会产生 UTF-8 替换符 U+FFFD。
        let prefixBytesBeforeUTF8Arg = "rustc".utf8.count
            + "--crate-name".utf8.count
            + "demo".utf8.count
            + "--cfg".utf8.count
            + "feature=\"".utf8.count
            + 5 // 仅够容纳 1 个 3 字节汉字 + 2 个不完整字节
        let byteLimited = try XCTUnwrap(
            ProcessExecutionContextInspector.parseProcArgs2Buffer(
                buffer,
                maxArguments: 256,
                maxTotalUTF8Bytes: prefixBytesBeforeUTF8Arg
            )
        )
        XCTAssertTrue(byteLimited.isTruncated)
        XCTAssertFalse(byteLimited.argv.joined().contains("\u{FFFD}"))
        XCTAssertEqual(byteLimited.argv.last, "feature=\"编")

        // 缺少 argv 内容但具有有效 execPath 时回退至 [execPath] 并标记截断。
        let missingArgvBuffer = Self.makeProcArgs2Buffer(
            argc: 2,
            execPath: "/usr/bin/clang",
            paddingNULCount: 2,
            argv: []
        )
        let fallbackParsed = try XCTUnwrap(
            ProcessExecutionContextInspector.parseProcArgs2Buffer(missingArgvBuffer)
        )
        XCTAssertEqual(fallbackParsed.executablePath, "/usr/bin/clang")
        XCTAssertEqual(fallbackParsed.argv, ["/usr/bin/clang"])
        XCTAssertTrue(fallbackParsed.isTruncated)

        // 空或损坏缓冲区一律返回 nil。
        XCTAssertNil(ProcessExecutionContextInspector.parseProcArgs2Buffer([]))
        XCTAssertNil(ProcessExecutionContextInspector.parseProcArgs2Buffer([1, 0, 0]))
        XCTAssertNil(
            ProcessExecutionContextInspector.parseProcArgs2Buffer(
                Self.makeProcArgs2Buffer(argc: 0, execPath: "/bin/ls", argv: ["ls"])
            )
        )
        XCTAssertNil(
            ProcessExecutionContextInspector.parseProcArgs2Buffer(
                Self.makeProcArgs2Buffer(argc: -1, execPath: "/bin/ls", argv: ["ls"])
            )
        )
        XCTAssertNil(
            ProcessExecutionContextInspector.parseProcArgs2Buffer([1, 0, 0, 0, 0x41, 0x42, 0x43])
        )
        XCTAssertNil(
            ProcessExecutionContextInspector.parseProcArgs2Buffer([1, 0, 0, 0, 0])
        )
    }

    /// 验证 `shellEscape`、`shellEscapedCommand` 与 `argumentsSummary` 的主目录 `~` 缩写和终端原样路径保留。
    func testShellEscapeAndArgumentsSummaryAbbreviateHomeWithoutAlteringFullShellCommand() throws {
        XCTAssertEqual(ProcessCommandArguments.shellEscape(""), "''")
        XCTAssertEqual(ProcessCommandArguments.shellEscape("/usr/bin/rustc"), "/usr/bin/rustc")
        XCTAssertEqual(ProcessCommandArguments.shellEscape("--edition=2021"), "--edition=2021")
        XCTAssertEqual(
            ProcessCommandArguments.shellEscape("/Users/alice/My Project/it's.rs"),
            "'/Users/alice/My Project/it'\\''s.rs'"
        )
        XCTAssertEqual(ProcessCommandArguments.shellEscape("$SECRET"), "'$SECRET'")

        let command = ProcessCommandArguments(
            executablePath: "/Users/alice/.cargo/bin/rustc",
            argv: [
                "/Users/alice/.cargo/bin/rustc",
                "--out-dir=/Users/alice/work/app/target",
                "-L/Users/alice/work/app/deps",
                "--extern=serde=/Users/alice/work/app/deps/libserde.rlib",
                "/Users/alice/My Work/main.rs",
                "/Users/alice2/other/lib.rs",
            ],
            isTruncated: false
        )

        let summary = try XCTUnwrap(command.argumentsSummary(homeDirectory: "/Users/alice"))
        XCTAssertTrue(summary.contains("--out-dir=~/work/app/target"))
        XCTAssertTrue(summary.contains("-L~/work/app/deps"))
        XCTAssertTrue(summary.contains("--extern=serde=~/work/app/deps/libserde.rlib"))
        XCTAssertTrue(summary.contains("\"~/My Work/main.rs\""))
        XCTAssertTrue(summary.contains("/Users/alice2/other/lib.rs"))

        // 复制到终端的完整命令必须保留真实绝对路径，不做 `~` 替换。
        let shellCmd = command.shellEscapedCommand
        XCTAssertTrue(shellCmd.contains("--out-dir=/Users/alice/work/app/target"))
        XCTAssertTrue(shellCmd.contains("'/Users/alice/My Work/main.rs'"))
        XCTAssertFalse(shellCmd.contains("~/work/app/target"))

        let psnOnly = ProcessCommandArguments(
            executablePath: "/Applications/Safari.app/Contents/MacOS/Safari",
            argv: ["/Applications/Safari.app/Contents/MacOS/Safari", "-psn_0_12345"],
            isTruncated: false
        )
        XCTAssertTrue(psnOnly.userArguments.isEmpty)
        XCTAssertNil(psnOnly.argumentsSummary())
    }

    /// 验证 `ProcessExecutionContext` 对 GUI 应用隐藏 `"/"` 根目录及 `AppAttributionKey.displayIdentifier` 去除 `"exec:"` 前缀。
    func testWorkingDirectoryFilteringAndAttributionKeyDisplayIdentifier() {
        let id = ProcessProvider.ProcessIdentity(pid: 500, startTime: 1_700_000_000)
        let rootContext = ProcessExecutionContext(
            identity: id,
            workingDirectory: "/",
            command: nil
        )
        XCTAssertNil(rootContext.rawWorkingDirectory(for: .application))
        XCTAssertNil(rootContext.displayWorkingDirectory(for: .application))
        XCTAssertEqual(rootContext.rawWorkingDirectory(for: .commandLine), "/")
        XCTAssertEqual(rootContext.displayWorkingDirectory(for: .commandLine), "/")

        let projectContext = ProcessExecutionContext(
            identity: id,
            workingDirectory: "/Users/alice/projects/lynxbar/",
            command: nil
        )
        XCTAssertEqual(projectContext.rawWorkingDirectory(for: .commandLine), "/Users/alice/projects/lynxbar")
        XCTAssertEqual(
            projectContext.displayWorkingDirectory(for: .commandLine, homeDirectory: "/Users/alice"),
            "~/projects/lynxbar"
        )
        XCTAssertEqual(
            projectContext.displayWorkingDirectory(for: .application, homeDirectory: "/Users/alice"),
            "~/projects/lynxbar"
        )

        let cliKey = AppAttributionKey(rawKey: "exec:/Users/alice/.cargo/bin/rustc", kind: .commandLine)
        XCTAssertEqual(cliKey.fileSystemPath, "/Users/alice/.cargo/bin/rustc")
        XCTAssertEqual(cliKey.displayIdentifier(bundlePath: nil), "/Users/alice/.cargo/bin/rustc")

        let appKey = AppAttributionKey(rawKey: "bundle:com.swnb.lynxbar", kind: .application)
        XCTAssertNil(appKey.fileSystemPath)
        XCTAssertEqual(
            appKey.displayIdentifier(bundlePath: "/Applications/LynxBar.app"),
            "/Applications/LynxBar.app"
        )
        XCTAssertEqual(appKey.displayIdentifier(bundlePath: nil), "bundle:com.swnb.lynxbar")

        let daemonKey = AppAttributionKey(rawKey: "proc:windowserver", kind: .systemDaemon)
        XCTAssertEqual(daemonKey.displayIdentifier(bundlePath: nil), "proc:windowserver")
    }

    /// 验证真实 Darwin 内核调用能读取当前测试宿主进程的 `workingDirectory` 与 `command`，且严格拦截身份不匹配（TOCTOU）与非法 PID。
    func testLiveDarwinInspectorReadsCurrentProcessAndEnforcesTOCTOUGuard() throws {
        let pid = getpid()
        let context = try XCTUnwrap(ProcessExecutionContextInspector.inspect(pid: pid))
        XCTAssertEqual(context.identity.pid, pid)
        XCTAssertGreaterThan(context.identity.startTime, 0)

        let cwd = try XCTUnwrap(context.workingDirectory)
        XCTAssertTrue(cwd.hasPrefix("/"))

        let cmd = try XCTUnwrap(context.command)
        XCTAssertFalse(cmd.executablePath.isEmpty)
        XCTAssertFalse(cmd.argv.isEmpty)

        let verified = ProcessExecutionContextInspector.inspect(
            pid: pid,
            expectedIdentity: context.identity
        )
        XCTAssertEqual(verified?.identity, context.identity)

        let mismatchedIdentity = ProcessProvider.ProcessIdentity(
            pid: pid,
            startTime: context.identity.startTime &+ 3_600
        )
        XCTAssertNil(
            ProcessExecutionContextInspector.inspect(
                pid: pid,
                expectedIdentity: mismatchedIdentity
            )
        )
        XCTAssertNil(ProcessExecutionContextInspector.inspect(pid: 0))
        XCTAssertNil(ProcessExecutionContextInspector.inspect(pid: -99))

        XCTAssertEqual(
            ProcessExecutionContextInspector.cachedWorkingDirectory(for: context.identity),
            cwd
        )
        XCTAssertNil(ProcessExecutionContextInspector.cachedWorkingDirectory(for: mismatchedIdentity))
    }

    /// 验证 `CommandLineDirectoryLedger` 的并发进程聚合、有界淘汰，以及 `ProcessViewModel` 在 CLI 进程退出后仍于内存中保留目录线索且绝不落盘。
    func testCommandLineDirectoryLedgerAndProcessViewModelRetainExitedCLIDirectoriesInMemoryOnly() async throws {
        let rustcKey = AppAttributionKey(rawKey: "exec:/Users/dev/.cargo/bin/rustc", kind: .commandLine)
        let clangKey = AppAttributionKey(rawKey: "exec:/usr/bin/clang", kind: .commandLine)
        let swiftKey = AppAttributionKey(rawKey: "exec:/usr/bin/swift-frontend", kind: .commandLine)
        let guiKey = AppAttributionKey(rawKey: "bundle:com.apple.safari", kind: .application)
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)

        var ledger = CommandLineDirectoryLedger(maxTrackedTools: 2, maxDirectoriesPerTool: 2)
        ledger.recordSample(
            [
                .init(key: rustcKey, workingDirectory: "/Users/dev/project-a", cpuTimeNs: 3_000_000_000, pid: 101),
                .init(key: rustcKey, workingDirectory: "/Users/dev/project-a/", cpuTimeNs: 2_000_000_000, pid: 102),
                .init(key: rustcKey, workingDirectory: "/Users/dev/project-b", cpuTimeNs: 1_000_000_000, pid: 103),
                .init(key: rustcKey, workingDirectory: "/Users/dev/project-c", cpuTimeNs: 9_000_000_000, pid: 104),
                .init(key: rustcKey, workingDirectory: "/", cpuTimeNs: 8_000_000_000, pid: 105),
                .init(key: guiKey, workingDirectory: "/Users/dev/project-gui", cpuTimeNs: 5_000_000_000, pid: 106),
            ],
            observedAt: t0
        )

        let rustcDirs = ledger.activities(for: rustcKey)
        XCTAssertEqual(rustcDirs.count, 2, "应按 maxDirectoriesPerTool=2 淘汰最低 CPU 目录 project-b 且忽略根目录 /")
        XCTAssertEqual(rustcDirs[0].path, "/Users/dev/project-c")
        XCTAssertEqual(rustcDirs[0].cpuSeconds, 9.0, accuracy: 0.001)
        XCTAssertEqual(rustcDirs[1].path, "/Users/dev/project-a")
        XCTAssertEqual(rustcDirs[1].cpuSeconds, 5.0, accuracy: 0.001)
        XCTAssertEqual(rustcDirs[1].maxConcurrentProcesses, 2)
        XCTAssertTrue(ledger.activities(for: guiKey).isEmpty)

        // 再插入两个新工具触发 maxTrackedTools=2 淘汰最早观测的 rustcKey。
        ledger.recordSample(
            [.init(key: clangKey, workingDirectory: "/Users/dev/c-proj", cpuTimeNs: 1_000_000_000, pid: 201)],
            observedAt: t0.addingTimeInterval(10)
        )
        ledger.recordSample(
            [.init(key: swiftKey, workingDirectory: "/Users/dev/swift-proj", cpuTimeNs: 1_000_000_000, pid: 301)],
            observedAt: t0.addingTimeInterval(20)
        )
        XCTAssertTrue(ledger.activities(for: rustcKey).isEmpty)
        XCTAssertEqual(ledger.activities(for: clangKey).count, 1)
        XCTAssertEqual(ledger.activities(for: swiftKey).count, 1)

        ledger.removeAll()
        XCTAssertTrue(ledger.activities(for: swiftKey).isEmpty)

        // 集成测试：ProcessViewModel + 真实临时磁盘归档文件。
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LynxBarProcessContextTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("history-v3.plist")
        let store = MetricHistoryStore(fileURL: archiveURL)
        let suiteName = "com.swnb.LynxBarTests.procExecCtx.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)

        let clock = ClockBox(t0)
        let id1 = ProcessProvider.ProcessIdentity(pid: 9101, startTime: 500)
        let id2 = ProcessProvider.ProcessIdentity(pid: 9102, startTime: 500)
        let secretWorkspacePath = "/Users/alice/confidential-rust-workspace-xyz"
        let rustcExecPath = "/Users/alice/.cargo/bin/rustc"

        final class FrameBox: @unchecked Sendable {
            private let lock = NSLock()
            private var step = 0

            func nextFrame(
                previous: [ProcessProvider.ProcessIdentity: UInt64],
                id1: ProcessProvider.ProcessIdentity,
                id2: ProcessProvider.ProcessIdentity,
                execPath: String
            ) -> (raw: [ProcessProvider.RawProcess], cpuTimes: [ProcessProvider.ProcessIdentity: UInt64]) {
                lock.lock()
                defer { lock.unlock() }
                step += 1
                switch step {
                case 1:
                    let raw = [
                        ProcessProvider.RawProcess(
                            identity: id1,
                            name: "rustc",
                            cpuTimeNs: 1_000_000_000,
                            prevCpuTimeNs: previous[id1],
                            memoryBytes: 120_000_000,
                            executablePath: execPath
                        ),
                        ProcessProvider.RawProcess(
                            identity: id2,
                            name: "rustc",
                            cpuTimeNs: 1_000_000_000,
                            prevCpuTimeNs: previous[id2],
                            memoryBytes: 110_000_000,
                            executablePath: execPath
                        ),
                    ]
                    return (raw, [id1: 1_000_000_000, id2: 1_000_000_000])
                case 2:
                    let raw = [
                        ProcessProvider.RawProcess(
                            identity: id1,
                            name: "rustc",
                            cpuTimeNs: 7_000_000_000, // +6s
                            prevCpuTimeNs: previous[id1],
                            memoryBytes: 150_000_000,
                            executablePath: execPath
                        ),
                        ProcessProvider.RawProcess(
                            identity: id2,
                            name: "rustc",
                            cpuTimeNs: 5_000_000_000, // +4s
                            prevCpuTimeNs: previous[id2],
                            memoryBytes: 140_000_000,
                            executablePath: execPath
                        ),
                    ]
                    return (raw, [id1: 7_000_000_000, id2: 5_000_000_000])
                default:
                    // 第 3 帧起两个短生命周期 rustc 均已退出。
                    return ([], [:])
                }
            }

            func currentStep() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return step
            }
        }

        let frameBox = FrameBox()
        let viewModel = ProcessViewModel(
            settings: settings,
            sampler: { prev in
                frameBox.nextFrame(
                    previous: prev,
                    id1: id1,
                    id2: id2,
                    execPath: rustcExecPath
                )
            },
            sleeper: { _ in
                if frameBox.currentStep() < 3 {
                    clock.advance(by: 2.0)
                } else {
                    throw CancellationError()
                }
            },
            now: { clock.now() },
            applicationResolver: { _ in nil },
            historyStore: store,
            workingDirectoryResolver: { identity in
                if identity == id1 || identity == id2 {
                    return secretWorkspacePath
                }
                return nil
            }
        )

        viewModel.setSamplingMode(.live)
        let settledAfterExit = await waitUntil {
            frameBox.currentStep() >= 3
                && viewModel.recentAppsRanking.entries.first?.isRunningNow == false
                && viewModel.recentAppsRanking.entries.first?.recentWorkingDirectories.isEmpty == false
        }
        viewModel.stopSampling()
        XCTAssertTrue(settledAfterExit)

        let exitedRustc = try XCTUnwrap(viewModel.recentAppsRanking.entries.first)
        XCTAssertFalse(exitedRustc.isRunningNow)
        XCTAssertTrue(exitedRustc.activeProcesses.isEmpty)
        XCTAssertEqual(exitedRustc.recentWorkingDirectories.count, 1)
        XCTAssertEqual(exitedRustc.recentWorkingDirectories[0].path, secretWorkspacePath)
        XCTAssertEqual(exitedRustc.recentWorkingDirectories[0].maxConcurrentProcesses, 2)
        XCTAssertEqual(exitedRustc.recentWorkingDirectories[0].cpuSeconds, 10.0, accuracy: 0.05)

        // 强制落盘后检查二进制归档与 JSON 导出，断言主机工程工作目录绝不写入磁盘或导出文件。
        try await store.flush()
        let archiveData = try Data(contentsOf: archiveURL)
        let rawASCII = String(decoding: archiveData, as: UTF8.self)
        XCTAssertFalse(
            rawASCII.contains("confidential-rust-workspace-xyz"),
            "MetricHistoryStore 磁盘归档严禁持久化任何进程工作目录路径"
        )
        let exportedJSON = String(decoding: try await store.exportJSONData(exportedAt: clock.now()), as: UTF8.self)
        XCTAssertFalse(exportedJSON.contains("confidential-rust-workspace-xyz"))

        // 清空历史状态必须同时抹除内存工作目录台账。
        viewModel.clearHistoryState()
        try await store.clearAll()
        XCTAssertTrue(viewModel.recentAppsRanking.entries.isEmpty)

        await store.recordCPUAttribution(
            CPUAttributionDelta(
                start: clock.now(),
                end: clock.now().addingTimeInterval(10),
                logicalCores: 8,
                contributions: [
                    AppCPUDeltaContribution(
                        key: AppAttributionKey(rawKey: "exec:\(rustcExecPath)", kind: .commandLine),
                        displayName: "rustc",
                        bundlePath: nil,
                        cpuTimeNs: 2_000_000_000,
                        instantRatio: 0.1,
                        processCount: 1
                    ),
                ],
                totalTrackedCPUTimeNs: 2_000_000_000
            )
        )
        viewModel.refreshRecentAttribution(for: .hour)
        let reloaded = await waitUntil { !viewModel.recentAppsRanking.entries.isEmpty }
        XCTAssertTrue(reloaded)
        XCTAssertTrue(
            viewModel.recentAppsRanking.entries[0].recentWorkingDirectories.isEmpty,
            "clearHistoryState() 后旧会话工作目录线索不得残留"
        )
    }

    /// 验证全部 6 个进程详情弹窗与共享执行上下文组件在 `NSHostingView` 中均可无异常完成离屏布局渲染。
    func testAllSixProcessDetailSheetsAndContextComponentsHostCleanly() {
        let procIdentity = ProcessProvider.ProcessIdentity(pid: 4242, startTime: 1_760_000_000)
        let sampleCommand = ProcessCommandArguments(
            executablePath: "/Users/alice/.cargo/bin/rustc",
            argv: [
                "/Users/alice/.cargo/bin/rustc",
                "--crate-name",
                "lynxbar",
                "--edition=2021",
                "/Users/alice/work/lynxbar/src/main.rs",
            ],
            isTruncated: false
        )
        let sampleContext = ProcessExecutionContext(
            identity: procIdentity,
            workingDirectory: "/Users/alice/work/lynxbar",
            command: sampleCommand
        )
        let processes: [DisplayProcess] = (0..<10).map { index in
            DisplayProcess(
                pid: Int32(4242 + index),
                name: "rustc",
                cpuUsage: 0.12,
                memoryBytes: 256 * 1_048_576,
                identity: ProcessProvider.ProcessIdentity(
                    pid: Int32(4242 + index),
                    startTime: 1_760_000_000
                )
            )
        }
        let recentDirs = [
            RecentWorkingDirectoryActivity(
                path: "/Users/alice/work/lynxbar",
                cpuSeconds: 42.5,
                lastObservedAt: Date(),
                maxConcurrentProcesses: 6
            ),
        ]
        let cliKey = AppAttributionKey(rawKey: "exec:/Users/alice/.cargo/bin/rustc", kind: .commandLine)

        // 1. CPUAppAttributionSheet
        let recentEntry = RecentAppCPUEntry(
            key: cliKey,
            displayName: "rustc",
            bundlePath: nil,
            cpuSeconds: 42.5,
            windowAverageRatio: 0.18,
            shareOfTotalCPU: 0.45,
            peakRatio: 0.75,
            maxProcessCount: 10,
            isRunningNow: true,
            activeProcesses: processes,
            primaryActionProcess: processes.first,
            recentWorkingDirectories: recentDirs
        )
        let recentCPUHost = NSHostingView(
            rootView: CPUAppAttributionSheet(
                entry: recentEntry,
                range: .hour,
                observedDuration: 1_800,
                remediationContextProvider: { .inspectionOnly },
                processContextInspector: { _, _ in sampleContext }
            )
        )
        recentCPUHost.frame = NSRect(x: 0, y: 0, width: 480, height: 480)
        recentCPUHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(recentCPUHost.bounds.width, 480)

        // 2. LiveAppCPUDetailSheet
        let liveCPUEntry = LiveAppCPUEntry(
            key: cliKey,
            displayName: "rustc",
            bundlePath: nil,
            cpuUsage: 0.64,
            memoryBytes: 1_024 * 1_048_576,
            processCount: processes.count,
            processes: processes,
            primaryActionProcess: processes.first
        )
        let liveCPUHost = NSHostingView(
            rootView: LiveAppCPUDetailSheet(
                entry: liveCPUEntry,
                remediationContextProvider: { .inspectionOnly },
                processContextInspector: { _, _ in sampleContext }
            )
        )
        liveCPUHost.frame = NSRect(x: 0, y: 0, width: 480, height: 470)
        liveCPUHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(liveCPUHost.bounds.width, 480)

        // 3. MemoryAppDetailSheet
        let memoryEntry = LiveAppMemoryEntry(
            key: cliKey,
            displayName: "rustc",
            bundlePath: nil,
            memoryBytes: 1_024 * 1_048_576,
            cpuUsage: 0.64,
            processCount: processes.count,
            processes: processes,
            primaryActionProcess: processes.first
        )
        let memoryHost = NSHostingView(
            rootView: MemoryAppDetailSheet(
                entry: memoryEntry,
                totalSystemMemory: 16 * 1_073_741_824,
                remediationContextProvider: { .inspectionOnly },
                processContextInspector: { _, _ in sampleContext }
            )
        )
        memoryHost.frame = NSRect(x: 0, y: 0, width: 480, height: 470)
        memoryHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(memoryHost.bounds.width, 480)

        // 4. ProcessRemediationSheet
        let remediationHost = NSHostingView(
            rootView: ProcessRemediationSheet(
                process: processes[0],
                contextProvider: { .inspectionOnly },
                contextInspector: { _, _ in sampleContext }
            )
        )
        remediationHost.frame = NSRect(x: 0, y: 0, width: 480, height: 440)
        remediationHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(remediationHost.bounds.width, 480)

        // 5. NetworkProcessDetailSheet
        let networkUsage = NetworkProcessProvider.Usage(
            pid: 4242,
            name: "cargo",
            rawProcessName: "cargo",
            downloadBytesPerSecond: 256_000,
            uploadBytesPerSecond: 12_000,
            sessionDownloadBytes: 4_096_000,
            sessionUploadBytes: 128_000
        )
        let networkInspection = NetworkProcessInspectionResult(
            executablePath: "/Users/alice/.cargo/bin/cargo",
            actionProcess: processes[0],
            directTarget: nil,
            executionContext: sampleContext
        )
        let networkHost = NSHostingView(
            rootView: NetworkProcessDetailSheet(
                usage: networkUsage,
                sessionStartedAt: Date().addingTimeInterval(-60),
                remediationContextProvider: { .inspectionOnly },
                inspector: { _ in networkInspection }
            )
        )
        networkHost.frame = NSRect(x: 0, y: 0, width: 460, height: 420)
        networkHost.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(networkHost.fittingSize.height, 421)

        // 6. DiskProcessWriteTargetsSheet
        let diskUsage = DiskProcessProvider.Usage(
            identity: procIdentity,
            name: "rustc",
            readBytesPerSecond: 128_000,
            writeBytesPerSecond: 512_000,
            sessionReadBytes: 2_048_000,
            sessionWriteBytes: 8_192_000
        )
        let diskHost = NSHostingView(
            rootView: DiskProcessWriteTargetsSheet(
                process: diskUsage,
                sessionStartedAt: Date().addingTimeInterval(-120),
                executionContextInspector: { _, _ in sampleContext }
            )
        )
        diskHost.frame = NSRect(x: 0, y: 0, width: 460, height: 460)
        diskHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(diskHost.bounds.width, 460)

        // 7. 独立共享卡片渲染冒烟校验。
        let dirsHost = NSHostingView(rootView: RecentWorkingDirectoriesCard(activities: recentDirs))
        XCTAssertGreaterThan(dirsHost.fittingSize.height, 40)

        let singleCardHost = NSHostingView(
            rootView: SingleProcessExecutionContextCard(
                context: sampleContext,
                fallbackExecutablePath: sampleCommand.executablePath,
                appKind: .commandLine,
                showWorkingDirectory: true,
                showExecutablePath: true
            )
        )
        XCTAssertGreaterThan(singleCardHost.fittingSize.height, 60)
    }
}
