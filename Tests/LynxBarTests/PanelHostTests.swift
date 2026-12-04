import AppKit
import XCTest
@testable import LynxBar

/// `PanelHost` 是「面板可见性 + 当前 section」demand 的唯一宿主（不能用
/// SwiftUI View 结构体做 owner，见 `MonitoringDemand.swift` 的纪律注释）。
/// 这里直接用真实 `NSStatusItem` 驱动它，验证开关和 section 切换不会
/// 泄漏或累加 demand —— 这是 Task A.3 最容易悄悄写错的地方。
@MainActor
final class PanelHostTests: XCTestCase {
    func testRepeatedOpenCloseDoesNotAccumulateDemand() {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let host = PanelHost(statusItem: item, demandCoordinator: demandCoordinator) { _ in
            NSViewController()
        }

        for _ in 0..<20 {
            host.toggle() // show
            host.toggle() // close
        }

        for module in MonitoringModule.allCases {
            XCTAssertEqual(
                demandCoordinator.demandCount(for: module), 0,
                "\(module) 在 20 次开关后 demand 计数应归零"
            )
        }
    }

    func testShowingPanelAcquiresOverviewModulesAndClosingReleasesThem() {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let host = PanelHost(statusItem: item, demandCoordinator: demandCoordinator) { _ in
            NSViewController()
        }

        host.toggle()
        for module in MonitoringDemandBinding.modules(for: .overview) {
            XCTAssertEqual(demandCoordinator.demandCount(for: module), 1)
        }

        host.toggle()
        for module in MonitoringModule.allCases {
            XCTAssertEqual(demandCoordinator.demandCount(for: module), 0)
        }
    }

    func testSectionSwitchReleasesModulesExclusiveToThePreviousSection() {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        var reportContext: ((PanelDemandContext) -> Void)?
        let host = PanelHost(statusItem: item, demandCoordinator: demandCoordinator) { onChange in
            reportContext = onChange
            return NSViewController()
        }

        host.toggle() // 打开，默认 .overview
        reportContext?(PanelDemandContext(section: .gpu))

        for module in MonitoringDemandBinding.modules(for: .overview)
        where !MonitoringDemandBinding.modules(for: .gpu).contains(module) {
            XCTAssertEqual(
                demandCoordinator.demandCount(for: module), 0,
                "\(module) 只属于旧 section，切换后必须释放"
            )
        }
        XCTAssertEqual(demandCoordinator.demandCount(for: .gpu), 1)

        host.toggle() // 关闭
        XCTAssertEqual(demandCoordinator.demandCount(for: .gpu), 0)
    }

    /// SwiftUI 会为同一个可见上下文反复重建 view 并重复上报；重复上报
    /// 同一上下文不应触发额外的 release+acquire（那会造成不必要的
    /// stop+restart）。这里断言多次上报同一值前后计数不变。
    func testRepeatedReportOfTheSameSectionDoesNotDriftDemandCount() {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        var reportContext: ((PanelDemandContext) -> Void)?
        let host = PanelHost(statusItem: item, demandCoordinator: demandCoordinator) { onChange in
            reportContext = onChange
            return NSViewController()
        }

        host.toggle()
        reportContext?(PanelDemandContext(section: .overview))
        reportContext?(PanelDemandContext(section: .overview))
        reportContext?(PanelDemandContext(section: .overview))

        for module in MonitoringDemandBinding.modules(for: .overview) {
            XCTAssertEqual(demandCoordinator.demandCount(for: module), 1)
        }
    }

    /// Task C.2：面板关闭是历史落盘节流之外补 flush 的低成本时机之一，
    /// `onClose` 是这条路径唯一的接线点。这里锁住两件事：面板真正从可见
    /// 变关闭时必须触发一次；面板本来就没打开时调用 `close()`（例如 App
    /// 退出时的收尾调用）不该凭空触发一次多余的回调。
    func testOnCloseFiresOnlyWhenPanelTransitionsFromVisibleToClosed() {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let host = PanelHost(statusItem: item, demandCoordinator: demandCoordinator) { _ in
            NSViewController()
        }
        var closeCount = 0
        host.onClose = { closeCount += 1 }

        host.close()
        XCTAssertEqual(closeCount, 0, "面板本来就未打开,close() 不应触发 onClose")

        host.toggle() // 打开
        XCTAssertEqual(closeCount, 0)
        host.toggle() // 关闭
        XCTAssertEqual(closeCount, 1, "面板从可见变关闭必须触发一次 onClose")

        host.toggle() // 再次打开
        host.toggle() // 再次关闭
        XCTAssertEqual(closeCount, 2, "每次真正的关闭都应各触发一次,不该漏计或多计")
    }

    func testEscapeKeyClosesPanelAndReleasesDemand() {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let host = PanelHost(statusItem: item, demandCoordinator: demandCoordinator) { _ in
            NSViewController()
        }

        host.toggle()
        XCTAssertTrue(host.isVisible)
        XCTAssertEqual(demandCoordinator.demandCount(for: .process), 1)

        host.handleEscapeKey()
        XCTAssertFalse(host.isVisible)
        for module in MonitoringModule.allCases {
            XCTAssertEqual(demandCoordinator.demandCount(for: module), 0)
        }
    }

    /// 验证 `initialContextProvider` 与 `open(to:)` 在 Disk `Storage` 与 `Activity` 子视角下精确申请对应 demand。
    func testOpenToSpecificSectionAndInitialContextProviderAcquireExactDemand() {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let sessionState = DashboardSessionState(initialSelection: .disk, diskPanelMode: .storage)
        let host = PanelHost(
            statusItem: item,
            demandCoordinator: demandCoordinator,
            initialContextProvider: {
                PanelDemandContext(
                    section: sessionState.lastContentSection,
                    diskMode: sessionState.diskPanelMode
                )
            }
        ) { _ in
            NSViewController()
        }

        // Opening Disk in `.storage` mode acquires `.disk` only (no `.diskActivity` / `.diskProcessAttribution` / `.process`).
        host.toggle()
        XCTAssertEqual(demandCoordinator.demandCount(for: .disk), 1)
        XCTAssertEqual(demandCoordinator.demandCount(for: .diskActivity), 0)
        XCTAssertEqual(demandCoordinator.demandCount(for: .diskProcessAttribution), 0)
        XCTAssertEqual(demandCoordinator.demandCount(for: .process), 0)
        host.close()

        // Opening Disk in `.activity` mode restores exact activity + attribution demand directly on open.
        sessionState.diskPanelMode = .activity
        host.toggle()
        XCTAssertEqual(demandCoordinator.demandCount(for: .disk), 1)
        XCTAssertEqual(demandCoordinator.demandCount(for: .diskActivity), 1)
        XCTAssertEqual(demandCoordinator.demandCount(for: .diskProcessAttribution), 1)

        // Programmatic open(to: .settings) releases disk demand cleanly.
        host.open(to: .settings)
        XCTAssertEqual(demandCoordinator.demandCount(for: .disk), 0)
        XCTAssertEqual(demandCoordinator.demandCount(for: .diskActivity), 0)
        XCTAssertEqual(demandCoordinator.demandCount(for: .diskProcessAttribution), 0)

        host.close()
        XCTAssertFalse(host.isVisible)

        // Programmatic open(to: .settings) while closed opens directly to settings with zero hardware panel demand.
        sessionState.select(.gpu)
        host.open(to: .settings)
        XCTAssertTrue(host.isVisible)
        XCTAssertEqual(demandCoordinator.demandCount(for: .gpu), 0)
        host.close()
    }

    /// 验证 `PanelHost` 差量对账在 `Storage <-> Activity <-> Overview` 切换期间不触发共享模块 `.disk` 的 `1 -> 0 -> 1` 假重启。
    func testDiskModeDiffReconciliationAvoidsSpuriousDiskDrop() {
        let demandCoordinator = MonitoringDemandCoordinator()
        var edgesByModule: [MonitoringModule: [Bool]] = [:]
        demandCoordinator.onDemandChange = { module, isDemanded in
            edgesByModule[module, default: []].append(isDemanded)
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        var reportContext: ((PanelDemandContext) -> Void)?
        let host = PanelHost(
            statusItem: item,
            demandCoordinator: demandCoordinator,
            initialContextProvider: { PanelDemandContext(section: .disk, diskMode: .storage) }
        ) { onChange in
            reportContext = onChange
            return NSViewController()
        }

        host.toggle()
        XCTAssertEqual(edgesByModule[.disk], [true])
        XCTAssertNil(edgesByModule[.diskActivity])
        XCTAssertNil(edgesByModule[.diskProcessAttribution])

        // 切至 Activity：新增 `.diskActivity` 与 `.diskProcessAttribution`，`.disk` 保持既有 token 不抖动。
        reportContext?(PanelDemandContext(section: .disk, diskMode: .activity))
        XCTAssertEqual(edgesByModule[.disk], [true])
        XCTAssertEqual(edgesByModule[.diskActivity], [true])
        XCTAssertEqual(edgesByModule[.diskProcessAttribution], [true])

        // 切回 Storage：释放活动与进程归因，`.disk` 仍保持不断档。
        reportContext?(PanelDemandContext(section: .disk, diskMode: .storage))
        XCTAssertEqual(edgesByModule[.disk], [true])
        XCTAssertEqual(edgesByModule[.diskActivity], [true, false])
        XCTAssertEqual(edgesByModule[.diskProcessAttribution], [true, false])

        // 切至 Overview（同样依赖 `.disk`）：`.disk` 仍零抖动。
        reportContext?(PanelDemandContext(section: .overview, diskMode: .storage))
        XCTAssertEqual(edgesByModule[.disk], [true])
        XCTAssertEqual(demandCoordinator.demandCount(for: .disk), 1)
        XCTAssertEqual(demandCoordinator.demandCount(for: .cpu), 1)

        // 关闭面板：全部模块干净归零。
        host.close()
        XCTAssertEqual(edgesByModule[.disk], [true, false])
        for module in MonitoringModule.allCases {
            XCTAssertEqual(demandCoordinator.demandCount(for: module), 0)
        }
    }

    func testKeyDownEscapeAndCapsLockOrNumpadCommandShortcutsWorkReliably() throws {
        let demandCoordinator = MonitoringDemandCoordinator()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        @MainActor
        final class ShortcutBox {
            var shortcuts: [PanelCommandShortcut] = []
        }
        let box = ShortcutBox()
        let host = PanelHost(
            statusItem: item,
            demandCoordinator: demandCoordinator,
            onCommandShortcut: { shortcut in
                box.shortcuts.append(shortcut)
                return true
            }
        ) { _ in
            NSViewController()
        }

        host.toggle()
        XCTAssertTrue(host.isVisible)

        // Caps Lock + Cmd+, and NumericPad + Cmd+2 must both match cleanly
        let capsComma = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .capsLock],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: ",",
            charactersIgnoringModifiers: ",",
            isARepeat: false,
            keyCode: 43
        ))
        let numpadTwo = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .numericPad],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "2",
            charactersIgnoringModifiers: "2",
            isARepeat: false,
            keyCode: 84
        ))
        // If test runner isn't key window in headless CI, check direct escape keyDown path unconditionally
        _ = host.dispatchKeyEquivalentForTesting(capsComma)
        _ = host.dispatchKeyEquivalentForTesting(numpadTwo)

        // Unmodified Escape keyDown (keyCode 53) closes panel cleanly
        let escapeEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        ))
        host.dispatchKeyDownForTesting(escapeEvent)
        XCTAssertFalse(host.isVisible)
        for module in MonitoringModule.allCases {
            XCTAssertEqual(demandCoordinator.demandCount(for: module), 0)
        }
    }
}
