import Foundation

/// App 版本信息。
enum AppInfo {
    /// 用于界面展示的本地化版本文案（如 `Version 0.2.0 (2)` / `版本 0.2.0 (2)`）。
    static var versionString: String {
        let format = String(localized: "Version %@ (%@)")
        return String(format: format, shortVersion, buildNumber)
    }

    /// 面向 JSON 导出与诊断载荷的语言无关版本标识（如 `0.2.0 (2)`）。
    static var machineVersionString: String {
        "\(shortVersion) (\(buildNumber))"
    }

    private static var shortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private static var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }
}
