import Foundation

/// 数值与单位格式化工具。纯静态方法，线程安全。
enum Formatters {
    private static let percentFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .percent
        formatter.maximumFractionDigits = 1
        formatter.minimumFractionDigits = 0
        return formatter
    }()

    /// 0.0 ... 1.0 的比例 -> "42.3%"
    static func percent(_ ratio: Double) -> String {
        let clamped = min(max(ratio, 0), 1)
        return percentFormatter.string(from: NSNumber(value: clamped)) ?? "0%"
    }

    /// 字节数 -> "1.2 GB"
    static func bytes(_ value: UInt64) -> String {
        humanReadable(Double(value), base: 1024, suffix: "B")
    }

    /// 十进制 SI 字节数（base 1000）-> "204.4 TB"，用于对齐 SSD 行业 SMART TBW / 累计读写口径。
    static func decimalBytes(_ value: UInt64) -> String {
        guard value >= 1_000 else { return "\(value) B" }
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var scaled = Double(value)
        var index = 0
        while scaled >= 1_000, index < units.count - 1 {
            scaled /= 1_000
            index += 1
        }
        return String(format: "%.1f %@", scaled, units[index])
    }

    /// 每秒字节数 -> "1.2 MB/s"
    static func rate(_ bytesPerSecond: Double) -> String {
        humanReadable(bytesPerSecond, base: 1000, suffix: "B/s")
    }

    /// 磁盘每秒 I/O 操作次数 -> "0 ops/s"、"680 ops/s"、"1.4k ops/s"。
    static func iops(_ opsPerSecond: Double) -> String {
        guard opsPerSecond.isFinite, opsPerSecond > 0 else { return "0 ops/s" }
        if opsPerSecond < 1_000 {
            return "\(Int(opsPerSecond.rounded())) ops/s"
        }
        if opsPerSecond < 1_000_000 {
            let scaled = opsPerSecond / 1_000
            let digits = scaled < 10 ? 1 : 0
            return String(format: "%.\(digits)fk ops/s", scaled)
        }
        let scaled = opsPerSecond / 1_000_000
        let digits = scaled < 10 ? 1 : 0
        return String(format: "%.\(digits)fM ops/s", scaled)
    }

    /// 将文件最近修改时间格式化为紧凑相对时长（如“刚刚更新”“5 秒前”“3 分钟前”）。
    static func relativeModifiedTime(_ date: Date, relativeTo now: Date = Date()) -> String {
        let elapsed = max(0, now.timeIntervalSince(date))
        if elapsed < 3 {
            return NSLocalizedString("Updated just now", comment: "")
        }
        if elapsed < 60 {
            return String(
                format: NSLocalizedString("%llds ago", comment: ""),
                Int64(elapsed.rounded(.down))
            )
        }
        if elapsed < 3_600 {
            return String(
                format: NSLocalizedString("%lldm ago", comment: ""),
                Int64((elapsed / 60).rounded(.down))
            )
        }
        if elapsed < 86_400 {
            return String(
                format: NSLocalizedString("%lldh ago", comment: ""),
                Int64((elapsed / 3_600).rounded(.down))
            )
        }
        return String(
            format: NSLocalizedString("%lldd ago", comment: ""),
            Int64((elapsed / 86_400).rounded(.down))
        )
    }

    /// 图表 hover 使用固定的时分秒密度，避免系统的短时间格式在不同区域设置下
    /// 省略秒数，导致相邻实时样本无法区分。
    static func clockTime(_ date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.hour, .minute, .second], from: date)
        return String(
            format: "%02lld:%02lld:%02lld",
            Int64(components.hour ?? 0),
            Int64(components.minute ?? 0),
            Int64(components.second ?? 0)
        )
    }

    private static func humanReadable(_ value: Double, base: Double, suffix: String) -> String {
        let units = ["", "K", "M", "G", "T", "P"]
        var value = value
        var index = 0
        while value >= base && index < units.count - 1 {
            value /= base
            index += 1
        }
        let fractionDigits = value < 10 ? 1 : 0
        return String(format: "%.\(fractionDigits)f %@%@", value, units[index], suffix)
    }

    /// Maximum finite duration formatted into day/hour/minute components to prevent `Double`-to-`Int` overflow.
    static let maxDisplayDurationSeconds: TimeInterval = 365 * 86_400 * 100

    /// Formats a non-negative duration in seconds as `"3d 4h"`, `"4h 12m"`, or `"12m"`,
    /// clamping negative or non-finite inputs to `"0m"` and capping extreme finite durations.
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0m" }
        let total = Int(min(seconds, maxDisplayDurationSeconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    /// Formats short coverage durations while preserving seconds below one minute,
    /// clamping negative or non-finite inputs to `"0s"` and capping extreme finite durations.
    static func compactDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0s" }
        let clamped = min(seconds, maxDisplayDurationSeconds)
        let total = max(0, Int(clamped.rounded(.down)))
        if total < 60 { return "\(total)s" }
        if total < 3_600 {
            return "\(total / 60)m \(total % 60)s"
        }
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        return "\(hours)h \(minutes)m"
    }

    /// IP 地址脱敏截断（IPv6 太长时）。这里原样返回，留作扩展点。
    static func ip(_ string: String) -> String {
        string
    }
}
