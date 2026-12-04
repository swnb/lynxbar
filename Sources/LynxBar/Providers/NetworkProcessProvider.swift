import Darwin
import Foundation
import os

/// 网络进程榜单排序维度：支持综合总速率、仅下载优先与仅上传优先切换。
enum NetworkProcessSortMode: String, CaseIterable, Hashable, Sendable {
    case all = "All"
    case download = "Down"
    case upload = "Up"
}

/// 进程级网络归因使用系统 `nettop` 的外部接口累计计数。
///
/// Darwin 的公开 `libproc` 资源结构不包含网络字节，因此这里把系统工具
/// 隔离成一个严格、可降级的边界：输出格式不兼容时宁可报告 unavailable，
/// 也不能把缺失数据伪装成当前进程没有流量。
enum NetworkProcessProvider {
    struct Counter: Sendable, Equatable {
        let pid: Int32
        let processName: String
        let receivedBytes: UInt64
        let sentBytes: UInt64
    }

    struct Usage: Sendable, Equatable, Identifiable {
        let pid: Int32
        let name: String
        /// `nettop` 报告的原始进程名（独立于 LaunchServices 展示名），用于防 PID 复用校验与实时会话匹配。
        let rawProcessName: String
        let downloadBytesPerSecond: Double
        let uploadBytesPerSecond: Double
        /// 本次网络归因观测会话内该进程累计下载字节数（PID 复用时自动重置）。
        let sessionDownloadBytes: UInt64
        /// 本次网络归因观测会话内该进程累计上传字节数（PID 复用时自动重置）。
        let sessionUploadBytes: UInt64

        /// 构造进程网络速率与会话累计记录；`rawProcessName` 默认等于 `name`，会话累计字节默认为 `0` 以兼容存量测试。
        init(
            pid: Int32,
            name: String,
            rawProcessName: String? = nil,
            downloadBytesPerSecond: Double,
            uploadBytesPerSecond: Double,
            sessionDownloadBytes: UInt64 = 0,
            sessionUploadBytes: UInt64 = 0
        ) {
            self.pid = pid
            self.name = name
            self.rawProcessName = rawProcessName ?? name
            self.downloadBytesPerSecond = downloadBytesPerSecond
            self.uploadBytesPerSecond = uploadBytesPerSecond
            self.sessionDownloadBytes = sessionDownloadBytes
            self.sessionUploadBytes = sessionUploadBytes
        }

        var id: Int32 { pid }
        var totalBytesPerSecond: Double {
            downloadBytesPerSecond + uploadBytesPerSecond
        }

        /// 本次观测会话内的下载与上传累计总字节数（溢出饱和保护）。
        var sessionTotalBytes: UInt64 {
            let (sum, overflow) = sessionDownloadBytes.addingReportingOverflow(sessionUploadBytes)
            return overflow ? .max : sum
        }

        /// 返回替换展示名称后的副本，保留原始进程名、实时速率与会话累计字节。
        func replacingName(with displayName: String) -> Self {
            Self(
                pid: pid,
                name: displayName,
                rawProcessName: rawProcessName,
                downloadBytesPerSecond: downloadBytesPerSecond,
                uploadBytesPerSecond: uploadBytesPerSecond,
                sessionDownloadBytes: sessionDownloadBytes,
                sessionUploadBytes: sessionUploadBytes
            )
        }
    }

    enum Snapshot: Sendable, Equatable {
        case success([Counter])
        case unavailable
    }

    /// Maximum stdout bytes buffered from a single `nettop` snapshot before truncating.
    static let maxOutputBytes = 4 * 1_048_576
    /// Maximum wall-clock duration allowed for one `nettop -L 1` snapshot before termination.
    static let sampleTimeoutSeconds: TimeInterval = 5

    /// Samples cumulative per-process external network byte counters using `/usr/bin/nettop` with timeout and byte bounds.
    static func sample() -> Snapshot {
        autoreleasepool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
            process.arguments = [
                "-P",
                "-L", "1",
                "-J", "bytes_in,bytes_out",
                "-n",
                "-x",
                "-t", "external",
            ]

            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice

            struct RunState {
                var timedOut = false
                var exited = false
            }
            let runState = OSAllocatedUnfairLock(initialState: RunState())

            do {
                try process.run()
                try? output.fileHandleForWriting.close()

                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + sampleTimeoutSeconds)
                timer.setEventHandler {
                    let shouldTerminate = runState.withLock { st -> Bool in
                        guard !st.exited else { return false }
                        st.timedOut = true
                        return true
                    }
                    guard shouldTerminate else { return }
                    let pid = process.processIdentifier
                    if process.isRunning {
                        process.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                            let stillAlive = runState.withLock { !$0.exited }
                            if stillAlive && pid > 0 && process.isRunning {
                                _ = Darwin.kill(pid, SIGKILL)
                            }
                        }
                    }
                }
                timer.resume()
                defer {
                    runState.withLock { $0.exited = true }
                    timer.cancel()
                    try? output.fileHandleForReading.close()
                }

                // Drain stdout incrementally with a hard byte ceiling so runaway output cannot blow up memory.
                let readHandle = output.fileHandleForReading
                var data = Data()
                var truncated = false
                while let chunk = try? readHandle.read(upToCount: 65_536), !chunk.isEmpty {
                    if !truncated {
                        let remaining = maxOutputBytes - data.count
                        if remaining > 0 {
                            data.append(chunk.prefix(remaining))
                        }
                        if chunk.count >= remaining {
                            truncated = true
                        }
                    }
                }
                process.waitUntilExit()
                runState.withLock { $0.exited = true }

                let timedOut = runState.withLock { $0.timedOut }
                guard !timedOut,
                      process.terminationStatus == 0,
                      let text = String(data: data, encoding: .utf8),
                      let counters = parseCSV(text) else {
                    Log.network.warning(
                        "nettop process attribution unavailable (exit status \(process.terminationStatus, privacy: .public), timedOut \(timedOut, privacy: .public))"
                    )
                    return .unavailable
                }
                return .success(counters)
            } catch {
                try? output.fileHandleForReading.close()
                try? output.fileHandleForWriting.close()
                Log.network.error(
                    "Failed to run nettop for process attribution: \(error.localizedDescription, privacy: .private)"
                )
                return .unavailable
            }
        }
    }

    /// 解析 `nettop -L` 的 CSV。首列标题为空，数据形如
    /// `Google Chrome H.123,1024,512,`；进程名可能包含逗号和引号。
    static func parseCSV(_ text: String) -> [Counter]? {
        let lines = text.split(whereSeparator: \.isNewline)
        guard let headerLine = lines.first,
              let headers = parseCSVLine(headerLine),
              let receivedIndex = headers.firstIndex(of: "bytes_in"),
              let sentIndex = headers.firstIndex(of: "bytes_out") else {
            return nil
        }

        var countersByPID: [Int32: Counter] = [:]
        for line in lines.dropFirst() {
            guard let fields = parseCSVLine(line),
                  fields.indices.contains(receivedIndex),
                  fields.indices.contains(sentIndex),
                  let identity = parseIdentity(fields[0]),
                  let received = UInt64(fields[receivedIndex]),
                  let sent = UInt64(fields[sentIndex]) else {
                continue
            }
            countersByPID[identity.pid] = Counter(
                pid: identity.pid,
                processName: identity.name,
                receivedBytes: received,
                sentBytes: sent
            )
        }

        guard !countersByPID.isEmpty else { return nil }
        return countersByPID.values.sorted { $0.pid < $1.pid }
    }

    /// 按前后快照差值与采样间隔计算进程瞬时速率，并附带可选的会话累计字节数。
    static func rates(
        current: [Counter],
        previous: [Int32: Counter],
        elapsed: TimeInterval,
        sessionTotals: [Int32: (download: UInt64, upload: UInt64)] = [:]
    ) -> [Usage] {
        guard elapsed.isFinite, elapsed > 0 else { return [] }

        let entries = current.compactMap { counter -> Usage? in
            guard let baseline = previous[counter.pid],
                  baseline.processName == counter.processName else {
                return nil
            }

            let receivedDelta = counter.receivedBytes >= baseline.receivedBytes
                ? counter.receivedBytes - baseline.receivedBytes
                : 0
            let sentDelta = counter.sentBytes >= baseline.sentBytes
                ? counter.sentBytes - baseline.sentBytes
                : 0
            guard receivedDelta > 0 || sentDelta > 0 else { return nil }

            let totals = sessionTotals[counter.pid]
            return Usage(
                pid: counter.pid,
                name: counter.processName,
                downloadBytesPerSecond: Double(receivedDelta) / elapsed,
                uploadBytesPerSecond: Double(sentDelta) / elapsed,
                sessionDownloadBytes: totals?.download ?? 0,
                sessionUploadBytes: totals?.upload ?? 0
            )
        }
        return sorted(entries, by: .all)
    }

    /// 按指定排序维度重排进程网络用量，供网络进程榜 `All / Down / Up` 切换复用；对非有限速率做规范化以维持严格弱序。
    static func sorted(
        _ usages: [Usage],
        by mode: NetworkProcessSortMode
    ) -> [Usage] {
        usages.sorted { lhs, rhs in
            let lhsTotal = sortableRate(lhs.totalBytesPerSecond)
            let rhsTotal = sortableRate(rhs.totalBytesPerSecond)
            switch mode {
            case .all:
                if lhsTotal != rhsTotal {
                    return lhsTotal > rhsTotal
                }
                if lhs.sessionTotalBytes != rhs.sessionTotalBytes {
                    return lhs.sessionTotalBytes > rhs.sessionTotalBytes
                }
            case .download:
                let lhsDown = sortableRate(lhs.downloadBytesPerSecond)
                let rhsDown = sortableRate(rhs.downloadBytesPerSecond)
                if lhsDown != rhsDown {
                    return lhsDown > rhsDown
                }
                if lhs.sessionDownloadBytes != rhs.sessionDownloadBytes {
                    return lhs.sessionDownloadBytes > rhs.sessionDownloadBytes
                }
                if lhsTotal != rhsTotal {
                    return lhsTotal > rhsTotal
                }
            case .upload:
                let lhsUp = sortableRate(lhs.uploadBytesPerSecond)
                let rhsUp = sortableRate(rhs.uploadBytesPerSecond)
                if lhsUp != rhsUp {
                    return lhsUp > rhsUp
                }
                if lhs.sessionUploadBytes != rhs.sessionUploadBytes {
                    return lhs.sessionUploadBytes > rhs.sessionUploadBytes
                }
                if lhsTotal != rhsTotal {
                    return lhsTotal > rhsTotal
                }
            }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.pid < rhs.pid
        }
    }

    /// 将非有限速率规范化为 `-infinity`，防止 `NaN` 破坏排序器的严格弱序契约。
    private static func sortableRate(_ value: Double) -> Double {
        value.isFinite ? value : -.infinity
    }

    static func countersByPID(_ counters: [Counter]) -> [Int32: Counter] {
        Dictionary(counters.map { ($0.pid, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private static func parseIdentity(_ field: String) -> (name: String, pid: Int32)? {
        let value = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = value.lastIndex(of: "."),
              separator > value.startIndex,
              let pid = Int32(value[value.index(after: separator)...]),
              pid > 0 else {
            return nil
        }
        let name = String(value[..<separator])
        guard !name.isEmpty else { return nil }
        return (name, pid)
    }

    private static func parseCSVLine(_ line: Substring) -> [String]? {
        let characters = Array(line)
        var fields: [String] = []
        var current = ""
        var isQuoted = false
        var index = 0

        while index < characters.count {
            let character = characters[index]
            if character == "\"" {
                if isQuoted,
                   index + 1 < characters.count,
                   characters[index + 1] == "\"" {
                    current.append("\"")
                    index += 2
                    continue
                }
                isQuoted.toggle()
            } else if character == ",", !isQuoted {
                fields.append(current)
                current = ""
            } else {
                current.append(character)
            }
            index += 1
        }

        guard !isQuoted else { return nil }
        fields.append(current)
        return fields
    }
}

enum NetworkProcessAttributionAvailability: Sendable, Equatable {
    case collecting
    case ready
    case unavailable
}

/// 把节流、失败恢复、会话流量累计与成功快照时间集中为纯状态机，避免 ViewModel 中出现
/// “失败后用错误间隔算速率”或重叠启动 `nettop` 的隐蔽分支。
struct NetworkProcessAttributionTracker: Sendable {
    private struct SessionAccumulator: Sendable {
        let processName: String
        var downloadBytes: UInt64
        var uploadBytes: UInt64
    }

    private(set) var availability: NetworkProcessAttributionAvailability = .collecting
    private(set) var usages: [NetworkProcessProvider.Usage] = []
    private(set) var isAttemptInFlight = false
    /// 本次观测会话建立首个成功基线的时间戳，供详情弹窗展示观测持续时长。
    private(set) var sessionStartedAt: Date?

    private var previousCounters: [Int32: NetworkProcessProvider.Counter] = [:]
    private var sessionTotalsByPID: [Int32: SessionAccumulator] = [:]
    private var lastAttemptAt: Date?
    private var lastSuccessAt: Date?

    mutating func beginAttempt(
        at timestamp: Date,
        minimumInterval: TimeInterval
    ) -> Bool {
        guard !isAttemptInFlight else { return false }
        if let lastAttemptAt,
           timestamp.timeIntervalSince(lastAttemptAt) < minimumInterval {
            return false
        }
        lastAttemptAt = timestamp
        isAttemptInFlight = true
        return true
    }

    /// 吸收一次 `nettop` 采样结果，更新进程瞬时速率与本次观测会话的累计上下行字节数。
    /// 即使系统时钟出现短暂回拨（`elapsed <= 0`），仍持续累加单调字节计数并清理已退出或复用的 PID，仅跳过瞬时速率除法。
    mutating func finish(
        _ snapshot: NetworkProcessProvider.Snapshot,
        at timestamp: Date
    ) {
        isAttemptInFlight = false

        switch snapshot {
        case let .success(counters):
            if let lastSuccessAt {
                let currentTotals = accumulateSessionTotals(current: counters)
                let elapsed = timestamp.timeIntervalSince(lastSuccessAt)
                if elapsed.isFinite, elapsed > 0 {
                    usages = NetworkProcessProvider.rates(
                        current: counters,
                        previous: previousCounters,
                        elapsed: elapsed,
                        sessionTotals: currentTotals
                    )
                } else {
                    usages = []
                }
                availability = .ready
            } else {
                sessionStartedAt = timestamp
                sessionTotalsByPID = [:]
                usages = []
                availability = .collecting
            }
            previousCounters = NetworkProcessProvider.countersByPID(counters)
            lastSuccessAt = timestamp
        case .unavailable:
            usages = []
            availability = .unavailable
        }
    }

    /// 按 `(pid, rawProcessName)` 查询指定进程在当前归因会话中的最新状态：
    /// 仍在活跃流中返回实时速率与累计值，暂时空闲但仍存活返回 `0 B/s` 速率与最新累计值，已退出或 PID 复用则返回 `nil`。
    func sessionUsage(
        pid: Int32,
        rawProcessName: String
    ) -> NetworkProcessProvider.Usage? {
        if let active = usages.first(where: { $0.pid == pid && $0.rawProcessName == rawProcessName }) {
            return active
        }
        guard let accumulated = sessionTotalsByPID[pid],
              accumulated.processName == rawProcessName else {
            return nil
        }
        return NetworkProcessProvider.Usage(
            pid: pid,
            name: accumulated.processName,
            rawProcessName: accumulated.processName,
            downloadBytesPerSecond: 0,
            uploadBytesPerSecond: 0,
            sessionDownloadBytes: accumulated.downloadBytes,
            sessionUploadBytes: accumulated.uploadBytes
        )
    }

    mutating func cancelAttempt() {
        isAttemptInFlight = false
    }

    /// 按同名校验累加当前存活进程的会话字节数，自动清理已退出或被新进程复用的 PID 累计值。
    private mutating func accumulateSessionTotals(
        current: [NetworkProcessProvider.Counter]
    ) -> [Int32: (download: UInt64, upload: UInt64)] {
        var nextTotals: [Int32: SessionAccumulator] = [:]
        nextTotals.reserveCapacity(current.count)
        var projected: [Int32: (download: UInt64, upload: UInt64)] = [:]
        projected.reserveCapacity(current.count)

        for counter in current {
            let prior: SessionAccumulator?
            if let existing = sessionTotalsByPID[counter.pid],
               existing.processName == counter.processName {
                prior = existing
            } else {
                prior = nil
            }

            var accumulated = prior ?? SessionAccumulator(
                processName: counter.processName,
                downloadBytes: 0,
                uploadBytes: 0
            )
            if let baseline = previousCounters[counter.pid],
               baseline.processName == counter.processName {
                let receivedDelta = counter.receivedBytes >= baseline.receivedBytes
                    ? counter.receivedBytes - baseline.receivedBytes
                    : 0
                let sentDelta = counter.sentBytes >= baseline.sentBytes
                    ? counter.sentBytes - baseline.sentBytes
                    : 0
                let (nextDown, downOverflow) = accumulated.downloadBytes.addingReportingOverflow(receivedDelta)
                let (nextUp, upOverflow) = accumulated.uploadBytes.addingReportingOverflow(sentDelta)
                accumulated.downloadBytes = downOverflow ? .max : nextDown
                accumulated.uploadBytes = upOverflow ? .max : nextUp
            }
            nextTotals[counter.pid] = accumulated
            projected[counter.pid] = (accumulated.downloadBytes, accumulated.uploadBytes)
        }

        sessionTotalsByPID = nextTotals
        return projected
    }
}
