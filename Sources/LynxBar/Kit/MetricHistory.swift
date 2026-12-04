import Darwin
import Foundation

enum HistoryRange: String, CaseIterable, Codable, Sendable, Identifiable {
    case minute = "1m"
    case hour = "1h"
    case fiveHours = "5h"
    case day = "1d"
    case week = "1w"

    var id: Self { self }

    var duration: TimeInterval {
        switch self {
        case .minute: return 60
        case .hour: return 60 * 60
        case .fiveHours: return 5 * 60 * 60
        case .day: return 24 * 60 * 60
        case .week: return 7 * 24 * 60 * 60
        }
    }
}

enum MetricSeries: String, Codable, Sendable, CaseIterable {
    case cpuUsage
    case memoryUsage
    case memorySwapUsed
    case diskCapacityUsage
    /// 根卷 `/` 已用字节数序列，用于计算容量观察窗（`1h / 1d / 1w`）内的有符号空间净变化。
    case diskCapacityUsedBytes
    case diskRead
    case diskWrite
    case networkDownload
    case networkUpload
    case gpuUsage
    case batteryLevel
}

struct MetricPoint: Codable, Sendable, Equatable, Identifiable {
    let timestamp: Date
    let value: Double

    var id: Date { timestamp }
}

struct MetricHistoryResult: Sendable, Equatable {
    let range: HistoryRange
    let points: [MetricPoint]
    let availableDuration: TimeInterval
    let isWarmingUp: Bool

    static func empty(_ range: HistoryRange) -> Self {
        Self(range: range, points: [], availableDuration: 0, isWarmingUp: true)
    }
}

/// 主接口连续采样间的真实字节差。
///
/// 每个方向独立可用：计数回退只让该方向变成 `nil`，不能把未知流量记成 0；
/// 合法的零差值仍保留，用于证明这个采样区间确实没有传输。
struct NetworkTransferDelta: Sendable, Equatable {
    let interfaceName: String
    let start: Date
    let end: Date
    let downloadBytes: UInt64?
    let uploadBytes: UInt64?

    var duration: TimeInterval {
        end.timeIntervalSince(start)
    }

    static func between(
        currentInterfaceName: String?,
        currentIn: UInt64,
        currentOut: UInt64,
        currentAt: Date,
        previousInterfaceName: String?,
        previousIn: UInt64,
        previousOut: UInt64,
        previousAt: Date?
    ) -> Self? {
        guard let currentInterfaceName,
              !currentInterfaceName.isEmpty,
              currentInterfaceName == previousInterfaceName,
              let previousAt,
              currentAt > previousAt else {
            return nil
        }

        let downloadBytes = currentIn >= previousIn ? currentIn - previousIn : nil
        let uploadBytes = currentOut >= previousOut ? currentOut - previousOut : nil
        guard downloadBytes != nil || uploadBytes != nil else { return nil }

        return Self(
            interfaceName: currentInterfaceName,
            start: previousAt,
            end: currentAt,
            downloadBytes: downloadBytes,
            uploadBytes: uploadBytes
        )
    }
}

enum NetworkTransferCoverageStatus: Sendable, Equatable {
    case collecting
    case partial
    case complete
    case unavailable
}

struct NetworkRangeTransferTotals: Sendable, Equatable {
    let range: HistoryRange
    let downloadBytes: UInt64?
    let uploadBytes: UInt64?
    let downloadCoveredDuration: TimeInterval
    let uploadCoveredDuration: TimeInterval
    let status: NetworkTransferCoverageStatus

    static func empty(
        _ range: HistoryRange,
        status: NetworkTransferCoverageStatus = .collecting
    ) -> Self {
        Self(
            range: range,
            downloadBytes: nil,
            uploadBytes: nil,
            downloadCoveredDuration: 0,
            uploadCoveredDuration: 0,
            status: status
        )
    }

    func markingUnavailableWhenEmpty() -> Self {
        guard status == .collecting else { return self }
        return Self(
            range: range,
            downloadBytes: downloadBytes,
            uploadBytes: uploadBytes,
            downloadCoveredDuration: downloadCoveredDuration,
            uploadCoveredDuration: uploadCoveredDuration,
            status: .unavailable
        )
    }
}

/// 所选时间窗口内的物理磁盘累计读写总量及真实覆盖时长。
struct DiskRangeTransferTotals: Sendable, Equatable {
    let range: HistoryRange
    let readBytes: UInt64?
    let writeBytes: UInt64?
    let readCoveredDuration: TimeInterval
    let writeCoveredDuration: TimeInterval
    let status: NetworkTransferCoverageStatus

    /// 创建无累计样本的初始磁盘读写汇总对象。
    static func empty(
        _ range: HistoryRange,
        status: NetworkTransferCoverageStatus = .collecting
    ) -> Self {
        Self(
            range: range,
            readBytes: nil,
            writeBytes: nil,
            readCoveredDuration: 0,
            writeCoveredDuration: 0,
            status: status
        )
    }

    /// 当物理磁盘统计源不可用且无历史样本时，将 `.collecting` 切换为 `.unavailable`。
    func markingUnavailableWhenEmpty() -> Self {
        guard status == .collecting else { return self }
        return Self(
            range: range,
            readBytes: readBytes,
            writeBytes: writeBytes,
            readCoveredDuration: readCoveredDuration,
            writeCoveredDuration: writeCoveredDuration,
            status: .unavailable
        )
    }
}

enum SamplingPolicy {
    static let historyWriteDebounce: Duration = .seconds(300)

    /// 退出路径等 flush 完成的上限。flush() 正常应在毫秒级完成；这个超时
    /// 只是防止磁盘异常等极端情况卡住 App 无法退出（Task C.2）。
    static let terminationFlushTimeout: Duration = .seconds(3)

    static func liveInterval(_ requested: TimeInterval) -> TimeInterval {
        [1, 2, 5, 10].contains(requested) ? requested : 2
    }

    static func diskCapacityInterval(_ cadence: DiskCapacityCadence) -> TimeInterval {
        cadence.rawValue
    }
}

private enum HistoryTier: String, Codable, Sendable, CaseIterable {
    case fifteenSeconds
    case oneMinute
    case fiveMinutes
    case thirtyMinutes

    var bucketWidth: TimeInterval {
        switch self {
        case .fifteenSeconds: return 15
        case .oneMinute: return 60
        case .fiveMinutes: return 5 * 60
        case .thirtyMinutes: return 30 * 60
        }
    }

    var retention: TimeInterval {
        switch self {
        case .fifteenSeconds: return 60 * 60
        case .oneMinute: return 5 * 60 * 60
        case .fiveMinutes: return 24 * 60 * 60
        case .thirtyMinutes: return 7 * 24 * 60 * 60
        }
    }

    static func tier(for range: HistoryRange) -> Self? {
        switch range {
        case .minute: return nil
        case .hour: return .fifteenSeconds
        case .fiveHours: return .oneMinute
        case .day: return .fiveMinutes
        case .week: return .thirtyMinutes
        }
    }
}

private struct AggregateBucket: Codable, Sendable, Equatable {
    let timestamp: Date
    var sum: Double
    var count: Int

    var average: Double { count > 0 ? sum / Double(count) : 0 }
}

private struct SeriesArchive: Codable, Sendable, Equatable {
    var tiers: [HistoryTier: [AggregateBucket]] = [:]
}

private struct NetworkTransferBucket: Codable, Sendable, Equatable {
    let timestamp: Date
    var downloadBytes: UInt64
    var uploadBytes: UInt64
    var downloadCoveredDuration: TimeInterval
    var uploadCoveredDuration: TimeInterval
}

private struct DiskTransferBucket: Codable, Sendable, Equatable {
    let timestamp: Date
    var readBytes: UInt64
    var writeBytes: UInt64
    var readCoveredDuration: TimeInterval
    var writeCoveredDuration: TimeInterval
}

/// 纯值归档模型。每条样本只进入真实时间桶；不插值、不补点。
///
/// `live` 有意不参与 Codable：重新启动后 1m 视图必须重新 warm up，
/// 不能把持久化聚合数据伪装成秒级实时历史。
struct MetricHistoryArchive: Codable, Sendable, Equatable {
    private static let currentSchemaVersion = 2
    private static let liveRetention: TimeInterval = 5 * 60
    private static let transferBucketWidth: TimeInterval = 15
    private static let transferRetention: TimeInterval = 24 * 60 * 60
    /// 每个持久化 CPU 归因桶最多保留的应用条目数，超出部分累加至 `otherCPUTimeNs` 保证磁盘体积有界。
    static let cpuAttributionTopKPerBucket = 16
    private static let cpuAttribution1mWidth: TimeInterval = 60
    private static let cpuAttribution1mRetention: TimeInterval = 60 * 60
    private static let cpuAttribution5mWidth: TimeInterval = 5 * 60
    private static let cpuAttribution5mRetention: TimeInterval = 24 * 60 * 60

    private var schemaVersion = currentSchemaVersion
    private var series: [MetricSeries: SeriesArchive] = [:]
    private var live: [MetricSeries: [MetricPoint]] = [:]
    private var networkTransferBuckets: [NetworkTransferBucket] = []
    private var liveNetworkTransfers: [NetworkTransferDelta] = []
    private var diskTransferBuckets: [DiskTransferBucket] = []
    private var liveDiskTransfers: [DiskTransferDelta] = []
    private var cpuAttribution1mBuckets: [CPUAttributionBucket] = []
    private var cpuAttribution5mBuckets: [CPUAttributionBucket] = []
    private var liveCPUAttributions: [CPUAttributionDelta] = []

    init() {}

    /// 显式实现而非交给编译器合成：下面 DEBUG 专用的调用/求值计数字段
    /// 不该参与相等性判断，否则 `==` 在 Debug / Release 构建下语义不一致。
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.schemaVersion == rhs.schemaVersion
            && lhs.series == rhs.series
            && lhs.live == rhs.live
            && lhs.networkTransferBuckets == rhs.networkTransferBuckets
            && lhs.liveNetworkTransfers == rhs.liveNetworkTransfers
            && lhs.diskTransferBuckets == rhs.diskTransferBuckets
            && lhs.liveDiskTransfers == rhs.liveDiskTransfers
            && lhs.cpuAttribution1mBuckets == rhs.cpuAttribution1mBuckets
            && lhs.cpuAttribution5mBuckets == rhs.cpuAttribution5mBuckets
            && lhs.liveCPUAttributions == rhs.liveCPUAttributions
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case series
        case networkTransferBuckets
        case diskTransferBuckets
        case cpuAttribution1mBuckets
        case cpuAttribution5mBuckets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion,
                in: container,
                debugDescription: "Unsupported history schema \(version)"
            )
        }
        schemaVersion = version
        series = try container.decode([MetricSeries: SeriesArchive].self, forKey: .series)
        networkTransferBuckets = try container.decodeIfPresent(
            [NetworkTransferBucket].self,
            forKey: .networkTransferBuckets
        ) ?? []
        diskTransferBuckets = try container.decodeIfPresent(
            [DiskTransferBucket].self,
            forKey: .diskTransferBuckets
        ) ?? []
        cpuAttribution1mBuckets = try container.decodeIfPresent(
            [CPUAttributionBucket].self,
            forKey: .cpuAttribution1mBuckets
        ) ?? []
        cpuAttribution5mBuckets = try container.decodeIfPresent(
            [CPUAttributionBucket].self,
            forKey: .cpuAttribution5mBuckets
        ) ?? []
        live = [:]
        liveNetworkTransfers = []
        liveDiskTransfers = []
        liveCPUAttributions = []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(series, forKey: .series)
        try container.encode(networkTransferBuckets, forKey: .networkTransferBuckets)
        try container.encode(diskTransferBuckets, forKey: .diskTransferBuckets)
        try container.encode(cpuAttribution1mBuckets, forKey: .cpuAttribution1mBuckets)
        try container.encode(cpuAttribution5mBuckets, forKey: .cpuAttribution5mBuckets)
    }

    #if DEBUG
    /// `dropExpiredPrefix` 被调用的次数。用于测试验证每一处调用点都真的在
    /// 走这个 helper——如果某处被内联改写绕过（比如换回 `removeAll`），
    /// 就算产出的数据完全正确，调用次数也会比预期少，从而被测出来。
    private(set) var dropExpiredPrefixCallCount = 0
    /// `dropExpiredPrefix` 循环体每执行一次（即每评估一次 `timestamp`）就计数一次。
    /// 用于测试验证摊还复杂度不随数组长度增长。
    private(set) var dropExpiredPrefixEvaluationCount = 0
    #endif

    /// 时间戳单调递增，过期元素恒在头部；只裁头，避免每次写入都全量扫描。
    ///
    /// 返回值是循环体对 `timestamp` 闭包的求值次数。Swift 的 `#if` 不能
    /// 拼在参数列表中间（试过、编译器拒绝），所以计数不走「多传两个 inout
    /// 参数」，而是让函数无条件算好、返回给调用方，由调用方在 `#if DEBUG`
    /// 里决定要不要累加进实例计数器；Release 下调用方直接丢弃返回值，
    /// 多出来的只是循环体内一次寄存器级的整数自增，可忽略不计。
    ///
    /// 两个计数器（见上）是 `MetricHistoryArchive` 的实例属性而不是
    /// `static`：这是值类型，每个实例天然有自己独立的存储，不会和其他
    /// 测试构造的 archive 实例共享可变状态（测试宿主里可能有已 cancel
    /// 但未 await 的采样任务残留一次 in-flight 写入，实例隔离让这类残留
    /// 不会跨实例污染计数）。
    @discardableResult
    private static func dropExpiredPrefix<T>(
        _ items: inout [T],
        cutoff: Date,
        timestamp: (T) -> Date
    ) -> Int {
        var expired = 0
        var evaluations = 0
        while expired < items.count {
            evaluations += 1
            guard timestamp(items[expired]) < cutoff else { break }
            expired += 1
        }
        if expired > 0 {
            items.removeFirst(expired)
        }
        return evaluations
    }

    mutating func record(_ metric: MetricSeries, value: Double, at timestamp: Date) {
        guard value.isFinite else { return }

        live[metric, default: []].append(MetricPoint(timestamp: timestamp, value: value))
        #if DEBUG
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.dropExpiredPrefix(
            &live[metric]!,
            cutoff: timestamp.addingTimeInterval(-Self.liveRetention),
            timestamp: \.timestamp
        )
        #else
        Self.dropExpiredPrefix(
            &live[metric]!,
            cutoff: timestamp.addingTimeInterval(-Self.liveRetention),
            timestamp: \.timestamp
        )
        #endif

        var metricArchive = series[metric] ?? SeriesArchive()
        for tier in HistoryTier.allCases {
            var buckets = metricArchive.tiers[tier] ?? []
            let bucketTime = floor(timestamp.timeIntervalSince1970 / tier.bucketWidth) * tier.bucketWidth
            let bucketDate = Date(timeIntervalSince1970: bucketTime)

            if let last = buckets.indices.last, buckets[last].timestamp == bucketDate {
                buckets[last].sum += value
                buckets[last].count += 1
            } else {
                buckets.append(AggregateBucket(timestamp: bucketDate, sum: value, count: 1))
            }

            let cutoff = timestamp.addingTimeInterval(-tier.retention)
            #if DEBUG
            dropExpiredPrefixCallCount += 1
            dropExpiredPrefixEvaluationCount += Self.dropExpiredPrefix(
                &buckets,
                cutoff: cutoff,
                timestamp: \.timestamp
            )
            #else
            Self.dropExpiredPrefix(&buckets, cutoff: cutoff, timestamp: \.timestamp)
            #endif
            metricArchive.tiers[tier] = buckets
        }
        series[metric] = metricArchive
    }

    mutating func recordNetworkTransfer(_ delta: NetworkTransferDelta) {
        guard delta.duration.isFinite, delta.duration > 0 else { return }

        liveNetworkTransfers.append(delta)
        #if DEBUG
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.dropExpiredPrefix(
            &liveNetworkTransfers,
            cutoff: delta.end.addingTimeInterval(-Self.liveRetention),
            timestamp: \.end
        )
        #else
        Self.dropExpiredPrefix(
            &liveNetworkTransfers,
            cutoff: delta.end.addingTimeInterval(-Self.liveRetention),
            timestamp: \.end
        )
        #endif

        let bucketTime = floor(
            delta.end.timeIntervalSince1970 / Self.transferBucketWidth
        ) * Self.transferBucketWidth
        let bucketDate = Date(timeIntervalSince1970: bucketTime)

        if let last = networkTransferBuckets.indices.last,
           networkTransferBuckets[last].timestamp == bucketDate {
            Self.add(delta, to: &networkTransferBuckets[last])
        } else {
            var bucket = NetworkTransferBucket(
                timestamp: bucketDate,
                downloadBytes: 0,
                uploadBytes: 0,
                downloadCoveredDuration: 0,
                uploadCoveredDuration: 0
            )
            Self.add(delta, to: &bucket)
            networkTransferBuckets.append(bucket)
        }

        let cutoff = delta.end.addingTimeInterval(-Self.transferRetention)
        #if DEBUG
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.dropExpiredPrefix(
            &networkTransferBuckets,
            cutoff: cutoff,
            timestamp: \.timestamp
        )
        #else
        Self.dropExpiredPrefix(&networkTransferBuckets, cutoff: cutoff, timestamp: \.timestamp)
        #endif
    }

    /// 记录一次物理磁盘连续采样之间的真实读写字节增量，维护 5 分钟内存明细与 24 小时跨桶守恒分摊的 15 秒桶。
    mutating func recordDiskTransfer(_ delta: DiskTransferDelta) {
        guard delta.duration.isFinite, delta.duration > 0 else { return }

        liveDiskTransfers.append(delta)
        #if DEBUG
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.dropExpiredPrefix(
            &liveDiskTransfers,
            cutoff: delta.end.addingTimeInterval(-Self.liveRetention),
            timestamp: \.end
        )
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.recordDiskTransferBuckets(
            delta,
            buckets: &diskTransferBuckets,
            bucketWidth: Self.transferBucketWidth,
            retention: Self.transferRetention
        )
        #else
        Self.dropExpiredPrefix(
            &liveDiskTransfers,
            cutoff: delta.end.addingTimeInterval(-Self.liveRetention),
            timestamp: \.end
        )
        Self.recordDiskTransferBuckets(
            delta,
            buckets: &diskTransferBuckets,
            bucketWidth: Self.transferBucketWidth,
            retention: Self.transferRetention
        )
        #endif
    }

    /// 将单次物理磁盘传输增量按时间交集比例守恒分摊至重叠的 15 秒有界持久化桶，并维护严格递增时间戳与对齐裁剪边界。
    @discardableResult
    private static func recordDiskTransferBuckets(
        _ delta: DiskTransferDelta,
        buckets: inout [DiskTransferBucket],
        bucketWidth: TimeInterval,
        retention: TimeInterval
    ) -> Int {
        let totalDuration = delta.duration
        guard totalDuration.isFinite, totalDuration > 0, bucketWidth > 0 else { return 0 }

        let startSec = delta.start.timeIntervalSince1970
        let endSec = delta.end.timeIntervalSince1970
        let earliestRelevantSec = max(startSec, endSec - retention - bucketWidth)
        let firstSlotStart = floor(earliestRelevantSec / bucketWidth) * bucketWidth
        let maxSlotCount = max(1, Int(ceil(retention / bucketWidth)) + 2)

        var slices: [(slotStart: TimeInterval, overlap: TimeInterval)] = []
        var slotStart = firstSlotStart
        var slotCount = 0
        while slotStart < endSec, slotCount < maxSlotCount {
            let slotEnd = slotStart + bucketWidth
            let overlapStart = max(startSec, slotStart)
            let overlapEnd = min(endSec, slotEnd)
            let overlap = overlapEnd - overlapStart
            if overlap > 0 {
                slices.append((slotStart: slotStart, overlap: overlap))
            }
            slotStart = slotEnd
            slotCount += 1
        }

        if !slices.isEmpty {
            let isTruncated = earliestRelevantSec > startSec
            let coveredFraction: Double
            if isTruncated {
                let coveredDuration = slices.reduce(0.0) { $0 + $1.overlap }
                coveredFraction = min(1.0, max(0.0, coveredDuration / totalDuration))
            } else {
                coveredFraction = 1.0
            }

            var remainingRead: UInt64? = delta.readBytes.map {
                isTruncated ? Self.scaledBytes($0, fraction: coveredFraction) : $0
            }
            var remainingWrite: UInt64? = delta.writeBytes.map {
                isTruncated ? Self.scaledBytes($0, fraction: coveredFraction) : $0
            }

            for (index, slice) in slices.enumerated() {
                let isLast = index == slices.count - 1
                let fraction = min(1.0, max(0.0, slice.overlap / totalDuration))

                let sliceRead: UInt64?
                if let totalRead = delta.readBytes, let rem = remainingRead {
                    if isLast {
                        sliceRead = rem
                        remainingRead = 0
                    } else {
                        let raw = Self.scaledBytes(totalRead, fraction: fraction)
                        let clamped = min(raw, rem)
                        sliceRead = clamped
                        remainingRead = rem - clamped
                    }
                } else {
                    sliceRead = nil
                }

                let sliceWrite: UInt64?
                if let totalWrite = delta.writeBytes, let rem = remainingWrite {
                    if isLast {
                        sliceWrite = rem
                        remainingWrite = 0
                    } else {
                        let raw = Self.scaledBytes(totalWrite, fraction: fraction)
                        let clamped = min(raw, rem)
                        sliceWrite = clamped
                        remainingWrite = rem - clamped
                    }
                } else {
                    sliceWrite = nil
                }

                Self.insertOrMergeDiskTransferBucket(
                    readBytes: sliceRead,
                    writeBytes: sliceWrite,
                    duration: slice.overlap,
                    bucketDate: Date(timeIntervalSince1970: slice.slotStart),
                    bucketWidth: bucketWidth,
                    buckets: &buckets
                )
            }
        }

        let referenceEnd = max(delta.end, buckets.last?.timestamp ?? delta.end)
        let cutoff = referenceEnd.addingTimeInterval(-retention)
        let alignedCutoff = Date(
            timeIntervalSince1970: floor(cutoff.timeIntervalSince1970 / bucketWidth) * bucketWidth
        )
        return Self.dropExpiredPrefix(&buckets, cutoff: alignedCutoff, timestamp: \.timestamp)
    }

    /// 按严格递增时间戳将分摊后的磁盘读写切片写入或合并到目标 15 秒桶，兼容正常追加与时钟回拨乱序写入。
    private static func insertOrMergeDiskTransferBucket(
        readBytes: UInt64?,
        writeBytes: UInt64?,
        duration: TimeInterval,
        bucketDate: Date,
        bucketWidth: TimeInterval,
        buckets: inout [DiskTransferBucket]
    ) {
        if let lastIndex = buckets.indices.last {
            let lastTimestamp = buckets[lastIndex].timestamp
            if lastTimestamp == bucketDate {
                Self.addDiskTransferSlice(
                    readBytes: readBytes,
                    writeBytes: writeBytes,
                    duration: duration,
                    bucketWidth: bucketWidth,
                    to: &buckets[lastIndex]
                )
                return
            }
            if bucketDate > lastTimestamp {
                var bucket = DiskTransferBucket(
                    timestamp: bucketDate,
                    readBytes: 0,
                    writeBytes: 0,
                    readCoveredDuration: 0,
                    writeCoveredDuration: 0
                )
                Self.addDiskTransferSlice(
                    readBytes: readBytes,
                    writeBytes: writeBytes,
                    duration: duration,
                    bucketWidth: bucketWidth,
                    to: &bucket
                )
                buckets.append(bucket)
                return
            }
            if let existingIndex = buckets.lastIndex(where: { $0.timestamp == bucketDate }) {
                Self.addDiskTransferSlice(
                    readBytes: readBytes,
                    writeBytes: writeBytes,
                    duration: duration,
                    bucketWidth: bucketWidth,
                    to: &buckets[existingIndex]
                )
                return
            }
            var bucket = DiskTransferBucket(
                timestamp: bucketDate,
                readBytes: 0,
                writeBytes: 0,
                readCoveredDuration: 0,
                writeCoveredDuration: 0
            )
            Self.addDiskTransferSlice(
                readBytes: readBytes,
                writeBytes: writeBytes,
                duration: duration,
                bucketWidth: bucketWidth,
                to: &bucket
            )
            let insertionIndex = buckets.firstIndex(where: { $0.timestamp > bucketDate }) ?? buckets.endIndex
            buckets.insert(bucket, at: insertionIndex)
            return
        }

        var bucket = DiskTransferBucket(
            timestamp: bucketDate,
            readBytes: 0,
            writeBytes: 0,
            readCoveredDuration: 0,
            writeCoveredDuration: 0
        )
        Self.addDiskTransferSlice(
            readBytes: readBytes,
            writeBytes: writeBytes,
            duration: duration,
            bucketWidth: bucketWidth,
            to: &bucket
        )
        buckets.append(bucket)
    }

    /// 按重叠时间比例缩放字节数并做非负与无溢出上界保护。
    private static func scaledBytes(_ value: UInt64, fraction: Double) -> UInt64 {
        guard value > 0, fraction.isFinite, fraction > 0 else { return 0 }
        if fraction >= 1.0 { return value }
        let scaled = (Double(value) * fraction).rounded()
        guard scaled.isFinite, scaled > 0 else { return 0 }
        if scaled >= Double(UInt64.max) { return value }
        return UInt64(scaled)
    }

    /// 记录一次采样周期的应用级 CPU 归因增量，维护 5 分钟内存明细及 1 分钟/5 分钟两层有界持久化桶。
    mutating func recordCPUAttribution(_ delta: CPUAttributionDelta) {
        guard delta.duration.isFinite, delta.duration > 0, delta.logicalCores > 0 else { return }

        liveCPUAttributions.append(delta)
        #if DEBUG
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.dropExpiredPrefix(
            &liveCPUAttributions,
            cutoff: delta.end.addingTimeInterval(-Self.liveRetention),
            timestamp: \.end
        )
        #else
        Self.dropExpiredPrefix(
            &liveCPUAttributions,
            cutoff: delta.end.addingTimeInterval(-Self.liveRetention),
            timestamp: \.end
        )
        #endif

        #if DEBUG
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.recordCPUAttributionTier(
            delta,
            buckets: &cpuAttribution1mBuckets,
            bucketWidth: Self.cpuAttribution1mWidth,
            retention: Self.cpuAttribution1mRetention
        )
        dropExpiredPrefixCallCount += 1
        dropExpiredPrefixEvaluationCount += Self.recordCPUAttributionTier(
            delta,
            buckets: &cpuAttribution5mBuckets,
            bucketWidth: Self.cpuAttribution5mWidth,
            retention: Self.cpuAttribution5mRetention
        )
        #else
        Self.recordCPUAttributionTier(
            delta,
            buckets: &cpuAttribution1mBuckets,
            bucketWidth: Self.cpuAttribution1mWidth,
            retention: Self.cpuAttribution1mRetention
        )
        Self.recordCPUAttributionTier(
            delta,
            buckets: &cpuAttribution5mBuckets,
            bucketWidth: Self.cpuAttribution5mWidth,
            retention: Self.cpuAttribution5mRetention
        )
        #endif
    }

    /// 将 CPU 归因增量按时间交集比例切分到所覆盖的每个有界时间桶，并保持桶时间戳严格递增以抵御系统时钟回拨。
    @discardableResult
    private static func recordCPUAttributionTier(
        _ delta: CPUAttributionDelta,
        buckets: inout [CPUAttributionBucket],
        bucketWidth: TimeInterval,
        retention: TimeInterval
    ) -> Int {
        let totalDuration = delta.duration
        guard totalDuration > 0, bucketWidth > 0 else { return 0 }

        let startSec = delta.start.timeIntervalSince1970
        let endSec = delta.end.timeIntervalSince1970
        let firstSlotStart = floor(startSec / bucketWidth) * bucketWidth
        let maxSlotCount = max(1, Int(ceil(retention / bucketWidth)) + 2)

        var slotStart = firstSlotStart
        var slotCount = 0
        while slotStart < endSec, slotCount < maxSlotCount {
            let slotEnd = slotStart + bucketWidth
            let overlapStart = max(startSec, slotStart)
            let overlapEnd = min(endSec, slotEnd)
            let overlap = overlapEnd - overlapStart
            if overlap > 0 {
                let fraction = min(1.0, max(0.0, overlap / totalDuration))
                let sliced = Self.proratedCPUAttributionDelta(
                    delta,
                    fraction: fraction,
                    start: Date(timeIntervalSince1970: overlapStart),
                    end: Date(timeIntervalSince1970: overlapEnd)
                )
                let bucketDate = Date(timeIntervalSince1970: slotStart)
                Self.insertOrMergeCPUAttributionBucket(
                    sliced,
                    bucketDate: bucketDate,
                    bucketWidth: bucketWidth,
                    buckets: &buckets
                )
            }
            slotStart = slotEnd
            slotCount += 1
        }

        let referenceEnd = max(delta.end, buckets.last?.timestamp ?? delta.end)
        let cutoff = referenceEnd.addingTimeInterval(-retention)
        // 对齐到桶起点的裁剪边界：只有整个 [timestamp, timestamp + bucketWidth) 均早于 cutoff 时才驱逐，
        // 避免提前丢弃仍覆盖窗口首部边界分钟的桶（最多保留 retention / bucketWidth + 1 个桶）。
        let alignedCutoff = Date(
            timeIntervalSince1970: floor(cutoff.timeIntervalSince1970 / bucketWidth) * bucketWidth
        )
        return Self.dropExpiredPrefix(&buckets, cutoff: alignedCutoff, timestamp: \.timestamp)
    }

    /// 按重叠时间比例生成切片增量，用于跨桶分摊或窗口边界裁剪。
    private static func proratedCPUAttributionDelta(
        _ delta: CPUAttributionDelta,
        fraction: Double,
        start: Date,
        end: Date
    ) -> CPUAttributionDelta {
        if fraction >= 1.0, start == delta.start, end == delta.end {
            return delta
        }
        var contributedSum: UInt64 = 0
        let scaledContributions: [AppCPUDeltaContribution] = delta.contributions.map { item in
            let scaledNs = Self.scaledNanoseconds(item.cpuTimeNs, fraction: fraction)
            contributedSum = Self.saturatingAdd(contributedSum, scaledNs)
            return AppCPUDeltaContribution(
                key: item.key,
                displayName: item.displayName,
                bundlePath: item.bundlePath,
                cpuTimeNs: scaledNs,
                instantRatio: item.instantRatio,
                processCount: item.processCount
            )
        }
        let scaledTracked = max(
            Self.scaledNanoseconds(delta.totalTrackedCPUTimeNs, fraction: fraction),
            contributedSum
        )
        return CPUAttributionDelta(
            start: start,
            end: end,
            logicalCores: delta.logicalCores,
            contributions: scaledContributions,
            totalTrackedCPUTimeNs: scaledTracked
        )
    }

    /// 按严格递增时间戳将归因切片写入或合并到目标时间桶，兼容正常追加与时钟回拨乱序写入。
    private static func insertOrMergeCPUAttributionBucket(
        _ sliced: CPUAttributionDelta,
        bucketDate: Date,
        bucketWidth: TimeInterval,
        buckets: inout [CPUAttributionBucket]
    ) {
        if let lastIndex = buckets.indices.last {
            let lastTimestamp = buckets[lastIndex].timestamp
            if lastTimestamp == bucketDate {
                Self.mergeCPUAttribution(sliced, into: &buckets[lastIndex], bucketWidth: bucketWidth)
                return
            }
            if bucketDate > lastTimestamp {
                var bucket = CPUAttributionBucket(
                    timestamp: bucketDate,
                    observedDuration: 0,
                    logicalCores: sliced.logicalCores,
                    entries: [],
                    otherCPUTimeNs: 0
                )
                Self.mergeCPUAttribution(sliced, into: &bucket, bucketWidth: bucketWidth)
                buckets.append(bucket)
                return
            }
            if let existingIndex = buckets.lastIndex(where: { $0.timestamp == bucketDate }) {
                Self.mergeCPUAttribution(sliced, into: &buckets[existingIndex], bucketWidth: bucketWidth)
                return
            }
            var bucket = CPUAttributionBucket(
                timestamp: bucketDate,
                observedDuration: 0,
                logicalCores: sliced.logicalCores,
                entries: [],
                otherCPUTimeNs: 0
            )
            Self.mergeCPUAttribution(sliced, into: &bucket, bucketWidth: bucketWidth)
            let insertionIndex = buckets.firstIndex(where: { $0.timestamp > bucketDate }) ?? buckets.endIndex
            buckets.insert(bucket, at: insertionIndex)
            return
        }

        var bucket = CPUAttributionBucket(
            timestamp: bucketDate,
            observedDuration: 0,
            logicalCores: sliced.logicalCores,
            entries: [],
            otherCPUTimeNs: 0
        )
        Self.mergeCPUAttribution(sliced, into: &bucket, bucketWidth: bucketWidth)
        buckets.append(bucket)
    }

    /// 按比例缩放纳秒计数并做非负与上界饱和保护。
    private static func scaledNanoseconds(_ value: UInt64, fraction: Double) -> UInt64 {
        guard value > 0, fraction.isFinite, fraction > 0 else { return 0 }
        if fraction >= 1.0 { return value }
        let scaled = (Double(value) * fraction).rounded()
        guard scaled.isFinite, scaled > 0 else { return 0 }
        if scaled >= Double(UInt64.max) { return .max }
        return UInt64(scaled)
    }

    func query(_ metric: MetricSeries, range: HistoryRange, now: Date) -> MetricHistoryResult {
        let cutoff = now.addingTimeInterval(-range.duration)
        let points: [MetricPoint]

        if let tier = HistoryTier.tier(for: range) {
            points = (series[metric]?.tiers[tier] ?? [])
                .lazy
                .filter { $0.timestamp >= cutoff && $0.timestamp <= now }
                .map { MetricPoint(timestamp: $0.timestamp, value: $0.average) }
        } else {
            points = (live[metric] ?? []).filter {
                $0.timestamp >= cutoff && $0.timestamp <= now
            }
        }

        let available = points.first.map {
            min(range.duration, max(0, now.timeIntervalSince($0.timestamp)))
        } ?? 0

        return MetricHistoryResult(
            range: range,
            points: points,
            availableDuration: available,
            isWarmingUp: available < range.duration * 0.9
        )
    }

    func queryNetworkTransfers(
        range: HistoryRange,
        now: Date
    ) -> NetworkRangeTransferTotals {
        let cutoff = now.addingTimeInterval(-range.duration)
        let downloadBytes: UInt64?
        let uploadBytes: UInt64?
        let downloadCoverage: TimeInterval
        let uploadCoverage: TimeInterval

        if range == .minute {
            let deltas = liveNetworkTransfers.filter {
                $0.end > cutoff && $0.end <= now
            }
            (downloadBytes, downloadCoverage) = Self.sumDirection(
                deltas.compactMap { delta in
                    delta.downloadBytes.map { ($0, delta.duration) }
                }
            )
            (uploadBytes, uploadCoverage) = Self.sumDirection(
                deltas.compactMap { delta in
                    delta.uploadBytes.map { ($0, delta.duration) }
                }
            )
        } else {
            // 字节差归属其结束时间所在的 15 秒桶。左边界最多包含一个边界桶，
            // 比从 1/5 分钟平均速率积分更可控，同时把持久化规模限制在约 5760 桶。
            let bucketCutoff = floor(
                cutoff.timeIntervalSince1970 / Self.transferBucketWidth
            ) * Self.transferBucketWidth
            let buckets = networkTransferBuckets.filter {
                $0.timestamp.timeIntervalSince1970 >= bucketCutoff
                    && $0.timestamp <= now
            }
            (downloadBytes, downloadCoverage) = Self.sumDirection(
                buckets.compactMap { bucket in
                    bucket.downloadCoveredDuration > 0
                        ? (bucket.downloadBytes, bucket.downloadCoveredDuration)
                        : nil
                }
            )
            (uploadBytes, uploadCoverage) = Self.sumDirection(
                buckets.compactMap { bucket in
                    bucket.uploadCoveredDuration > 0
                        ? (bucket.uploadBytes, bucket.uploadCoveredDuration)
                        : nil
                }
            )
        }

        let boundedDownloadCoverage = min(range.duration, downloadCoverage)
        let boundedUploadCoverage = min(range.duration, uploadCoverage)
        let hasCoverage = boundedDownloadCoverage > 0 || boundedUploadCoverage > 0
        let completeThreshold = range.duration * 0.9
        let status: NetworkTransferCoverageStatus
        if boundedDownloadCoverage >= completeThreshold,
           boundedUploadCoverage >= completeThreshold {
            status = .complete
        } else if hasCoverage {
            status = .partial
        } else {
            status = .collecting
        }

        return NetworkRangeTransferTotals(
            range: range,
            downloadBytes: downloadBytes,
            uploadBytes: uploadBytes,
            downloadCoveredDuration: boundedDownloadCoverage,
            uploadCoveredDuration: boundedUploadCoverage,
            status: status
        )
    }

    func persistedBucketCount(for metric: MetricSeries, range: HistoryRange) -> Int {
        guard let tier = HistoryTier.tier(for: range) else { return 0 }
        return series[metric]?.tiers[tier]?.count ?? 0
    }

    func persistedNetworkTransferBucketCount() -> Int {
        networkTransferBuckets.count
    }

    /// 查询所选时间窗口内物理磁盘累计读取与写入总量及覆盖状态。
    func queryDiskTransfers(
        range: HistoryRange,
        now: Date
    ) -> DiskRangeTransferTotals {
        let cutoff = now.addingTimeInterval(-range.duration)
        let readBytes: UInt64?
        let writeBytes: UInt64?
        let readCoverage: TimeInterval
        let writeCoverage: TimeInterval

        if range == .minute {
            let deltas = liveDiskTransfers.filter {
                $0.end > cutoff && $0.end <= now
            }
            var readEntries: [(bytes: UInt64, duration: TimeInterval)] = []
            var writeEntries: [(bytes: UInt64, duration: TimeInterval)] = []
            for delta in deltas {
                guard delta.duration > 0 else { continue }
                let overlapStart = max(delta.start, cutoff)
                let overlap = delta.end.timeIntervalSince(overlapStart)
                guard overlap > 0 else { continue }
                let isPartial = overlap < delta.duration
                let fraction = isPartial ? min(1.0, max(0.0, overlap / delta.duration)) : 1.0
                if let bytes = delta.readBytes {
                    let scaled = isPartial ? Self.scaledBytes(bytes, fraction: fraction) : bytes
                    readEntries.append((scaled, overlap))
                }
                if let bytes = delta.writeBytes {
                    let scaled = isPartial ? Self.scaledBytes(bytes, fraction: fraction) : bytes
                    writeEntries.append((scaled, overlap))
                }
            }
            (readBytes, readCoverage) = Self.sumDirection(readEntries)
            (writeBytes, writeCoverage) = Self.sumDirection(writeEntries)
        } else {
            let bucketCutoff = floor(
                cutoff.timeIntervalSince1970 / Self.transferBucketWidth
            ) * Self.transferBucketWidth
            let buckets = diskTransferBuckets.filter {
                $0.timestamp.timeIntervalSince1970 >= bucketCutoff
                    && $0.timestamp <= now
            }
            (readBytes, readCoverage) = Self.sumDirection(
                buckets.compactMap { bucket in
                    bucket.readCoveredDuration > 0
                        ? (bucket.readBytes, bucket.readCoveredDuration)
                        : nil
                }
            )
            (writeBytes, writeCoverage) = Self.sumDirection(
                buckets.compactMap { bucket in
                    bucket.writeCoveredDuration > 0
                        ? (bucket.writeBytes, bucket.writeCoveredDuration)
                        : nil
                }
            )
        }

        let boundedReadCoverage = min(range.duration, readCoverage)
        let boundedWriteCoverage = min(range.duration, writeCoverage)
        let hasCoverage = boundedReadCoverage > 0 || boundedWriteCoverage > 0
        let completeThreshold = range.duration * 0.9
        let status: NetworkTransferCoverageStatus
        if boundedReadCoverage >= completeThreshold,
           boundedWriteCoverage >= completeThreshold {
            status = .complete
        } else if hasCoverage {
            status = .partial
        } else {
            status = .collecting
        }

        return DiskRangeTransferTotals(
            range: range,
            readBytes: readBytes,
            writeBytes: writeBytes,
            readCoveredDuration: boundedReadCoverage,
            writeCoveredDuration: boundedWriteCoverage,
            status: status
        )
    }

    /// 返回当前已持久化的磁盘读写汇总桶数量（供测试校验有界性）。
    func persistedDiskTransferBucketCount() -> Int {
        diskTransferBuckets.count
    }

    /// 返回当前已持久化的 1 分钟粒度 CPU 归因桶数量（供测试校验有界性）。
    func persistedCPUAttribution1mBucketCount() -> Int {
        cpuAttribution1mBuckets.count
    }

    /// 返回当前已持久化的 5 分钟粒度 CPU 归因桶数量（供测试校验有界性）。
    func persistedCPUAttribution5mBucketCount() -> Int {
        cpuAttribution5mBuckets.count
    }

    /// 聚合指定时间窗口内的近期大头应用 CPU 消耗分布及真实观测覆盖度。
    func queryCPUAttribution(
        range: HistoryRange,
        now: Date,
        limit: Int = 10
    ) -> RecentAppCPURanking {
        let clampedLimit = max(1, limit)
        let cutoff = now.addingTimeInterval(-range.duration)

        struct RunningAppAggregate {
            let key: AppAttributionKey
            var displayName: String
            var bundlePath: String?
            var cpuTimeNs: UInt64
            var peakRatio: Double
            var maxProcessCount: Int
        }

        var aggregatesByKey: [AppAttributionKey: RunningAppAggregate] = [:]
        var rawObservedDuration: TimeInterval = 0
        var weightedCoreSeconds: Double = 0
        var otherCPUTimeNs: UInt64 = 0
        var totalTrackedCPUTimeNs: UInt64 = 0

        if range == .minute {
            let overlappingDeltas = liveCPUAttributions.filter { $0.end > cutoff && $0.start < now }
            for rawDelta in overlappingDeltas {
                guard rawDelta.duration > 0 else { continue }
                let overlapStart = max(rawDelta.start, cutoff)
                let overlapEnd = min(rawDelta.end, now)
                let overlap = overlapEnd.timeIntervalSince(overlapStart)
                guard overlap > 0 else { continue }

                let fraction = min(1.0, max(0.0, overlap / rawDelta.duration))
                let delta = Self.proratedCPUAttributionDelta(
                    rawDelta,
                    fraction: fraction,
                    start: overlapStart,
                    end: overlapEnd
                )
                rawObservedDuration += delta.duration
                weightedCoreSeconds += delta.duration * Double(max(1, delta.logicalCores))
                totalTrackedCPUTimeNs = Self.saturatingAdd(totalTrackedCPUTimeNs, delta.totalTrackedCPUTimeNs)
                var contributedNs: UInt64 = 0
                for item in delta.contributions {
                    contributedNs = Self.saturatingAdd(contributedNs, item.cpuTimeNs)
                    if var existing = aggregatesByKey[item.key] {
                        existing.cpuTimeNs = Self.saturatingAdd(existing.cpuTimeNs, item.cpuTimeNs)
                        existing.peakRatio = max(existing.peakRatio, Self.clampedRatio(item.instantRatio))
                        existing.maxProcessCount = max(existing.maxProcessCount, item.processCount)
                        if !item.displayName.isEmpty { existing.displayName = item.displayName }
                        if let path = item.bundlePath { existing.bundlePath = path }
                        aggregatesByKey[item.key] = existing
                    } else {
                        aggregatesByKey[item.key] = RunningAppAggregate(
                            key: item.key,
                            displayName: item.displayName,
                            bundlePath: item.bundlePath,
                            cpuTimeNs: item.cpuTimeNs,
                            peakRatio: Self.clampedRatio(item.instantRatio),
                            maxProcessCount: max(1, item.processCount)
                        )
                    }
                }
                if delta.totalTrackedCPUTimeNs > contributedNs {
                    otherCPUTimeNs = Self.saturatingAdd(otherCPUTimeNs, delta.totalTrackedCPUTimeNs - contributedNs)
                }
            }
        } else {
            let (sourceBuckets, bucketWidth): ([CPUAttributionBucket], TimeInterval) =
                range == .hour
                    ? (cpuAttribution1mBuckets, Self.cpuAttribution1mWidth)
                    : (cpuAttribution5mBuckets, Self.cpuAttribution5mWidth)
            let bucketCutoff = floor(cutoff.timeIntervalSince1970 / bucketWidth) * bucketWidth
            let matchingBuckets = sourceBuckets.filter {
                $0.timestamp.timeIntervalSince1970 >= bucketCutoff && $0.timestamp <= now
            }

            for bucket in matchingBuckets {
                guard bucket.observedDuration > 0 else { continue }
                rawObservedDuration += bucket.observedDuration
                weightedCoreSeconds += bucket.observedDuration * Double(max(1, bucket.logicalCores))
                otherCPUTimeNs = Self.saturatingAdd(otherCPUTimeNs, bucket.otherCPUTimeNs)
                totalTrackedCPUTimeNs = Self.saturatingAdd(totalTrackedCPUTimeNs, bucket.otherCPUTimeNs)
                for item in bucket.entries {
                    totalTrackedCPUTimeNs = Self.saturatingAdd(totalTrackedCPUTimeNs, item.cpuTimeNs)
                    if var existing = aggregatesByKey[item.key] {
                        existing.cpuTimeNs = Self.saturatingAdd(existing.cpuTimeNs, item.cpuTimeNs)
                        existing.peakRatio = max(existing.peakRatio, Self.clampedRatio(item.peakRatio))
                        existing.maxProcessCount = max(existing.maxProcessCount, item.maxProcessCount)
                        if !item.displayName.isEmpty { existing.displayName = item.displayName }
                        if let path = item.bundlePath { existing.bundlePath = path }
                        aggregatesByKey[item.key] = existing
                    } else {
                        aggregatesByKey[item.key] = RunningAppAggregate(
                            key: item.key,
                            displayName: item.displayName,
                            bundlePath: item.bundlePath,
                            cpuTimeNs: item.cpuTimeNs,
                            peakRatio: Self.clampedRatio(item.peakRatio),
                            maxProcessCount: max(1, item.maxProcessCount)
                        )
                    }
                }
            }
        }

        let boundedObserved = min(range.duration, max(0, rawObservedDuration))
        guard boundedObserved > 0 else {
            return .empty(range)
        }

        let effectiveCores = rawObservedDuration > 0
            ? max(1.0, weightedCoreSeconds / rawObservedDuration)
            : Double(ProcessProvider.logicalCores)
        // 分母使用与累计 `cpuSeconds` 严格同口径的真实观测总核秒数，避免边界桶导致均值虚高。
        let capacityCoreSeconds = rawObservedDuration * effectiveCores
        let sortedAggregates = aggregatesByKey.values
            .filter { $0.cpuTimeNs > 0 || $0.peakRatio > 0 }
            .sorted { lhs, rhs in
                if lhs.cpuTimeNs != rhs.cpuTimeNs { return lhs.cpuTimeNs > rhs.cpuTimeNs }
                if lhs.peakRatio != rhs.peakRatio { return lhs.peakRatio > rhs.peakRatio }
                return lhs.key.rawKey < rhs.key.rawKey
            }

        let topSlice = sortedAggregates.prefix(clampedLimit)
        if sortedAggregates.count > clampedLimit {
            for overflowItem in sortedAggregates.dropFirst(clampedLimit) {
                otherCPUTimeNs = Self.saturatingAdd(otherCPUTimeNs, overflowItem.cpuTimeNs)
            }
        }

        let entries: [RecentAppCPUEntry] = topSlice.map { item in
            let cpuSeconds = Double(item.cpuTimeNs) / 1_000_000_000.0
            let avgRatio = capacityCoreSeconds > 0
                ? Self.clampedRatio(cpuSeconds / capacityCoreSeconds)
                : 0
            let share = totalTrackedCPUTimeNs > 0
                ? Self.clampedRatio(Double(item.cpuTimeNs) / Double(totalTrackedCPUTimeNs))
                : 0
            return RecentAppCPUEntry(
                key: item.key,
                displayName: item.displayName,
                bundlePath: item.bundlePath,
                cpuSeconds: cpuSeconds,
                windowAverageRatio: avgRatio,
                shareOfTotalCPU: share,
                peakRatio: item.peakRatio,
                maxProcessCount: item.maxProcessCount,
                isRunningNow: false,
                activeProcesses: [],
                primaryActionProcess: nil
            )
        }

        let status: CPUAttributionCoverageStatus =
            boundedObserved >= range.duration * 0.9 ? .complete : .partial

        return RecentAppCPURanking(
            range: range,
            entries: entries,
            observedDuration: boundedObserved,
            otherCPUSeconds: Double(otherCPUTimeNs) / 1_000_000_000.0,
            status: status
        )
    }

    /// 将单次 CPU 归因增量合并进指定时间桶，钳位观测覆盖时长并按 Top-K 裁切尾部写入 `otherCPUTimeNs`。
    private static func mergeCPUAttribution(
        _ delta: CPUAttributionDelta,
        into bucket: inout CPUAttributionBucket,
        bucketWidth: TimeInterval
    ) {
        bucket.observedDuration = min(bucketWidth, bucket.observedDuration + delta.duration)
        bucket.logicalCores = max(1, delta.logicalCores)

        var entriesByKey = Dictionary(
            bucket.entries.map { ($0.key, $0) },
            uniquingKeysWith: { lhs, rhs in
                CPUAttributionBucketEntry(
                    key: lhs.key,
                    displayName: rhs.displayName.isEmpty ? lhs.displayName : rhs.displayName,
                    bundlePath: rhs.bundlePath ?? lhs.bundlePath,
                    cpuTimeNs: saturatingAdd(lhs.cpuTimeNs, rhs.cpuTimeNs),
                    peakRatio: max(lhs.peakRatio, rhs.peakRatio),
                    maxProcessCount: max(lhs.maxProcessCount, rhs.maxProcessCount)
                )
            }
        )
        var accountedNs: UInt64 = 0
        for item in delta.contributions {
            accountedNs = saturatingAdd(accountedNs, item.cpuTimeNs)
            let clampedPeak = clampedRatio(item.instantRatio)
            if var existing = entriesByKey[item.key] {
                existing.cpuTimeNs = saturatingAdd(existing.cpuTimeNs, item.cpuTimeNs)
                existing.peakRatio = max(existing.peakRatio, clampedPeak)
                existing.maxProcessCount = max(existing.maxProcessCount, item.processCount)
                if !item.displayName.isEmpty { existing.displayName = item.displayName }
                if let path = item.bundlePath { existing.bundlePath = path }
                entriesByKey[item.key] = existing
            } else {
                entriesByKey[item.key] = CPUAttributionBucketEntry(
                    key: item.key,
                    displayName: item.displayName,
                    bundlePath: item.bundlePath,
                    cpuTimeNs: item.cpuTimeNs,
                    peakRatio: clampedPeak,
                    maxProcessCount: max(1, item.processCount)
                )
            }
        }
        if delta.totalTrackedCPUTimeNs > accountedNs {
            bucket.otherCPUTimeNs = saturatingAdd(
                bucket.otherCPUTimeNs,
                delta.totalTrackedCPUTimeNs - accountedNs
            )
        }

        let sorted = entriesByKey.values.sorted { lhs, rhs in
            if lhs.cpuTimeNs != rhs.cpuTimeNs { return lhs.cpuTimeNs > rhs.cpuTimeNs }
            if lhs.peakRatio != rhs.peakRatio { return lhs.peakRatio > rhs.peakRatio }
            return lhs.key.rawKey < rhs.key.rawKey
        }
        if sorted.count > cpuAttributionTopKPerBucket {
            bucket.entries = Array(sorted.prefix(cpuAttributionTopKPerBucket))
            for spilled in sorted.dropFirst(cpuAttributionTopKPerBucket) {
                bucket.otherCPUTimeNs = saturatingAdd(bucket.otherCPUTimeNs, spilled.cpuTimeNs)
            }
        } else {
            bucket.entries = sorted
        }
    }

    /// 饱和加法，防止 `UInt64` 累计纳秒在极端多核长周期下发生算术溢出。
    private static func saturatingAdd(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : sum
    }

    /// 将比例值钳位至有限区间 `0...1`，非有限输入回退为 `0`。
    private static func clampedRatio(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    /// 将单槽读写分摊切片累加至目标 15 秒磁盘传输桶，并对每桶覆盖时长做 `<= bucketWidth` 钳位。
    private static func addDiskTransferSlice(
        readBytes: UInt64?,
        writeBytes: UInt64?,
        duration: TimeInterval,
        bucketWidth: TimeInterval,
        to bucket: inout DiskTransferBucket
    ) {
        if let readBytes {
            let addition = bucket.readBytes.addingReportingOverflow(readBytes)
            if !addition.overflow {
                bucket.readBytes = addition.partialValue
                bucket.readCoveredDuration = min(
                    bucketWidth,
                    bucket.readCoveredDuration + duration
                )
            }
        }
        if let writeBytes {
            let addition = bucket.writeBytes.addingReportingOverflow(writeBytes)
            if !addition.overflow {
                bucket.writeBytes = addition.partialValue
                bucket.writeCoveredDuration = min(
                    bucketWidth,
                    bucket.writeCoveredDuration + duration
                )
            }
        }
    }

    private static func add(
        _ delta: NetworkTransferDelta,
        to bucket: inout NetworkTransferBucket
    ) {
        if let downloadBytes = delta.downloadBytes {
            let addition = bucket.downloadBytes.addingReportingOverflow(downloadBytes)
            if !addition.overflow {
                bucket.downloadBytes = addition.partialValue
                bucket.downloadCoveredDuration += delta.duration
            }
        }
        if let uploadBytes = delta.uploadBytes {
            let addition = bucket.uploadBytes.addingReportingOverflow(uploadBytes)
            if !addition.overflow {
                bucket.uploadBytes = addition.partialValue
                bucket.uploadCoveredDuration += delta.duration
            }
        }
    }

    private static func sumDirection(
        _ values: [(bytes: UInt64, duration: TimeInterval)]
    ) -> (bytes: UInt64?, duration: TimeInterval) {
        guard !values.isEmpty else { return (nil, 0) }
        var total: UInt64 = 0
        var duration: TimeInterval = 0
        for value in values {
            let addition = total.addingReportingOverflow(value.bytes)
            guard !addition.overflow else { return (nil, 0) }
            total = addition.partialValue
            duration += value.duration
        }
        return (total, duration)
    }

    /// 统计当前归档中所有有界聚合桶数量及真实样本起止时间跨度，供 Settings 存储治理展示。
    func stats(fileURL: URL?, fileSizeBytes: UInt64?) -> MetricHistoryStorageStats {
        var seriesCount = 0
        var oldest: Date?
        var newest: Date?

        func recordTimestamp(_ date: Date) {
            if let currentOldest = oldest {
                if date < currentOldest { oldest = date }
            } else {
                oldest = date
            }
            if let currentNewest = newest {
                if date > currentNewest { newest = date }
            } else {
                newest = date
            }
        }

        for archive in series.values {
            for buckets in archive.tiers.values {
                seriesCount += buckets.count
                if let first = buckets.first { recordTimestamp(first.timestamp) }
                if let last = buckets.last { recordTimestamp(last.timestamp) }
            }
        }

        let transferCount = networkTransferBuckets.count + diskTransferBuckets.count
        if let first = networkTransferBuckets.first { recordTimestamp(first.timestamp) }
        if let last = networkTransferBuckets.last { recordTimestamp(last.timestamp) }
        if let first = diskTransferBuckets.first { recordTimestamp(first.timestamp) }
        if let last = diskTransferBuckets.last { recordTimestamp(last.timestamp) }

        let attributionCount = cpuAttribution1mBuckets.count + cpuAttribution5mBuckets.count
        if let first = cpuAttribution1mBuckets.first { recordTimestamp(first.timestamp) }
        if let last = cpuAttribution1mBuckets.last { recordTimestamp(last.timestamp) }
        if let first = cpuAttribution5mBuckets.first { recordTimestamp(first.timestamp) }
        if let last = cpuAttribution5mBuckets.last { recordTimestamp(last.timestamp) }

        return MetricHistoryStorageStats(
            fileURL: fileURL,
            fileSizeBytes: fileSizeBytes,
            seriesBucketCount: seriesCount,
            transferBucketCount: transferCount,
            cpuAttributionBucketCount: attributionCount,
            oldestSampleAt: oldest,
            newestSampleAt: newest
        )
    }

    /// 返回脱敏后的归档副本用于 JSON 导出：清除本机 `.app` 路径，并将 `exec:` / `app:` 与任何含 `/` 的路径标识收缩为仅含末级文件名，合并脱敏后碰撞的键，防止泄露本机目录与用户名。
    func sanitizedForExport() -> MetricHistoryArchive {
        var copy = self
        copy.cpuAttribution1mBuckets = Self.sanitizeCPUAttributionBuckets(cpuAttribution1mBuckets)
        copy.cpuAttribution5mBuckets = Self.sanitizeCPUAttributionBuckets(cpuAttribution5mBuckets)
        return copy
    }

    /// 脱敏单组 CPU 归因持久化桶内的本机路径元数据，并对脱敏后键冲突条目按累计耗时合并。
    private static func sanitizeCPUAttributionBuckets(
        _ buckets: [CPUAttributionBucket]
    ) -> [CPUAttributionBucket] {
        buckets.map { bucket in
            var sanitizedBucket = bucket
            var mergedByKey: [AppAttributionKey: CPUAttributionBucketEntry] = [:]
            for entry in bucket.entries {
                let sanitizedKey = sanitizeAttributionKey(entry.key)
                let sanitizedDisplayName = sanitizePathLikeText(entry.displayName)
                if var existing = mergedByKey[sanitizedKey] {
                    existing.cpuTimeNs = existing.cpuTimeNs.addingReportingOverflow(entry.cpuTimeNs).overflow
                        ? UInt64.max
                        : existing.cpuTimeNs + entry.cpuTimeNs
                    existing.peakRatio = max(existing.peakRatio, entry.peakRatio)
                    existing.maxProcessCount = max(existing.maxProcessCount, entry.maxProcessCount)
                    mergedByKey[sanitizedKey] = existing
                } else {
                    mergedByKey[sanitizedKey] = CPUAttributionBucketEntry(
                        key: sanitizedKey,
                        displayName: sanitizedDisplayName,
                        bundlePath: nil,
                        cpuTimeNs: entry.cpuTimeNs,
                        peakRatio: entry.peakRatio,
                        maxProcessCount: entry.maxProcessCount
                    )
                }
            }
            sanitizedBucket.entries = mergedByKey.values.sorted { lhs, rhs in
                if lhs.cpuTimeNs != rhs.cpuTimeNs {
                    return lhs.cpuTimeNs > rhs.cpuTimeNs
                }
                return lhs.key.rawKey < rhs.key.rawKey
            }
            return sanitizedBucket
        }
    }

    /// 将归因键中的 `exec:`、`app:` 或任意包含目录分隔符的原始路径收缩为安全的末级文件名，空路径绝不回退为当前工作目录。
    private static func sanitizeAttributionKey(_ key: AppAttributionKey) -> AppAttributionKey {
        let prefixes = ["exec:", "app:", "proc:"]
        for prefix in prefixes where key.rawKey.hasPrefix(prefix) {
            let payload = String(key.rawKey.dropFirst(prefix.count))
            if prefix == "exec:" || prefix == "app:" || payload.contains("/") {
                let component = safeBasename(from: payload)
                return AppAttributionKey(rawKey: "\(prefix)\(component)", kind: key.kind)
            }
            return key
        }
        if key.rawKey.contains("/") {
            return AppAttributionKey(rawKey: safeBasename(from: key.rawKey), kind: key.kind)
        }
        return key
    }

    /// 若展示名含目录分隔符则仅保留末级文件名，避免相对/绝对路径进入导出 JSON。
    private static func sanitizePathLikeText(_ text: String) -> String {
        guard text.contains("/") else { return text }
        return safeBasename(from: text)
    }

    /// 从路径字符串提取不含目录层级的末级组件；空串、根路径或相对导航段一律回退为 `"unknown"`。
    private static func safeBasename(from rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }
        let parts = trimmed.split(separator: "/").map(String.init)
        guard let last = parts.last,
              !last.isEmpty,
              last != ".",
              last != ".." else {
            return "unknown"
        }
        return last
    }
}

/// 本地历史归档的实时存储统计摘要，供 Settings「History」治理卡展示，不暴露给外部导出载荷。
struct MetricHistoryStorageStats: Equatable, Sendable {
    let fileURL: URL?
    let fileSizeBytes: UInt64?
    let seriesBucketCount: Int
    let transferBucketCount: Int
    let cpuAttributionBucketCount: Int
    let oldestSampleAt: Date?
    let newestSampleAt: Date?

    /// 全部持久化有界时间桶总数（序列聚合桶 + 读写流量桶 + 应用级 CPU 归因桶）。
    var totalBucketCount: Int {
        seriesBucketCount + transferBucketCount + cpuAttributionBucketCount
    }
}

/// 面向用户手动导出的纯净 JSON 诊断快照（不含本机路径、凭据、账号邮箱或公网 IP）。
struct MetricHistoryExportPayload: Codable, Sendable {
    let schemaVersion: Int
    let exportedAt: Date
    let appVersion: String
    let seriesBucketCount: Int
    let transferBucketCount: Int
    let cpuAttributionBucketCount: Int
    let archive: MetricHistoryArchive
}

actor MetricHistoryStore {
    static let shared = MetricHistoryStore()

    private let fileURL: URL?
    private var archive: MetricHistoryArchive
    private var isDirty = false
    private var isLoaded = false
    private var hasTransientReadFailure = false
    private var pendingSave: Task<Void, Never>?
    /// 单调递增的去抖写盘代次，防止旧定时任务在 `clearAll()` / `flush()` 后竞态清空新 `pendingSave`。
    private var saveGeneration: UInt64 = 0

    init(fileURL: URL? = MetricHistoryStore.defaultFileURL()) {
        self.fileURL = fileURL
        self.archive = MetricHistoryArchive()
    }

    /// 显式加载，替代原先 init 里的同步读盘 + 解码。
    ///
    /// `MetricHistoryStore.shared` 会通过多个 ViewModel 初始化参数默认值
    /// （`historyStore: MetricHistoryStore = .shared`）在 AppDelegate 构造
    /// stored property 时被首次触发，发生在主线程的 App 启动路径上；本机
    /// 实测归档文件已达 1.1 MB，同步读盘 + 解码会阻塞主线程。调用方必须
    /// 等 load() 完成后再启动采样，否则首批样本会先写进空归档，随后被
    /// 这里加载的内容覆盖掉。
    ///
    /// 只在首次调用时生效：重复调用是 no-op，不会用磁盘内容覆盖已经在
    /// 内存里的状态（这也是迁移只做一次的保证之一）。
    /// Loads the persisted binary archive (or migrates `history-v2.json` on first launch).
    /// Marks `isLoaded = true` only after reading/migration resolves cleanly; transient non-ENOENT
    /// read errors leave `isLoaded = false` and guard against overwriting the unread file on disk.
    func load() async {
        guard let fileURL, !isLoaded else { return }

        do {
            let data = try Data(contentsOf: fileURL)
            do {
                archive = try PropertyListDecoder().decode(MetricHistoryArchive.self, from: data)
            } catch {
                Log.history.error(
                    "Failed to decode metric history archive at \(fileURL.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
                preserveUnreadableFile(at: fileURL)
            }
            hasTransientReadFailure = false
            isLoaded = true
            return
        } catch where !Self.isMissingFileError(error) {
            Log.history.error(
                "Failed to read metric history archive at \(fileURL.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            hasTransientReadFailure = true
            return
        } catch {
            // Expected on first launch before a history archive exists.
        }

        if migrateLegacyArchiveIfPresent(besideNewFile: fileURL) {
            hasTransientReadFailure = false
            isLoaded = true
        } else {
            hasTransientReadFailure = true
        }
    }

    /// 新格式文件不存在时，一次性尝试从旧版 JSON 归档（history-v2.json）
    /// 迁移，避免旧用户的历史无声消失。迁移成功后旧文件改名保留（不删），
    /// 新文件写入磁盘；下次启动 load() 会在上面的分支里直接读到新文件，
    /// 不会再走到这里，因此迁移只发生一次。返回 `false` 表示遇到瞬态 IO 失败，
    /// 应保留重试能力而不要置 `isLoaded = true`。
    ///
    /// Clears any prior `hasTransientReadFailure` immediately before calling `persistIfNeeded()`
    /// so a `load()` retry writes `history-v3.plist` to disk before renaming `history-v2.json`
    /// to `.migrated`. If reading or persisting fails, keeps `hasTransientReadFailure = true` and
    /// leaves `history-v2.json` untouched on disk.
    private func migrateLegacyArchiveIfPresent(besideNewFile newFileURL: URL) -> Bool {
        let legacyURL = newFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("history-v2.json", isDirectory: false)
        let legacyData: Data
        do {
            legacyData = try Data(contentsOf: legacyURL)
        } catch where !Self.isMissingFileError(error) {
            Log.history.warning(
                "Failed to read legacy history archive at \(legacyURL.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            hasTransientReadFailure = true
            return false
        } catch {
            return true
        }

        let migrated: MetricHistoryArchive
        do {
            migrated = try JSONDecoder().decode(MetricHistoryArchive.self, from: legacyData)
        } catch {
            Log.history.error(
                "Failed to decode legacy history archive at \(legacyURL.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            preserveUnreadableFile(at: legacyURL)
            return true
        }

        archive = migrated
        isDirty = true
        // Clear any transient read failure from an earlier failed load() attempt so
        // persistIfNeeded() writes history-v3.plist before renaming history-v2.json.
        hasTransientReadFailure = false
        do {
            try persistIfNeeded()
        } catch {
            // 新文件没写成功：恢复瞬态失败标记并保留原旧文件，避免在未落盘时误改名为 .migrated。
            hasTransientReadFailure = true
            Log.history.error(
                "Failed to persist migrated history archive: \(error.localizedDescription, privacy: .private)"
            )
            return false
        }

        let backup = legacyURL.appendingPathExtension("migrated")
        Self.removeBackupIfPresent(at: backup)
        do {
            try FileManager.default.moveItem(at: legacyURL, to: backup)
        } catch {
            Log.history.warning(
                "Failed to rename migrated history archive to \(backup.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
        }
        return true
    }

    /// 无法解析的文件不静默丢弃：改名保留一份并记录诊断日志，再从空归档开始。
    private func preserveUnreadableFile(at fileURL: URL) {
        let backup = fileURL.appendingPathExtension("corrupt")
        Self.removeBackupIfPresent(at: backup)
        do {
            try FileManager.default.moveItem(at: fileURL, to: backup)
        } catch {
            Log.history.warning(
                "Failed to preserve unreadable history archive at \(backup.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
        }
        archive = MetricHistoryArchive()
    }

    func record(_ metric: MetricSeries, value: Double, at timestamp: Date = Date()) {
        archive.record(metric, value: value, at: timestamp)
        isDirty = true
        scheduleSaveIfNeeded()
    }

    func recordNetworkTransfer(_ delta: NetworkTransferDelta) {
        archive.recordNetworkTransfer(delta)
        isDirty = true
        scheduleSaveIfNeeded()
    }

    /// 记录一次物理磁盘连续采样之间的真实读写字节增量并触发去抖落盘。
    func recordDiskTransfer(_ delta: DiskTransferDelta) {
        archive.recordDiskTransfer(delta)
        isDirty = true
        scheduleSaveIfNeeded()
    }

    /// 记录一次采样周期的应用级 CPU 归因增量并触发去抖落盘。
    func recordCPUAttribution(_ delta: CPUAttributionDelta) {
        archive.recordCPUAttribution(delta)
        isDirty = true
        scheduleSaveIfNeeded()
    }

    func query(
        _ metric: MetricSeries,
        range: HistoryRange,
        now: Date = Date()
    ) -> MetricHistoryResult {
        archive.query(metric, range: range, now: now)
    }

    func queryNetworkTransfers(
        range: HistoryRange,
        now: Date = Date()
    ) -> NetworkRangeTransferTotals {
        archive.queryNetworkTransfers(range: range, now: now)
    }

    /// 查询指定时间窗口内的物理磁盘累计读写总量及覆盖时长。
    func queryDiskTransfers(
        range: HistoryRange,
        now: Date = Date()
    ) -> DiskRangeTransferTotals {
        archive.queryDiskTransfers(range: range, now: now)
    }

    /// 查询指定时间窗口内的近期大头应用 CPU 消耗分布及覆盖状态。
    func queryCPUAttribution(
        range: HistoryRange,
        now: Date = Date(),
        limit: Int = 10
    ) -> RecentAppCPURanking {
        archive.queryCPUAttribution(range: range, now: now, limit: limit)
    }

    func flush() throws {
        saveGeneration &+= 1
        pendingSave?.cancel()
        pendingSave = nil
        try persistIfNeeded()
    }

    /// 返回历史归档磁盘路径（仅读，不触碰隔离测试宿主的真实用户目录）。
    nonisolated var archiveFileURL: URL? { fileURL }

    /// 读取当前本地历史归档的磁盘字节体积与有界桶计数摘要（直接向文件系统查询，规避 `URL` 资源缓存陈旧值）。
    func storageStats() -> MetricHistoryStorageStats {
        let fileSizeBytes: UInt64?
        if let fileURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = (attrs[.size] as? NSNumber)?.uint64Value {
            fileSizeBytes = size
        } else {
            fileSizeBytes = nil
        }
        return archive.stats(fileURL: fileURL, fileSizeBytes: fileSizeBytes)
    }

    /// 清空全部内存与磁盘持久化历史归档（先删除磁盘文件再清空内存以保证失败时状态一致，删除不存在的文件不报错）。
    func clearAll() throws {
        saveGeneration &+= 1
        pendingSave?.cancel()
        pendingSave = nil
        if let fileURL {
            do {
                try FileManager.default.removeItem(at: fileURL)
            } catch where Self.isMissingFileError(error) {
                // File already absent on disk.
            } catch {
                if isDirty {
                    scheduleSaveIfNeeded()
                }
                throw error
            }
        }
        archive = MetricHistoryArchive()
        isDirty = false
        hasTransientReadFailure = false
        isLoaded = true
    }

    /// 导出结构化、不含凭据或本机路径的纯净 JSON 历史快照字节流，供用户手动保存分析或排障。
    func exportJSONData(
        exportedAt: Date = Date(),
        appVersion: String = AppInfo.machineVersionString
    ) throws -> Data {
        let sanitizedArchive = archive.sanitizedForExport()
        let summary = sanitizedArchive.stats(fileURL: nil, fileSizeBytes: nil)
        let payload = MetricHistoryExportPayload(
            schemaVersion: 2,
            exportedAt: exportedAt,
            appVersion: appVersion,
            seriesBucketCount: summary.seriesBucketCount,
            transferBucketCount: summary.transferBucketCount,
            cpuAttributionBucketCount: summary.cpuAttributionBucketCount,
            archive: sanitizedArchive
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    private func scheduleSaveIfNeeded() {
        guard pendingSave == nil, fileURL != nil else { return }
        saveGeneration &+= 1
        let generation = saveGeneration
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: SamplingPolicy.historyWriteDebounce)
            guard !Task.isCancelled else { return }
            await self?.persistScheduledSave(generation: generation)
        }
    }

    /// Persists debounced history updates after the write timer completes, ignoring superseded generations.
    private func persistScheduledSave(generation: UInt64) {
        guard generation == saveGeneration else { return }
        pendingSave = nil
        do {
            try persistIfNeeded()
        } catch {
            Log.history.error(
                "Failed to persist scheduled metric history: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    private func persistIfNeeded() throws {
        guard isDirty, !hasTransientReadFailure, let fileURL else { return }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(archive)
        try data.write(to: fileURL, options: .atomic)
        isDirty = false
    }

    /// Returns `true` when an I/O error indicates the target file simply does not exist yet.
    private static func isMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
            || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError)
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
    }

    /// Removes a stale backup file if present, logging unexpected errors while ignoring missing files.
    private static func removeBackupIfPresent(at url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch where !isMissingFileError(error) {
            Log.history.warning(
                "Failed to remove stale history backup at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
        } catch {
            // Expected when no prior backup file exists.
        }
    }

    private static func defaultFileURL() -> URL? {
        // XCTest 宿主进程严禁读写用户的真实 history-v3.plist（与 Settings.makeDefaultStore 同源隔离策略）。
        guard !AppDelegate.isRunningUnderXCTest else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("LynxBar", isDirectory: true)
            .appendingPathComponent("history-v3.plist", isDirectory: false)
    }
}
