import Foundation

/// Supported AI subscription quota providers. Raw values are persisted in Settings.
enum AIUsageProviderID: String, CaseIterable, Codable, Identifiable, Sendable {
    case claude
    case codex
    case antigravity

    /// Stable `Identifiable` identifier matching the provider raw value.
    var id: Self { self }

    /// Human-readable display name for UI labels and accessibility announcements.
    var displayName: String {
        switch self {
        case .claude:
            return "Claude"
        case .codex:
            return "OpenAI Codex"
        case .antigravity:
            return "Antigravity"
        }
    }

    /// Concise provider name suitable for compact UI rows and badges.
    var shortName: String {
        switch self {
        case .claude:
            return "Claude"
        case .codex:
            return "Codex"
        case .antigravity:
            return "Antigravity"
        }
    }

    /// Terminal command users run to authenticate or refresh this provider's local CLI session.
    var cliLoginCommand: String {
        switch self {
        case .claude:
            return "claude /login"
        case .codex:
            return "codex login"
        case .antigravity:
            return "agy login"
        }
    }

    /// SF Symbol name representing this provider in dashboard cards and menus.
    var symbolName: String {
        switch self {
        case .claude:
            return "sparkles"
        case .codex:
            return "terminal"
        case .antigravity:
            return "diamond"
        }
    }
}

/// User-selectable percentage convention for AI quota progress bars and menu bar text.
enum AIQuotaDisplayStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Displays remaining capacity before reset (e.g., "78% left").
    case remaining
    /// Displays consumed capacity in the current window (e.g., "22% used").
    case used

    /// Stable `Identifiable` identifier matching the display style raw value.
    var id: Self { self }

    /// Decodes a persisted raw string, falling back to `.remaining` when missing or unknown.
    static func validated(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .remaining
    }
}

/// A single rolling rate-limit window reported by an AI subscription provider.
struct AIQuotaWindow: Equatable, Sendable {
    /// Semantic role of a quota window within the provider's rate-limit model.
    enum Kind: String, Equatable, Sendable {
        case session5h
        case weekly7d
        case weeklyModelSpecific
        case codeReview
        case modelQuota

        /// 面向 `Overview` 紧凑配额行的短窗口标识（如 `"5h"` / `"7d"`），区分当前监控周期。
        var compactTag: String {
            switch self {
            case .session5h: return "5h"
            case .weekly7d, .weeklyModelSpecific: return "7d"
            case .codeReview: return "CR"
            case .modelQuota: return "M"
            }
        }
    }

    let id: String
    let kind: Kind
    /// Localization key or provider-supplied label (e.g., "5-hour session", "7-day weekly").
    let title: String
    /// Raw utilization ratio clamped to `0...1` (e.g., `0.22` means 22% used).
    let usedRatio: Double
    /// Exact reset timestamp if reported by the provider.
    let resetsAt: Date?

    /// Normalizes a reported reset timestamp by discarding non-finite or non-positive Unix epoch sentinels
    /// (such as `1970-01-01T00:00:00Z` emitted for inactive or 100%-remaining quota windows).
    static func sanitizedResetDate(_ date: Date?) -> Date? {
        guard let date else { return nil }
        let timestamp = date.timeIntervalSince1970
        guard timestamp.isFinite, timestamp > 0 else { return nil }
        return date
    }

    /// Creates a quota window while clamping `usedRatio` defensively into `0...1`
    /// and stripping non-positive Unix epoch sentinel timestamps from `resetsAt`.
    init(
        id: String,
        kind: Kind,
        title: String,
        usedRatio: Double,
        resetsAt: Date?
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        if usedRatio.isFinite {
            self.usedRatio = min(max(usedRatio, 0), 1)
        } else {
            self.usedRatio = 0
        }
        self.resetsAt = Self.sanitizedResetDate(resetsAt)
    }

    /// Remaining capacity ratio in `0...1` (`1.0 - usedRatio`).
    var remainingRatio: Double {
        max(0, min(1, 1.0 - usedRatio))
    }

    /// Returns either `remainingRatio` or `usedRatio` according to the requested display style.
    func displayedRatio(style: AIQuotaDisplayStyle) -> Double {
        switch style {
        case .remaining: return remainingRatio
        case .used: return usedRatio
        }
    }
}

/// 单次 AI 配额窗口的内存观测点，仅用于同周期消耗速率估算，不落盘且不含账号凭据。
struct AIQuotaWindowSample: Equatable, Sendable {
    let observedAt: Date
    let usedRatio: Double
    let resetsAt: Date?

    /// 构造归一化观测点：将 `usedRatio` 裁剪至 `0...1` 并清洗无效纪元重置时间。
    init(observedAt: Date, usedRatio: Double, resetsAt: Date?) {
        self.observedAt = observedAt
        self.usedRatio = usedRatio.isFinite ? min(max(usedRatio, 0), 1) : 0
        self.resetsAt = AIQuotaWindow.sanitizedResetDate(resetsAt)
    }
}

/// 单个 AI 配额窗口的消耗节奏评估结论。
enum AIQuotaPaceAssessment: Equatable, Sendable {
    /// 窗口额度已耗尽（`remainingRatio <= 0`）。
    case exhausted
    /// 按近期消耗斜率预计早于重置时间耗尽。
    case runsOutBeforeReset(estimatedRemaining: TimeInterval, ratePerHour: Double)
    /// 按近期消耗斜率预计可撑至下次重置。
    case lastsUntilReset(ratePerHour: Double)
    /// 存在显著消耗斜率但服务端未返回有效重置时间。
    case burning(ratePerHour: Double)
}

/// 纯函数 AI 配额消耗节奏估算器：自动识别周期重置、过滤抖动噪声，样本不足、过旧或静止时不编造预测。
enum AIQuotaBurnRate {
    static let maxRetainedSamplesPerWindow = 12
    static let minimumSpanSeconds: TimeInterval = 120
    static let minimumUsedDelta: Double = 0.01
    static let resetDropThreshold: Double = 0.02
    static let resetDateJumpThreshold: TimeInterval = 300
    static let maxProjectedRemainingSeconds: TimeInterval = 30 * 86_400
    /// 超过 1 小时未刷新样本视为陈旧轨迹，不再继续外推预计耗尽时间。
    static let maxSampleAgeSeconds: TimeInterval = 3_600
    private static let floatTolerance: Double = 1e-9

    /// 追加最新观测点并保持单调有界；若检测到跨周期重置则清空旧周期样本，避免将重置回落或静置基线算进新周期斜率。
    static func appending(
        _ sample: AIQuotaWindowSample,
        to existing: [AIQuotaWindowSample]
    ) -> [AIQuotaWindowSample] {
        guard let last = existing.last else {
            return [sample]
        }
        guard sample.observedAt > last.observedAt else {
            return existing
        }
        if didReset(from: last, to: sample) {
            return [sample]
        }
        var updated = existing
        updated.append(sample)
        if updated.count > maxRetainedSamplesPerWindow {
            updated.removeFirst(updated.count - maxRetainedSamplesPerWindow)
        }
        return updated
    }

    /// 基于同周期观测轨迹估算当前窗口消耗速率与预计可撑时长；已过期重置窗、样本过旧、跨度不足 2 分钟或增量不足 1% 返回 `nil`。
    static func estimate(
        samples: [AIQuotaWindowSample],
        currentWindow: AIQuotaWindow,
        now: Date
    ) -> AIQuotaPaceAssessment? {
        let untilReset: TimeInterval?
        if let resetsAt = currentWindow.resetsAt {
            let remaining = resetsAt.timeIntervalSince(now)
            // 若已知重置时间已过期（例如陈旧快照跨过重置点），不再误报已耗尽或正在消耗。
            guard remaining.isFinite, remaining > 0 else {
                return nil
            }
            untilReset = remaining
        } else {
            untilReset = nil
        }

        if currentWindow.remainingRatio <= 0.0001 {
            return .exhausted
        }
        let sorted = samples.sorted { $0.observedAt < $1.observedAt }
        guard !sorted.isEmpty else { return nil }

        // 仅截取最近一个连续周期内的样本，剔除重置前的旧观测。
        var cycle: [AIQuotaWindowSample] = [sorted[0]]
        for sample in sorted.dropFirst() {
            if let prior = cycle.last, didReset(from: prior, to: sample) {
                cycle = [sample]
            } else if sample.observedAt > (cycle.last?.observedAt ?? .distantPast) {
                cycle.append(sample)
            }
        }
        if let last = cycle.last {
            let sampleAge = now.timeIntervalSince(last.observedAt)
            guard sampleAge.isFinite, sampleAge >= 0, sampleAge <= maxSampleAgeSeconds else {
                return nil
            }
            let currentSample = AIQuotaWindowSample(
                observedAt: now,
                usedRatio: currentWindow.usedRatio,
                resetsAt: currentWindow.resetsAt
            )
            if didReset(from: last, to: currentSample) {
                return nil
            }
        }
        guard cycle.count >= 2,
              let first = cycle.first,
              let last = cycle.last else {
            return nil
        }

        let span = last.observedAt.timeIntervalSince(first.observedAt)
        let deltaUsed = last.usedRatio - first.usedRatio
        guard span.isFinite,
              span >= minimumSpanSeconds,
              deltaUsed.isFinite,
              deltaUsed + floatTolerance >= minimumUsedDelta else {
            return nil
        }

        let ratePerSecond = deltaUsed / span
        let ratePerHour = ratePerSecond * 3_600
        guard ratePerSecond.isFinite, ratePerSecond > 0, ratePerHour.isFinite else {
            return nil
        }

        let timeToExhaustion = currentWindow.remainingRatio / ratePerSecond
        guard timeToExhaustion.isFinite, timeToExhaustion >= 0 else {
            return nil
        }

        if let untilReset {
            if timeToExhaustion < untilReset {
                if timeToExhaustion <= maxProjectedRemainingSeconds {
                    return .runsOutBeforeReset(
                        estimatedRemaining: timeToExhaustion,
                        ratePerHour: ratePerHour
                    )
                }
                return .burning(ratePerHour: ratePerHour)
            }
            return .lastsUntilReset(ratePerHour: ratePerHour)
        }

        return .burning(ratePerHour: ratePerHour)
    }

    /// 判定两个相邻观测点之间是否发生了配额周期重置（使用率明显回落、`resetsAt` 空/非空切换、跨过上一周期重置点或重置时间跳变超过 5 分钟）。
    private static func didReset(
        from previous: AIQuotaWindowSample,
        to next: AIQuotaWindowSample
    ) -> Bool {
        if next.usedRatio + resetDropThreshold < previous.usedRatio - floatTolerance {
            return true
        }
        if (previous.resetsAt == nil) != (next.resetsAt == nil) {
            return true
        }
        if let prevReset = previous.resetsAt {
            if next.observedAt >= prevReset {
                return true
            }
            if let nextReset = next.resetsAt,
               abs(nextReset.timeIntervalSince(prevReset)) > resetDateJumpThreshold {
                return true
            }
        }
        return false
    }
}

/// Optional pay-as-you-go or overage spend summary reported alongside subscription windows.
struct AIExtraUsageSummary: Equatable, Sendable {
    /// Indicates whether pay-as-you-go extra usage is enabled on the account.
    let isEnabled: Bool
    /// Accrued extra-usage spend in `currencyCode`, if reported.
    let usedAmount: Double?
    /// Configured monthly extra-usage spend limit in `currencyCode`, if any.
    let monthlyLimit: Double?
    /// ISO 4217 currency code for extra-usage amounts (defaults to `"USD"`).
    let currencyCode: String
}

/// Optional credits balance summary reported by providers with prepaid or credit-based overages.
struct AIProviderCreditsSummary: Equatable, Sendable {
    /// Indicates whether the account has a credits balance available.
    let hasCredits: Bool
    /// Indicates whether the account has unlimited credits.
    let unlimited: Bool
    /// Raw or formatted textual representation of the remaining balance, if provided.
    let balanceText: String?
    /// Numeric credit balance when parseable as a finite `Double`.
    let balanceAmount: Double?

    /// Creates a credits summary while filtering out non-finite numeric balances.
    init(
        hasCredits: Bool,
        unlimited: Bool,
        balanceText: String? = nil,
        balanceAmount: Double? = nil
    ) {
        self.hasCredits = hasCredits
        self.unlimited = unlimited
        let trimmed = balanceText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.balanceText = (trimmed?.isEmpty == false) ? trimmed : nil
        if let balanceAmount, balanceAmount.isFinite {
            self.balanceAmount = balanceAmount
        } else {
            self.balanceAmount = nil
        }
    }
}

/// Immutable quota snapshot returned by an `AIUsageProvider`.
struct AIProviderQuotaSnapshot: Equatable, Sendable {
    let providerID: AIUsageProviderID
    /// Primary quota window (e.g., 5-hour session for Claude/Codex, or Gemini Pro) driving menu bar and Overview summaries.
    let primaryWindow: AIQuotaWindow?
    /// Secondary quota window (e.g., 7-day weekly for Claude/Codex, or Gemini Flash).
    let secondaryWindow: AIQuotaWindow?
    /// Optional breakdown windows (e.g., model-specific, code-review, or additional model quotas) when returned.
    let additionalWindows: [AIQuotaWindow]
    let extraUsage: AIExtraUsageSummary?
    /// Optional credits balance summary reported alongside quota windows (e.g., OpenAI Codex).
    let credits: AIProviderCreditsSummary?
    /// Optional subscription tier label derived from credential metadata or API tier info (e.g., "Pro", "Max").
    let planLabel: String?
    /// Optional non-secret account identifier such as the signed-in email address.
    let accountLabel: String?
    /// Timestamp when this snapshot was successfully fetched.
    let fetchedAt: Date

    /// Creates a normalized quota snapshot with defaults for optional provider-specific fields.
    init(
        providerID: AIUsageProviderID,
        primaryWindow: AIQuotaWindow? = nil,
        secondaryWindow: AIQuotaWindow? = nil,
        additionalWindows: [AIQuotaWindow] = [],
        extraUsage: AIExtraUsageSummary? = nil,
        planLabel: String? = nil,
        credits: AIProviderCreditsSummary? = nil,
        accountLabel: String? = nil,
        fetchedAt: Date
    ) {
        self.providerID = providerID
        self.primaryWindow = primaryWindow
        self.secondaryWindow = secondaryWindow
        self.additionalWindows = additionalWindows
        self.extraUsage = extraUsage
        self.planLabel = planLabel
        self.credits = credits
        self.accountLabel = accountLabel
        self.fetchedAt = fetchedAt
    }

    /// 按规范展示顺序返回本快照包含的全部配额窗口（主窗口、次窗口及附加模型窗口）。
    var allWindows: [AIQuotaWindow] {
        var windows: [AIQuotaWindow] = []
        if let primaryWindow {
            windows.append(primaryWindow)
        }
        if let secondaryWindow {
            windows.append(secondaryWindow)
        }
        windows.append(contentsOf: additionalWindows)
        return windows
    }

    /// 解析用于 Overview 与菜单栏摘要的代表窗口：若用户固定的 `pinnedWindowID` 仍在当前快照中则优先返回，否则安全回落默认主窗口。
    func representativeWindow(pinnedWindowID: String?) -> AIQuotaWindow? {
        if let pinnedWindowID = pinnedWindowID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pinnedWindowID.isEmpty,
           let matched = allWindows.first(where: { $0.id == pinnedWindowID }) {
            return matched
        }
        return primaryWindow ?? secondaryWindow ?? additionalWindows.first
    }
}

/// Explicit failure taxonomy so the UI can render actionable remediation instead of opaque errors.
enum AIUsageFetchError: Error, Equatable, Sendable {
    case disabled
    case credentialsMissing
    case credentialsMalformed
    case tokenExpired
    case unauthorized
    case rateLimited(retryAfter: TimeInterval?)
    case endpointUnavailable(statusCode: Int)
    case networkFailure(String)
    case decodingFailure(String)

    /// Returns `true` when background auto-retry must stop until the user intervenes or re-opens the panel.
    var stopsAutomaticRetry: Bool {
        switch self {
        case .disabled, .credentialsMissing, .credentialsMalformed, .tokenExpired, .unauthorized:
            return true
        case .rateLimited, .endpointUnavailable, .networkFailure, .decodingFailure:
            return false
        }
    }
}

/// Read-only OAuth credentials extracted from local Claude Code storage.
/// Conforms to `CustomStringConvertible` and `CustomDebugStringConvertible` with redacted token output
/// so formatting or debugging never leaks secret material.
struct ClaudeOAuthCredentials: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Bearer OAuth access token read from local Claude Code storage.
    let accessToken: String
    /// Token expiration timestamp used for local pre-flight validity checks.
    let expiresAt: Date?
    /// Raw subscription tier string from credential metadata (e.g., `"pro"`, `"max"`).
    let subscriptionType: String?
    /// Raw rate-limit tier identifier from credential metadata, if present.
    let rateLimitTier: String?

    /// Redacted textual description that never exposes `accessToken`.
    var description: String {
        "ClaudeOAuthCredentials(accessToken: [REDACTED], expiresAt: \(String(describing: expiresAt)), subscriptionType: \(subscriptionType ?? "nil"))"
    }

    /// Redacted debug description delegating to `description`.
    var debugDescription: String {
        description
    }
}

/// Protocol implemented by each AI subscription quota provider.
protocol AIUsageProvider: Sendable {
    /// Unique identifier of the AI quota provider.
    var id: AIUsageProviderID { get }

    /// Fetches the current subscription quota snapshot at `now`.
    func fetchQuota(now: Date) async -> Result<AIProviderQuotaSnapshot, AIUsageFetchError>
}
