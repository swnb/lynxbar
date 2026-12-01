import Foundation

/// 外设电量数据来源。本机蓝牙/HID/手柄默认开启；标准 BLE 与已信任 iPhone/iPad 为 opt-in。
enum AccessoryPowerSource: String, Codable, CaseIterable, Sendable {
    case systemBluetooth
    case hid
    case gameController
    case standardBLE
    case pairedAppleDevice

    /// 跨来源硬件去重时的来源优先级（数值越小优先级越高）。
    var mergePriority: Int {
        switch self {
        case .systemBluetooth: return 0
        case .hid: return 1
        case .pairedAppleDevice: return 2
        case .gameController: return 3
        case .standardBLE: return 4
        }
    }
}

/// 外设形态分类，用于选择贴合设备类型的 SF Symbol 图标。
enum AccessoryDeviceCategory: String, Codable, Sendable {
    case airpods
    case headphones
    case keyboard
    case mouse
    case trackpad
    case gameController
    case iPhone
    case iPad
    case generic

    /// 返回 macOS 14+ 原生可用的 SF Symbol 名称。
    var symbolName: String {
        switch self {
        case .airpods: return "airpodspro"
        case .headphones: return "headphones"
        case .keyboard: return "keyboard"
        case .mouse: return "computermouse"
        case .trackpad: return "trackpad"
        case .gameController: return "gamecontroller"
        case .iPhone: return "iphone"
        case .iPad: return "ipad"
        case .generic: return "bolt.batteryblock"
        }
    }
}

/// 来源与 provider ID 共同去重，跨来源和同名设备保持独立。
struct AccessoryPowerIdentity: Hashable, Codable, Sendable {
    let source: AccessoryPowerSource
    /// 仅用于内存去重，不写日志。GC ID 限连接会话，BLE 来自 CBPeripheral.identifier。
    let stableIdentifier: String
}

/// 未提供的分部保持缺失，不能从 main 或其他分部复制。当前公开 adapter 只提供 main。
enum AccessoryBatteryPartKind: String, Codable, CaseIterable, Sendable {
    case main
    case left
    case right
    case `case`
}

enum AccessoryChargeState: String, Codable, Sendable {
    case charging
    case full
    case discharging
    case unknown
}

enum AccessoryPowerAvailability: String, Codable, Sendable {
    case available
    case batteryUnavailable
    case stale
    case disconnected
    case permissionNotDetermined
    case permissionDenied
    case bluetoothPoweredOff
    case unsupported
    /// 标准服务/特征发现返回错误，区别于设备确实没有标准服务。
    case discoveryFailed
    case optedOut
    case scanning
}

struct AccessoryBatteryPart: Identifiable, Equatable, Sendable {
    var id: AccessoryBatteryPartKind { kind }

    let kind: AccessoryBatteryPartKind
    /// 有限 0...1 比例，0 是实际耗尽；未知通过无 part 表示。
    let level: Double
    /// 仅映射来源公开状态；标准 BLE 电量不提供充电状态，保持 unknown。
    let chargeState: AccessoryChargeState
    /// 实际观察时刻；part 独立过期，不由另一 part 的时间续期。
    let observedAt: Date
}

struct AccessoryPowerRecord: Identifiable, Equatable, Sendable {
    var id: AccessoryPowerIdentity { identity }

    let identity: AccessoryPowerIdentity
    /// UI 标签，永不用于身份或合并。
    let displayName: String
    /// 非 available 时丢弃数值，断连/拒权不展示旧百分比。
    let availability: AccessoryPowerAvailability
    let parts: [AccessoryBatteryPart]
    /// 最近来源观察时刻；无值可 nil，未来时刻不能作为新鲜记录。
    let observedAt: Date?
    /// 秒，正数且有限；聚合为三倍来源间隔。
    let staleAfter: TimeInterval
    /// 可选规范化硬件标识（如小写蓝牙地址或序列号），仅用于跨来源精确去重，不写日志。
    let hardwareIdentifier: String?
    /// 设备形态分类，用于渲染对应图标。
    let category: AccessoryDeviceCategory

    /// 构造外设电量记录，未传硬件标识或分类时保持 nil 与 `.generic` 以兼容既有调用方。
    init(
        identity: AccessoryPowerIdentity,
        displayName: String,
        availability: AccessoryPowerAvailability,
        parts: [AccessoryBatteryPart],
        observedAt: Date?,
        staleAfter: TimeInterval,
        hardwareIdentifier: String? = nil,
        category: AccessoryDeviceCategory = .generic
    ) {
        self.identity = identity
        self.displayName = displayName
        self.availability = availability
        self.parts = parts
        self.observedAt = observedAt
        self.staleAfter = staleAfter
        self.hardwareIdentifier = Self.normalizedHardwareIdentifier(hardwareIdentifier)
        self.category = category
    }

    func part(_ kind: AccessoryBatteryPartKind) -> AccessoryBatteryPart? {
        parts.first { $0.kind == kind }
    }

    /// 归一化硬件标识符（去除空白、冒号、连字符并转为小写），空串返回 nil。
    static func normalizedHardwareIdentifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { $0 != ":" && $0 != "-" && !$0.isWhitespace }
        return cleaned.isEmpty ? nil : cleaned
    }
}

/// 菜单栏 `ACC` 槽位选中的代表外设及对应电量分部。
struct AccessoryMenuBarSelection: Equatable, Sendable {
    let record: AccessoryPowerRecord
    let part: AccessoryBatteryPart
}

struct AccessoryPowerSnapshot: Equatable, Sendable {
    /// 按名称/来源/ID 稳定排序的会话记录，身份去重不使用名称。
    var records: [AccessoryPowerRecord] = []
    /// 默认本机来源无电量、BLE 与已信任 iOS 设备 optedOut；启用状态来自设置和公开权限事件。
    var sourceAvailability: [AccessoryPowerSource: AccessoryPowerAvailability] = [
        .systemBluetooth: .batteryUnavailable,
        .hid: .batteryUnavailable,
        .gameController: .batteryUnavailable,
        .standardBLE: .optedOut,
        .pairedAppleDevice: .optedOut,
    ]
    /// 最近来源事件或记录时刻，不用于替任何独立 part 续期。
    var observedAt: Date?

    /// 选择排序后首个 available 设备及其菜单栏代表分部：
    /// 单主体设备取 `.main`；耳机类多部设备（`.left`/`.right`）优先取电量最低的耳机以突出低电提醒。
    var preferredMenuBarSelection: AccessoryMenuBarSelection? {
        records.lazy
            .filter { $0.availability == .available }
            .compactMap { record -> AccessoryMenuBarSelection? in
                guard let part = Self.preferredMenuBarPart(for: record) else { return nil }
                return AccessoryMenuBarSelection(record: record, part: part)
            }
            .first
    }

    /// 选择排序后首个 available 设备的首选电量分部，确保电量、充电状态与观察时间来自同一 part。
    var preferredMenuBarPart: AccessoryBatteryPart? {
        preferredMenuBarSelection?.part
    }

    /// 返回排序后首个 available 设备的首选电量比例，读数与 `preferredMenuBarObservedAt` 来自同一 part。
    var preferredMenuBarLevel: Double? {
        preferredMenuBarPart?.level
    }

    /// 返回排序后首个 available 设备的首选电量观察时间，与 `preferredMenuBarLevel` 来自同一 part。
    var preferredMenuBarObservedAt: Date? {
        preferredMenuBarPart?.observedAt
    }

    /// 为单台设备选择菜单栏代表分部：`.main` 优先；多耳分部取左/右耳中最低电量。
    private static func preferredMenuBarPart(for record: AccessoryPowerRecord) -> AccessoryBatteryPart? {
        if let main = record.part(.main) {
            return main
        }
        let earbuds = record.parts.filter { $0.kind == .left || $0.kind == .right }
        let candidates = earbuds.isEmpty ? record.parts : earbuds
        return candidates.min { lhs, rhs in
            if lhs.level != rhs.level {
                return lhs.level < rhs.level
            }
            let lhsIndex = AccessoryBatteryPartKind.allCases.firstIndex(of: lhs.kind) ?? 0
            let rhsIndex = AccessoryBatteryPartKind.allCases.firstIndex(of: rhs.kind) ?? 0
            return lhsIndex < rhsIndex
        }
    }
}

struct AccessoryPowerSourceUpdate: Equatable, Sendable {
    /// adapter 的命名空间，接收所有者核对该来源与实例绑定一致。
    let source: AccessoryPowerSource
    /// 来源整体状态；只有 available 允许其 record 展示数值。
    let availability: AccessoryPowerAvailability
    /// 此来源的完整当前会话记录；不携带其他来源的身份。
    let records: [AccessoryPowerRecord]
    /// 来源状态事件时刻，不能作为 record/part 的采样时间替其续期。
    let observedAt: Date
}

enum AccessoryPowerMerger {
    static func merge(
        updates: [AccessoryPowerSource: AccessoryPowerSourceUpdate],
        now: Date
    ) -> AccessoryPowerSnapshot {
        var recordsByIdentity: [AccessoryPowerIdentity: AccessoryPowerRecord] = [:]
        /// 默认 GC 无电量、BLE optedOut；启用状态来自设置和公开权限事件。
    var sourceAvailability: [
            AccessoryPowerSource: AccessoryPowerAvailability
        ] = [:]
        var newest: Date?

        for source in AccessoryPowerSource.allCases {
            guard let update = updates[source] else {
                sourceAvailability[source] = (source == .standardBLE || source == .pairedAppleDevice)
                    ? .optedOut
                    : .batteryUnavailable
                continue
            }
            sourceAvailability[source] = update.availability
            newest = maxDate(newest, update.observedAt)

            for rawRecord in update.records where rawRecord.identity.source == source {
                // 来源整体不可用时，即使 adapter 错带一个 available 缓存记录也不
                // 能穿过聚合边界展示百分比；record 独立的无值原因仍保留。
                let eligibleRecord: AccessoryPowerRecord
                if update.availability != .available, rawRecord.availability == .available {
                    eligibleRecord = AccessoryPowerRecord(
                        identity: rawRecord.identity,
                        displayName: rawRecord.displayName,
                        availability: update.availability,
                        parts: [],
                        observedAt: rawRecord.observedAt,
                        staleAfter: rawRecord.staleAfter,
                        hardwareIdentifier: rawRecord.hardwareIdentifier,
                        category: rawRecord.category
                    )
                } else {
                    eligibleRecord = rawRecord
                }
                let record = validated(eligibleRecord, now: now)
                // Identity is source + provider identifier. Display name is never
                // a merge key, so same-name controllers remain independent.
                recordsByIdentity[record.identity] = record
                newest = maxDate(newest, record.observedAt)
            }
        }

        let deduplicated = deduplicateByHardwareIdentifier(Array(recordsByIdentity.values))

        return AccessoryPowerSnapshot(
            records: deduplicated.sorted {
                if $0.displayName != $1.displayName {
                    return $0.displayName.localizedStandardCompare($1.displayName)
                        == .orderedAscending
                }
                if $0.identity.source != $1.identity.source {
                    return $0.identity.source.rawValue
                        < $1.identity.source.rawValue
                }
                return $0.identity.stableIdentifier
                    < $1.identity.stableIdentifier
            },
            sourceAvailability: sourceAvailability,
            observedAt: newest
        )
    }

    /// 按显式硬件标识符（如蓝牙 MAC 地址或序列号）进行确定性跨来源去重，绝不按显示名称猜测合并。
    private static func deduplicateByHardwareIdentifier(
        _ records: [AccessoryPowerRecord]
    ) -> [AccessoryPowerRecord] {
        var result: [AccessoryPowerRecord] = []
        var indexByHardwareID: [String: Int] = [:]

        for record in records {
            guard let hardwareID = record.hardwareIdentifier else {
                result.append(record)
                continue
            }
            if let existingIndex = indexByHardwareID[hardwareID] {
                let existing = result[existingIndex]
                // 同来源的不同记录保持独立；仅跨来源共享同一硬件标识时消重。
                if existing.identity.source == record.identity.source {
                    result.append(record)
                } else {
                    result[existingIndex] = preferredDuplicate(existing, record)
                }
            } else {
                indexByHardwareID[hardwareID] = result.count
                result.append(record)
            }
        }
        return result
    }

    /// 在跨来源重复记录之间选择更完整的一条，并在获胜者为 `.generic` 分类时继承另一条的明确设备形态。
    private static func preferredDuplicate(
        _ lhs: AccessoryPowerRecord,
        _ rhs: AccessoryPowerRecord
    ) -> AccessoryPowerRecord {
        let lhsWins = ranksHigher(lhs, than: rhs)
        let winner = lhsWins ? lhs : rhs
        let loser = lhsWins ? rhs : lhs
        if winner.category == .generic, loser.category != .generic {
            return AccessoryPowerRecord(
                identity: winner.identity,
                displayName: winner.displayName,
                availability: winner.availability,
                parts: winner.parts,
                observedAt: winner.observedAt,
                staleAfter: winner.staleAfter,
                hardwareIdentifier: winner.hardwareIdentifier,
                category: loser.category
            )
        }
        return winner
    }

    /// 比较两条跨来源重复记录的优先级：可用性 > 分部数量 > 来源优先级 > 较新观察时间。
    private static func ranksHigher(
        _ lhs: AccessoryPowerRecord,
        than rhs: AccessoryPowerRecord
    ) -> Bool {
        let lhsAvailable = lhs.availability == .available
        let rhsAvailable = rhs.availability == .available
        if lhsAvailable != rhsAvailable {
            return lhsAvailable
        }
        if lhs.parts.count != rhs.parts.count {
            return lhs.parts.count > rhs.parts.count
        }
        if lhs.identity.source.mergePriority != rhs.identity.source.mergePriority {
            return lhs.identity.source.mergePriority < rhs.identity.source.mergePriority
        }
        let lhsDate = lhs.observedAt ?? .distantPast
        let rhsDate = rhs.observedAt ?? .distantPast
        return lhsDate >= rhsDate
    }

    static func validated(
        _ record: AccessoryPowerRecord,
        now: Date
    ) -> AccessoryPowerRecord {
        let validParts = record.parts.filter {
            let age = now.timeIntervalSince($0.observedAt)
            return $0.level.isFinite && (0...1).contains($0.level)
                && record.staleAfter.isFinite && record.staleAfter > 0
                && age >= 0
                && age <= record.staleAfter
        }
        guard record.availability == .available,
              let observedAt = record.observedAt,
              record.staleAfter.isFinite, record.staleAfter > 0,
              now.timeIntervalSince(observedAt) >= 0,
              now.timeIntervalSince(observedAt) <= record.staleAfter,
              !validParts.isEmpty else {
            /// 非 available 时丢弃数值，断连/拒权不展示旧百分比。
    let availability: AccessoryPowerAvailability
            let hasExpiredNumericPart = record.parts.contains {
                $0.level.isFinite
                    && (0...1).contains($0.level)
                    && record.staleAfter.isFinite && record.staleAfter > 0
                    && now.timeIntervalSince($0.observedAt) > record.staleAfter
            }
            if record.availability == .available,
               (hasExpiredNumericPart
                    || record.observedAt.map {
                        now.timeIntervalSince($0) > record.staleAfter
                    } == true) {
                availability = .stale
            } else if record.availability == .available {
                availability = .batteryUnavailable
            } else {
                availability = record.availability
            }
            return AccessoryPowerRecord(
                identity: record.identity,
                displayName: record.displayName,
                availability: availability,
                parts: [],
                observedAt: record.observedAt,
                staleAfter: record.staleAfter,
                hardwareIdentifier: record.hardwareIdentifier,
                category: record.category
            )
        }

        // Each part keeps its own meaning. Missing left/right/case values stay
        // absent and are never copied from main or another part.
        let byKind = Dictionary(
            validParts.map { ($0.kind, $0) },
            uniquingKeysWith: {
                $0.observedAt >= $1.observedAt ? $0 : $1
            }
        )
        return AccessoryPowerRecord(
            identity: record.identity,
            displayName: record.displayName,
            availability: .available,
            parts: AccessoryBatteryPartKind.allCases.compactMap { byKind[$0] },
            observedAt: observedAt,
            staleAfter: record.staleAfter,
            hardwareIdentifier: record.hardwareIdentifier,
            category: record.category
        )
    }

    private static func maxDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (lhs?, rhs?): return max(lhs, rhs)
        case let (lhs?, nil): return lhs
        case let (nil, rhs?): return rhs
        case (nil, nil): return nil
        }
    }
}
