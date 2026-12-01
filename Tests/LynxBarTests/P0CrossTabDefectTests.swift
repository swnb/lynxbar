import AppKit
import Foundation
import SystemConfiguration
import XCTest
@testable import LynxBar

/// 验证 P0 跨 Tab 事实性缺陷修复：Network 接口类型识别、DashboardHeader 真实健康徽章、Battery 零轮询电源状态观测。
@MainActor
final class P0CrossTabDefectTests: XCTestCase {
    /// `NetworkProvider.classifyInterface` 必须准确区分 Wi-Fi、有线以太网、USB、Bridge、VPN 与未知接口，且绝不硬编码 Wi-Fi。
    func testNetworkInterfaceClassificationCoversAllHardwareAndVirtualKinds() {
        XCTAssertEqual(
            NetworkProvider.classifyInterface(
                bsdName: "en0",
                scInterfaceType: kSCNetworkInterfaceTypeIEEE80211 as String,
                localizedDisplayName: "Wi-Fi"
            ),
            .wifi
        )
        XCTAssertEqual(
            NetworkProvider.classifyInterface(
                bsdName: "en5",
                scInterfaceType: kSCNetworkInterfaceTypeEthernet as String,
                localizedDisplayName: "Thunderbolt Ethernet"
            ),
            .ethernet
        )
        XCTAssertEqual(
            NetworkProvider.classifyInterface(
                bsdName: "en7",
                scInterfaceType: kSCNetworkInterfaceTypeEthernet as String,
                localizedDisplayName: "USB 10/100/1000 LAN"
            ),
            .usb
        )
        XCTAssertEqual(
            NetworkProvider.classifyInterface(
                bsdName: "ue0",
                scInterfaceType: nil,
                localizedDisplayName: nil
            ),
            .usb
        )
        XCTAssertEqual(
            NetworkProvider.classifyInterface(
                bsdName: "utun4",
                scInterfaceType: nil,
                localizedDisplayName: nil
            ),
            .vpn
        )
        XCTAssertEqual(
            NetworkProvider.classifyInterface(
                bsdName: "bridge0",
                scInterfaceType: "Bridge",
                localizedDisplayName: "Thunderbolt Bridge"
            ),
            .bridge
        )
        // 无 SystemConfiguration 类型信息时诚实降级为 `.other`，不能假定为 Wi-Fi。
        XCTAssertEqual(
            NetworkProvider.classifyInterface(
                bsdName: "en9",
                scInterfaceType: nil,
                localizedDisplayName: nil
            ),
            .other
        )
    }

    /// 所有 `NetworkInterfaceKind` 声明的 SF Symbol 必须在当前 macOS 上真实存在。
    func testAllNetworkInterfaceKindSymbolsExistOnMacOS() {
        for kind in NetworkInterfaceKind.allCases {
            XCTAssertNotNil(
                NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: nil),
                "SF Symbol \(kind.symbolName) must exist on macOS for \(kind)"
            )
            XCTAssertFalse(kind.labelKey.isEmpty)
        }
    }

    /// `DashboardHeader` 徽章必须严格映射全部 4 档 `HealthSeverity`，而非写死 `"Live"`。
    func testDashboardHeaderBadgeReflectsAllSystemHealthSeverities() {
        XCTAssertEqual(
            DashboardHeader.badgePresentation(for: .collecting),
            DashboardHeaderBadgePresentation(labelKey: "Collecting", accessibilityStatusKey: "collecting")
        )
        XCTAssertEqual(
            DashboardHeader.badgePresentation(for: .healthy),
            DashboardHeaderBadgePresentation(labelKey: "Live", accessibilityStatusKey: "live")
        )
        XCTAssertEqual(
            DashboardHeader.badgePresentation(for: .attention),
            DashboardHeaderBadgePresentation(labelKey: "Attention", accessibilityStatusKey: "attention")
        )
        XCTAssertEqual(
            DashboardHeader.badgePresentation(for: .critical),
            DashboardHeaderBadgePresentation(labelKey: "Critical", accessibilityStatusKey: "critical")
        )
    }

    /// `BatteryViewModel.refreshPowerStatusFromNotification()` 在未开启后台定时轮询时也能更新充电状态且不启动定时循环。
    func testBatteryNotificationRefreshUpdatesChargingStateWithoutStartingPolling() async {
        let suiteName = "com.swnb.LynxBarTests.batteryNotify.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = Settings(defaults: defaults)
        XCTAssertEqual(settings.batteryBackgroundRefreshInterval, .off)

        var sleeperCalled = false
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.lock(); value = true; lock.unlock() }
            func read() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let sleepFlag = FlagBox()

        let viewModel = BatteryViewModel(
            settings: settings,
            sampler: {
                BatterySnapshot(
                    availability: .available,
                    level: 0.81,
                    chargeState: .charging,
                    powerSource: .ac
                )
            },
            sleeper: { _ in
                sleepFlag.mark()
                throw CancellationError()
            }
        )

        XCTAssertFalse(viewModel.isSampling)
        XCTAssertFalse(viewModel.hasObservedPowerState)

        viewModel.refreshPowerStatusFromNotification()
        for _ in 0..<200 where !viewModel.hasObservedPowerState {
            try? await Task.sleep(for: .milliseconds(5))
        }

        XCTAssertTrue(viewModel.hasObservedPowerState)
        XCTAssertEqual(viewModel.snapshot.chargeState, .charging)
        XCTAssertFalse(viewModel.isSampling, "事件刷新不得启动轮询循环")
        XCTAssertEqual(viewModel.samplingMode, .stopped)
        sleeperCalled = sleepFlag.read()
        XCTAssertFalse(sleeperCalled, "零轮询事件刷新不应调用 sleeper")
    }
}
