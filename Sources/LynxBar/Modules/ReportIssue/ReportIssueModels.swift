import Foundation

/// GitHub Issue 反馈类型，一一对应仓库 `.github/ISSUE_TEMPLATE/` 中的官方表单模板。
enum ReportIssueKind: String, CaseIterable, Identifiable, Sendable {
    case bugReport
    case featureRequest

    var id: Self { self }

    /// 对应 GitHub Issue Form 文件名（传入 `template=` 查询参数）。
    var templateFilename: String {
        switch self {
        case .bugReport: return "bug_report.yml"
        case .featureRequest: return "feature_request.yml"
        }
    }

    /// Issue 标题前缀（与模板 YAML 中的 `title:` 前缀一致）。
    var titlePrefix: String {
        switch self {
        case .bugReport: return "[Bug]: "
        case .featureRequest: return "[Feature]: "
        }
    }

    /// 界面分段切换使用的本地化键。
    var localizationKey: String {
        switch self {
        case .bugReport: return "Bug Report"
        case .featureRequest: return "Feature Request"
        }
    }
}

/// 安装方式下拉选项，rawValue 严格与 `.github/ISSUE_TEMPLATE/bug_report.yml` 的 `install_method` 逐字对齐。
enum ReportIssueInstallMethod: String, CaseIterable, Identifiable, Sendable {
    case homebrewCask = "Homebrew Cask"
    case githubReleaseDMG = "GitHub Release (DMG)"
    case githubReleaseUnsignedZIP = "GitHub Release (Unsigned ZIP)"
    case builtFromSource = "Built from source (Xcode / make)"

    var id: Self { self }

    /// 根据当前 `.app` 包路径推断最合理的默认安装方式，仅作为表单初值供用户随时修改。
    static func inferred(bundlePath: String) -> Self {
        let lower = bundlePath.lowercased()
        if lower.contains("/deriveddata") || lower.contains("/build/products/") || lower.contains(".build/") {
            return .builtFromSource
        }
        if lower.contains("homebrew") || lower.contains("caskroom") {
            return .homebrewCask
        }
        return .githubReleaseDMG
    }
}

/// Bug 影响模块下拉选项，rawValue 严格与 `.github/ISSUE_TEMPLATE/bug_report.yml` 的 `area` 逐字对齐。
enum ReportIssueBugArea: String, CaseIterable, Identifiable, Sendable {
    case menuBarOverview = "Menu Bar & Overview"
    case cpuMemoryThermal = "CPU / Memory / Thermal"
    case diskCleanup = "Disk & Trash-Safe Cleanup"
    case networkPublicIP = "Network / Public IP"
    case gpuBatteryAccessories = "GPU / Battery / Accessories"
    case processesRemediation = "Processes & Remediation"
    case aiQuota = "AI Quota (Claude / Codex / Antigravity)"
    case settingsAppearance = "Settings & Appearance"
    case buildPackagingLocalization = "Build / Packaging / Localization"

    var id: Self { self }
}

/// 功能建议所属模块下拉选项，rawValue 严格与 `.github/ISSUE_TEMPLATE/feature_request.yml` 的 `module_area` 逐字对齐。
enum ReportIssueFeatureArea: String, CaseIterable, Identifiable, Sendable {
    case aiQuotaProvider = "AI Quota Provider (AIUsageProvider)"
    case systemMonitor = "System Monitor (CPU / Memory / Disk / Network / GPU / Battery / Thermal)"
    case diskCleanup = "Trash-Safe Disk Cleanup"
    case menuBarOverviewUI = "Menu Bar & Overview UI"
    case settingsAppearance = "Settings & Appearance"
    case localizationDocsCI = "Localization / Documentation / CI"

    var id: Self { self }
}

/// 白名单脱敏诊断摘要：仅保留版本、系统架构、自身资源指标、无 PII 配置枚举与脱敏异常摘要，严禁包含用户名、主机名、本地路径、IP、邮箱或凭据。
struct ReportIssueDiagnosticsSnapshot: Equatable, Codable, Sendable {
    let appVersion: String
    let osVersionAndArch: String
    let localeIdentifier: String
    let appearanceMode: String
    let menuBarMode: String
    let menuBarSlots: [String]
    let updateIntervalSeconds: Int
    let cpuAttributionInterval: String
    let diskCapacityCadence: String
    let enabledAIProviders: [String]
    let historyBucketCount: Int?
    let healthSeverity: String
    let selfMemorySummary: String?
    let uptimeSummary: String?
    let activeModules: [String]
    let recentIncidents: [DiagnosticIncidentRecord]
    let recentErrorLogs: [String]

    init(
        appVersion: String,
        osVersionAndArch: String,
        localeIdentifier: String,
        appearanceMode: String,
        menuBarMode: String,
        menuBarSlots: [String],
        updateIntervalSeconds: Int,
        cpuAttributionInterval: String,
        diskCapacityCadence: String,
        enabledAIProviders: [String],
        historyBucketCount: Int?,
        healthSeverity: String,
        selfMemorySummary: String? = nil,
        uptimeSummary: String? = nil,
        activeModules: [String] = [],
        recentIncidents: [DiagnosticIncidentRecord] = [],
        recentErrorLogs: [String] = []
    ) {
        self.appVersion = appVersion
        self.osVersionAndArch = osVersionAndArch
        self.localeIdentifier = localeIdentifier
        self.appearanceMode = appearanceMode
        self.menuBarMode = menuBarMode
        self.menuBarSlots = menuBarSlots
        self.updateIntervalSeconds = updateIntervalSeconds
        self.cpuAttributionInterval = cpuAttributionInterval
        self.diskCapacityCadence = diskCapacityCadence
        self.enabledAIProviders = enabledAIProviders
        self.historyBucketCount = historyBucketCount
        self.healthSeverity = healthSeverity
        self.selfMemorySummary = selfMemorySummary
        self.uptimeSummary = uptimeSummary
        self.activeModules = activeModules
        self.recentIncidents = recentIncidents
        self.recentErrorLogs = recentErrorLogs
    }

    /// 格式化无 PII 的 macOS 版本与 CPU 架构摘要（例如 `macOS 15.4 (Apple Silicon)`）。
    static func osSummary(
        version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        isAppleSilicon: Bool = Self.currentIsAppleSilicon
    ) -> String {
        let arch = isAppleSilicon ? "Apple Silicon" : "Intel"
        if version.patchVersion > 0 {
            return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion) (\(arch))"
        }
        return "macOS \(version.majorVersion).\(version.minorVersion) (\(arch))"
    }

    private static var currentIsAppleSilicon: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    /// 供「关于 LynxBar」窗口一键复制的单行紧凑诊断信息。
    var oneLineAboutSummary: String {
        "LynxBar \(appVersion) · \(osVersionAndArch)"
    }

    /// 供问题报告窗口底栏展示的紧凑版本与系统摘要，避免在 540pt 宽度下出现省略号截断。
    var compactFooterSummary: String {
        let shortOS = osVersionAndArch.replacingOccurrences(of: "Apple Silicon", with: "arm64")
        return "v\(appVersion) · \(shortOS)"
    }

    /// 供问题报告窗口预览及附加到 GitHub Issue 正文的纯文本脱敏诊断块。
    var formattedDiagnosticBlock: String {
        let slotsText = menuBarSlots.isEmpty ? "none" : menuBarSlots.joined(separator: ", ")
        let aiText = enabledAIProviders.isEmpty ? "none" : enabledAIProviders.joined(separator: ", ")
        let bucketsText = historyBucketCount.map(String.init) ?? "unknown"
        var lines: [String] = [
            "```text",
            "LynxBar: \(appVersion)",
            "System: \(osVersionAndArch)",
            "Locale: \(localeIdentifier)",
            "Appearance: \(appearanceMode)",
            "Menu bar: \(menuBarMode) [\(slotsText)]",
            "Cadence: live \(updateIntervalSeconds)s, cpu-attr \(cpuAttributionInterval), disk \(diskCapacityCadence)",
            "AI providers enabled: \(aiText)",
            "History buckets: \(bucketsText)",
            "Health severity: \(healthSeverity)",
        ]
        if let selfMemorySummary, !selfMemorySummary.isEmpty {
            lines.append("Self memory: \(selfMemorySummary)")
        }
        if let uptimeSummary, !uptimeSummary.isEmpty {
            lines.append("Process uptime: \(uptimeSummary)")
        }
        if !activeModules.isEmpty {
            lines.append("Active modules: \(activeModules.joined(separator: ", "))")
        }
        if !recentIncidents.isEmpty {
            lines.append("Recent incidents:")
            for incident in recentIncidents.prefix(3) {
                lines.append("  - \(incident.formattedLine)")
            }
        }
        if !recentErrorLogs.isEmpty {
            lines.append("Recent errors (\(recentErrorLogs.count)):")
            for entry in recentErrorLogs.suffix(5) {
                lines.append("  - \(entry)")
            }
        }
        lines.append("```")
        return lines.joined(separator: "\n")
    }

    /// 生成完整的本地脱敏诊断导出文本（包含全部本地异常记录、最近错误日志与版本化 JSON 负载），供用户离线保存并附到反馈。
    func formattedExportBundle(generatedAt: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var sections: [String] = [
            "LynxBar Sanitized Diagnostic Report",
            "Generated: \(formatter.string(from: generatedAt))",
            "Privacy: Local-first · zero telemetry · paths, usernames, IPs, and tokens redacted",
            "",
            "=== Summary ===",
            formattedDiagnosticBlock,
        ]
        if !recentIncidents.isEmpty {
            sections.append("")
            sections.append("=== All Stored Local Incidents (\(recentIncidents.count)) ===")
            for incident in recentIncidents {
                sections.append("- \(incident.formattedLine)")
            }
        }
        if !recentErrorLogs.isEmpty {
            sections.append("")
            sections.append("=== Recent Process Error Logs (\(recentErrorLogs.count)) ===")
            for entry in recentErrorLogs {
                sections.append("- \(entry)")
            }
        }
        let payload = DiagnosticReportPayload(
            schemaVersion: DiagnosticReportPayload.currentSchemaVersion,
            generatedAt: generatedAt,
            diagnostics: self
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let jsonData = try? encoder.encode(payload),
           let jsonString = String(data: jsonData, encoding: .utf8) {
            sections.append("")
            sections.append("=== Structured JSON Payload (schema v\(DiagnosticReportPayload.currentSchemaVersion)) ===")
            sections.append(jsonString)
        }
        return sections.joined(separator: "\n") + "\n"
    }

    /// 从当前运行态采集只读、严格脱敏的诊断快照（只读枚举与数值，不读取任何账号、IP 或文件路径）。
    @MainActor
    static func capture(
        settings: Settings,
        historyBucketCount: Int?,
        healthSeverity: HealthSeverity,
        osVersionAndArch: String = Self.osSummary(),
        localeIdentifier: String = Locale.current.identifier,
        appVersion: String = AppInfo.machineVersionString,
        selfMemorySummary: String? = nil,
        uptimeSummary: String? = nil,
        activeModules: [String] = [],
        recentIncidents: [DiagnosticIncidentRecord] = [],
        recentErrorLogs: [String] = []
    ) -> Self {
        let severityName: String
        switch healthSeverity {
        case .collecting: severityName = "collecting"
        case .healthy: severityName = "healthy"
        case .attention: severityName = "attention"
        case .critical: severityName = "critical"
        }

        return Self(
            appVersion: appVersion,
            osVersionAndArch: osVersionAndArch,
            localeIdentifier: localeIdentifier,
            appearanceMode: settings.appearanceMode.rawValue,
            menuBarMode: settings.menuBarDisplayMode.rawValue,
            menuBarSlots: settings.menuBarSlots.map(\.rawValue),
            updateIntervalSeconds: Int(settings.updateInterval.rounded()),
            cpuAttributionInterval: settings.cpuAttributionInterval.shortLabelKey,
            diskCapacityCadence: Self.cadenceLabel(settings.diskCapacityCadence),
            enabledAIProviders: settings.enabledAIUsageProviders.map(\.rawValue),
            historyBucketCount: historyBucketCount,
            healthSeverity: severityName,
            selfMemorySummary: selfMemorySummary,
            uptimeSummary: uptimeSummary,
            activeModules: activeModules,
            recentIncidents: recentIncidents,
            recentErrorLogs: recentErrorLogs
        )
    }

    private static func cadenceLabel(_ cadence: DiskCapacityCadence) -> String {
        switch cadence {
        case .tenMinutes: return "10m"
        case .oneHour: return "1h"
        case .oneDay: return "1d"
        }
    }
}

/// 报告问题窗口的可编辑表单草稿。
struct ReportIssueDraft: Equatable, Sendable {
    var kind: ReportIssueKind = .bugReport
    var title: String = ""
    var installMethod: ReportIssueInstallMethod = .githubReleaseDMG
    var bugArea: ReportIssueBugArea = .menuBarOverview
    var featureArea: ReportIssueFeatureArea = .systemMonitor
    var stepsToReproduce: String = ""
    var expectedAndActual: String = ""
    var problemStatement: String = ""
    var proposedSolution: String = ""
    var privacyConsiderations: String = ""
    var includeDiagnostics: Bool = true
    var diagnostics: ReportIssueDiagnosticsSnapshot

    /// 去除首尾空白后的标准化标题（未带前缀时自动补齐模板前缀，避免重复拼接 `[Bug]: [Bug]: `）。
    var formattedIssueTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return kind.titlePrefix }
        if trimmed.hasPrefix(kind.titlePrefix) {
            return trimmed
        }
        return "\(kind.titlePrefix)\(trimmed)"
    }

    /// 当前表单是否满足最基本提交条件（填写了非空标题）。
    var canSubmit: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// GitHub Issue 构造结果：包含预填表单 URL、完整可离线粘贴 Markdown 以及是否因 URL 长度超限而触发剪贴板降级。
struct GitHubIssueURLResult: Equatable, Sendable {
    let url: URL
    let markdown: String
    let truncatedToClipboard: Bool
}

/// 纯函数 GitHub Issue Form URL 与 Markdown 构造器，无网络副作用，便于离线全量单元测试。
enum GitHubIssueURLBuilder {
    static let repositoryURL = URL(string: "https://github.com/swnb/lynxbar")!
    static let newIssueBaseURL = URL(string: "https://github.com/swnb/lynxbar/issues/new")!
    static let securityAdvisoriesURL = URL(string: "https://github.com/swnb/lynxbar/security/advisories")!
    /// 保守 URL 字节上限（低于 GitHub ~8 KB 限制，留足浏览器与代理余量）。
    static let maxURLUTF8Length = 6_000
    private static let maxFallbackTitleCharacters = 160

    /// 生成完整的标准 Markdown 问题报告正文，供离线复制或在 URL 超长降级时自动写入剪贴板。
    static func markdown(for draft: ReportIssueDraft) -> String {
        switch draft.kind {
        case .bugReport:
            var sections: [String] = [
                "### Environment",
                "- **LynxBar Version**: \(draft.diagnostics.appVersion)",
                "- **macOS Version & Architecture**: \(draft.diagnostics.osVersionAndArch)",
                "- **Installation Method**: \(draft.installMethod.rawValue)",
                "- **Affected Area**: \(draft.bugArea.rawValue)",
            ]
            let steps = draft.stepsToReproduce.trimmingCharacters(in: .whitespacesAndNewlines)
            sections.append("### Steps to Reproduce\n\(steps.isEmpty ? "_(Describe how to reproduce)_" : steps)")

            let expected = draft.expectedAndActual.trimmingCharacters(in: .whitespacesAndNewlines)
            sections.append("### Expected vs. Actual Behavior\n\(expected.isEmpty ? "_(Describe expected vs. actual behavior)_" : expected)")

            if draft.includeDiagnostics {
                sections.append("### Sanitized Diagnostics\n\(draft.diagnostics.formattedDiagnosticBlock)")
            }
            return sections.joined(separator: "\n\n")

        case .featureRequest:
            var sections: [String] = [
                "### Module / Area",
                draft.featureArea.rawValue,
            ]
            let problem = draft.problemStatement.trimmingCharacters(in: .whitespacesAndNewlines)
            sections.append("### Problem Statement\n\(problem.isEmpty ? "_(Describe the problem or workflow)_" : problem)")

            let proposal = draft.proposedSolution.trimmingCharacters(in: .whitespacesAndNewlines)
            sections.append("### Proposed Solution\n\(proposal.isEmpty ? "_(Describe the desired behavior)_" : proposal)")

            let privacy = draft.privacyConsiderations.trimmingCharacters(in: .whitespacesAndNewlines)
            sections.append("### Privacy & System Boundary Considerations\n\(privacy.isEmpty ? "_(Any network, permission, or opt-in considerations)_" : privacy)")

            if draft.includeDiagnostics {
                sections.append("### Sanitized Diagnostics\n\(draft.diagnostics.formattedDiagnosticBlock)")
            }
            return sections.joined(separator: "\n\n")
        }
    }

    /// 构造对接 `.github/ISSUE_TEMPLATE/*.yml` 的预填表单 URL；超出 `maxURLLength` 时保留结构化字段并提示从剪贴板粘贴完整正文。
    static func build(
        for draft: ReportIssueDraft,
        maxURLLength: Int = maxURLUTF8Length
    ) -> GitHubIssueURLResult {
        let fullMarkdown = markdown(for: draft)
        let fullItems = queryItems(for: draft, truncateLongText: false)
        if let url = encodedURL(queryItems: fullItems),
           url.absoluteString.utf8.count <= maxURLLength {
            return GitHubIssueURLResult(
                url: url,
                markdown: fullMarkdown,
                truncatedToClipboard: false
            )
        }

        // 超长降级：保留模板、标题、版本、架构、安装方式与模块分类，将长正文替换为剪贴板粘贴占位提示。
        let compactItems = queryItems(for: draft, truncateLongText: true)
        if let compactURL = encodedURL(queryItems: compactItems),
           compactURL.absoluteString.utf8.count <= maxURLLength {
            return GitHubIssueURLResult(
                url: compactURL,
                markdown: fullMarkdown,
                truncatedToClipboard: true
            )
        }

        // 极端边界（如 ZWJ emoji / 多字节中文超长标题或极小上限）：按字符逐步收缩标题直至严格满足 `<= maxURLLength`。
        let rawTitle = draft.formattedIssueTitle
        var titleCount = min(rawTitle.count, maxFallbackTitleCharacters)
        while titleCount >= 0 {
            let candidateTitle = String(rawTitle.prefix(titleCount))
            var minimalItems = [URLQueryItem(name: "template", value: draft.kind.templateFilename)]
            if !candidateTitle.isEmpty {
                minimalItems.append(URLQueryItem(name: "title", value: candidateTitle))
            }
            if let candidateURL = encodedURL(queryItems: minimalItems),
               candidateURL.absoluteString.utf8.count <= maxURLLength {
                return GitHubIssueURLResult(
                    url: candidateURL,
                    markdown: fullMarkdown,
                    truncatedToClipboard: true
                )
            }
            if titleCount == 0 { break }
            titleCount = max(0, titleCount - max(1, titleCount / 4))
        }

        let templateOnlyURL = encodedURL(queryItems: [
            URLQueryItem(name: "template", value: draft.kind.templateFilename),
        ])
        if let templateOnlyURL, templateOnlyURL.absoluteString.utf8.count <= maxURLLength {
            return GitHubIssueURLResult(
                url: templateOnlyURL,
                markdown: fullMarkdown,
                truncatedToClipboard: true
            )
        }
        return GitHubIssueURLResult(
            url: newIssueBaseURL,
            markdown: fullMarkdown,
            truncatedToClipboard: true
        )
    }

    /// 根据模板类型拼装 GitHub Issue Form 查询参数（字段名与 YAML `id:` 一一对应）。
    private static func queryItems(
        for draft: ReportIssueDraft,
        truncateLongText: Bool
    ) -> [URLQueryItem] {
        let titleValue = truncateLongText
            ? String(draft.formattedIssueTitle.prefix(maxFallbackTitleCharacters))
            : draft.formattedIssueTitle
        let clipboardNotice = "Full details were copied to your clipboard by LynxBar. Please paste here (Cmd+V)."

        switch draft.kind {
        case .bugReport:
            let steps: String
            let expectedAndActual: String
            if truncateLongText {
                steps = clipboardNotice
                expectedAndActual = draft.includeDiagnostics
                    ? draft.diagnostics.formattedDiagnosticBlock
                    : ""
            } else {
                steps = draft.stepsToReproduce.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawExpected = draft.expectedAndActual.trimmingCharacters(in: .whitespacesAndNewlines)
                if draft.includeDiagnostics {
                    let diagHeader = "### Sanitized Diagnostics\n\(draft.diagnostics.formattedDiagnosticBlock)"
                    expectedAndActual = rawExpected.isEmpty ? diagHeader : "\(rawExpected)\n\n\(diagHeader)"
                } else {
                    expectedAndActual = rawExpected
                }
            }

            var items: [URLQueryItem] = [
                URLQueryItem(name: "template", value: draft.kind.templateFilename),
                URLQueryItem(name: "title", value: titleValue),
                URLQueryItem(name: "lynxbar_version", value: draft.diagnostics.appVersion),
                URLQueryItem(name: "macos_version", value: draft.diagnostics.osVersionAndArch),
                URLQueryItem(name: "install_method", value: draft.installMethod.rawValue),
                URLQueryItem(name: "area", value: draft.bugArea.rawValue),
            ]
            if !steps.isEmpty {
                items.append(URLQueryItem(name: "steps", value: steps))
            }
            if !expectedAndActual.isEmpty {
                items.append(URLQueryItem(name: "expected_actual", value: expectedAndActual))
            }
            return items

        case .featureRequest:
            let problem: String
            let proposal: String
            let privacy: String
            if truncateLongText {
                problem = clipboardNotice
                proposal = ""
                privacy = draft.includeDiagnostics ? draft.diagnostics.formattedDiagnosticBlock : ""
            } else {
                problem = draft.problemStatement.trimmingCharacters(in: .whitespacesAndNewlines)
                proposal = draft.proposedSolution.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawPrivacy = draft.privacyConsiderations.trimmingCharacters(in: .whitespacesAndNewlines)
                if draft.includeDiagnostics {
                    let diagHeader = "### Sanitized Diagnostics\n\(draft.diagnostics.formattedDiagnosticBlock)"
                    privacy = rawPrivacy.isEmpty ? diagHeader : "\(rawPrivacy)\n\n\(diagHeader)"
                } else {
                    privacy = rawPrivacy
                }
            }

            var items: [URLQueryItem] = [
                URLQueryItem(name: "template", value: draft.kind.templateFilename),
                URLQueryItem(name: "title", value: titleValue),
                URLQueryItem(name: "module_area", value: draft.featureArea.rawValue),
            ]
            if !problem.isEmpty {
                items.append(URLQueryItem(name: "problem", value: problem))
            }
            if !proposal.isEmpty {
                items.append(URLQueryItem(name: "proposal", value: proposal))
            }
            if !privacy.isEmpty {
                items.append(URLQueryItem(name: "privacy_considerations", value: privacy))
            }
            return items
        }
    }

    /// 严格按 `application/x-www-form-urlencoded` 安全字符集对 query 键值百分号编码，确保 `+` 编码为 `%2B`（不被 GitHub 表单解码成空格）。
    private static let strictQueryComponentAllowed: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=;?#")
        return allowed
    }()

    private static func encodedURL(queryItems: [URLQueryItem]) -> URL? {
        var components = URLComponents(url: newIssueBaseURL, resolvingAgainstBaseURL: false)
        components?.percentEncodedQuery = queryItems.compactMap { item -> String? in
            guard let name = item.name.addingPercentEncoding(withAllowedCharacters: strictQueryComponentAllowed) else {
                return nil
            }
            let value = (item.value ?? "").addingPercentEncoding(withAllowedCharacters: strictQueryComponentAllowed) ?? ""
            return "\(name)=\(value)"
        }.joined(separator: "&")
        return components?.url
    }
}
