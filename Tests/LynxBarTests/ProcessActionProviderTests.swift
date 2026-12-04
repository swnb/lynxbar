import XCTest
@testable import LynxBar

@MainActor
final class ProcessActionProviderTests: XCTestCase {
    private let policy = ProcessActionEligibilityPolicy(currentUID: 501, lynxBarPID: 12, lynxBarBundleIdentifier: "test.stats")

    func testFinalSynchronousControllerCheckRejectsEvidenceChangedDuringIdentityRead() {
        let target = processTestTarget()
        let handle = ProcessTestApplicationHandle(snapshot: target.application)
        let state = ProcessTestEvidenceState()
        let controller = SystemRunningApplicationController(applicationLookup: { _ in handle }, identityLookup: { _ in
            state.isCurrent = false
            return target.process
        })
        let result = controller.requestQuit(target: target, kind: .normalQuit, policy: policy,
                                             evidenceIsCurrent: { state.isCurrent })
        XCTAssertEqual(result, .stale)
        XCTAssertEqual(handle.normalRequests, 0)
    }
    func testFinalRequestRetainsInspectedObjectWhenPIDIsReplacedDuringIdentityRead() {
        let target = processTestTarget()
        let original = ProcessTestApplicationHandle(snapshot: target.application)
        let replacement = ProcessTestApplicationHandle(snapshot: processTestTarget(microseconds: 2).application)
        var current: any RunningApplicationHandle = original
        var lookups = 0
        let controller = SystemRunningApplicationController(applicationLookup: { _ in
            lookups += 1
            return current
        }, identityLookup: { _ in
            current = replacement
            return target.process
        })
        XCTAssertEqual(controller.requestQuit(target: target, kind: .normalQuit, policy: policy), .accepted(true))
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(original.normalRequests, 1)
        XCTAssertEqual(replacement.normalRequests, 0)
    }
    func testControllerRejectsPIDReuseAndFreshOwnershipWithoutSendingRequest() {
        let target = processTestTarget()
        for current in [processTestTarget(microseconds: 2), processTestTarget(uid: 999)] {
            let handle = ProcessTestApplicationHandle(snapshot: current.application)
            let controller = SystemRunningApplicationController(applicationLookup: { _ in handle }, identityLookup: { _ in current.process })
            XCTAssertEqual(controller.requestQuit(target: target, kind: .normalQuit, policy: policy), .stale)
            XCTAssertEqual(handle.normalRequests, 0)
        }
        let protected = processTestTarget(bundle: "com.apple.dock")
        let handle = ProcessTestApplicationHandle(snapshot: protected.application)
        let controller = SystemRunningApplicationController(applicationLookup: { _ in handle }, identityLookup: { _ in protected.process })
        XCTAssertEqual(controller.requestQuit(target: protected, kind: .normalQuit, policy: policy), .ineligible(.protectedSystemRole))
        XCTAssertEqual(handle.normalRequests, 0)
    }
    func testAcceptanceDoesNotEqualExitAndTimeoutIssuesSingleUseForcePermit() async throws {
        let target = processTestTarget()
        let controller = ProcessTestController(target: target)
        let reader = ProcessTestIdentityReader(status: .identified(target.process))
        let provider = ProcessActionProvider(identityReader: reader, applicationController: controller,
            waiter: ProcessTestWaiter(), eligibilityPolicy: policy, maximumPollCount: 1)
        let normal = await provider.requestNormalQuit(target)
        XCTAssertEqual(normal.outcome, .timedOut)
        XCTAssertEqual(normal.requestAccepted, true)
        let permit = try XCTUnwrap(normal.forceQuitPermit)
        let force = await provider.requestForceQuit(target, permit: permit)
        XCTAssertEqual(force.outcome, .timedOut)
        let repeatResult = await provider.requestForceQuit(target, permit: permit)
        XCTAssertEqual(repeatResult.outcome, .forceNotAuthorized)
        XCTAssertEqual(controller.forceRequests, 1)
    }
    func testUnavailableIdentityNeverVerifiesExitOrOffersForce() async {
        let target = processTestTarget()
        let provider = ProcessActionProvider(identityReader: ProcessTestIdentityReader(status: .unavailable),
            applicationController: ProcessTestController(target: target), waiter: ProcessTestWaiter(),
            eligibilityPolicy: policy, maximumPollCount: 1)
        let result = await provider.requestNormalQuit(target)
        XCTAssertEqual(result.outcome, .unknown)
        XCTAssertNil(result.forceQuitPermit)
    }
    func testKnownExitIsVerifiedAndNormalRefusalDoesNotForceAutomatically() async throws {
        let target = processTestTarget()
        let controller = ProcessTestController(target: target)
        let provider = ProcessActionProvider(identityReader: ProcessTestIdentityReader(status: .exited),
            applicationController: controller, waiter: ProcessTestWaiter(), eligibilityPolicy: policy)
        let exited = await provider.requestNormalQuit(target)
        XCTAssertEqual(exited.outcome, .exited)
        XCTAssertNil(exited.forceQuitPermit)
        controller.accepts = false
        let refused = await provider.requestNormalQuit(target)
        XCTAssertEqual(refused.outcome, .refused)
        XCTAssertNotNil(refused.forceQuitPermit)
        XCTAssertEqual(controller.forceRequests, 0)
    }
    func testForcePermitExpiresAndFreshPIDReuseIsRejected() async throws {
        let target = processTestTarget()
        let controller = ProcessTestController(target: target)
        controller.accepts = false
        let clock = ProcessTestClock(Date(timeIntervalSince1970: 100))
        let provider = ProcessActionProvider(identityReader: ProcessTestIdentityReader(status: .identified(target.process)),
            applicationController: controller, waiter: ProcessTestWaiter(), eligibilityPolicy: policy, now: { clock.value() })
        let normal = await provider.requestNormalQuit(target)
        let permit = try XCTUnwrap(normal.forceQuitPermit)
        clock.advance(31)
        let expired = await provider.requestForceQuit(target, permit: permit)
        XCTAssertEqual(expired.outcome, .forceNotAuthorized)
        XCTAssertEqual(controller.forceRequests, 0)
        let next = await provider.requestNormalQuit(target)
        controller.target = processTestTarget(microseconds: 2)
        let stale = await provider.requestForceQuit(target, permit: try XCTUnwrap(next.forceQuitPermit))
        XCTAssertEqual(stale.outcome, .stale)
        XCTAssertEqual(controller.forceRequests, 0)
    }

    func testDirectTerminationForGUIAppSupportsDirectQuitAndDirectForceQuit() async {
        let gui = processTestTarget()
        let direct = DirectProcessTarget(
            identity: gui.process,
            displayName: "Helper",
            application: gui.application,
            executablePath: gui.application.executableURL?.path
        )
        let controller = ProcessTestController(target: gui)
        let signalSender = ProcessTestSignalSender(delivery: .delivered)
        let provider = ProcessActionProvider(
            identityReader: ProcessTestIdentityReader(status: .exited),
            applicationController: controller,
            signalSender: signalSender,
            waiter: ProcessTestWaiter(),
            eligibilityPolicy: policy
        )

        let normalResult = await provider.requestDirectTermination(direct, kind: .normalQuit)
        XCTAssertEqual(normalResult.outcome, .exited)
        XCTAssertEqual(controller.normalRequests, 1)
        XCTAssertEqual(controller.forceRequests, 0)
        XCTAssertTrue(signalSender.recordedSignals.isEmpty)

        let forceResult = await provider.requestDirectTermination(direct, kind: .forceQuit)
        XCTAssertEqual(forceResult.outcome, .exited)
        XCTAssertEqual(controller.forceRequests, 1)
        XCTAssertTrue(signalSender.recordedSignals.isEmpty)
    }

    func testDirectTerminationForCLIProcessSendsVerifiedSIGTERMAndSIGKILL() async {
        let cli = directProcessTestTarget(pid: 5120, name: "node", bundle: nil, policy: nil)
        let identityReader = ProcessTestSequencedIdentityReader(
            identityResult: cli.identity,
            statuses: [.exited]
        )
        let signalSender = ProcessTestSignalSender(delivery: .delivered)
        let provider = ProcessActionProvider(
            identityReader: identityReader,
            applicationController: ProcessTestNilSnapshotController(),
            signalSender: signalSender,
            waiter: ProcessTestWaiter(),
            eligibilityPolicy: policy
        )

        let termResult = await provider.requestDirectTermination(cli, kind: .normalQuit)
        XCTAssertEqual(termResult.outcome, .exited)
        XCTAssertEqual(signalSender.recordedSignals.count, 1)
        XCTAssertEqual(signalSender.recordedSignals.first?.signal, SIGTERM)
        XCTAssertEqual(signalSender.recordedSignals.first?.pid, 5120)

        let killResult = await provider.requestDirectTermination(cli, kind: .forceQuit)
        XCTAssertEqual(killResult.outcome, .exited)
        XCTAssertEqual(signalSender.recordedSignals.count, 2)
        XCTAssertEqual(signalSender.recordedSignals.last?.signal, SIGKILL)
    }

    func testDirectTerminationRejectsReusedPIDProtectedProcessAndMapsSignalErrors() async {
        let cli = directProcessTestTarget(pid: 5121, microseconds: 10, name: "python3", bundle: nil, policy: nil)
        let reusedIdentity = directProcessTestTarget(pid: 5121, microseconds: 99, name: "python3", bundle: nil, policy: nil).identity
        let signalSender = ProcessTestSignalSender(delivery: .delivered)

        // 1. Reused PID (different startTime microseconds) -> .stale, zero signals sent
        let staleProvider = ProcessActionProvider(
            identityReader: ProcessTestSequencedIdentityReader(identityResult: reusedIdentity, statuses: [.identified(reusedIdentity)]),
            applicationController: ProcessTestNilSnapshotController(),
            signalSender: signalSender,
            waiter: ProcessTestWaiter(),
            eligibilityPolicy: policy
        )
        let staleResult = await staleProvider.requestDirectTermination(cli, kind: .forceQuit)
        XCTAssertEqual(staleResult.outcome, .stale)
        XCTAssertTrue(signalSender.recordedSignals.isEmpty)

        // 2. Root-owned or protected process -> .ineligible, zero signals sent
        let rootTarget = directProcessTestTarget(pid: 5122, uid: 0, name: "launchdaemon", bundle: nil, policy: nil)
        let rootResult = await staleProvider.requestDirectTermination(rootTarget, kind: .forceQuit)
        XCTAssertEqual(rootResult.outcome, .ineligible(.rootOwned))
        XCTAssertTrue(signalSender.recordedSignals.isEmpty)

        // 3. ESRCH (.alreadyExited) -> .exited; EPERM (.permissionDenied) -> .refused
        let esrchProvider = ProcessActionProvider(
            identityReader: ProcessTestSequencedIdentityReader(identityResult: cli.identity, statuses: [.exited]),
            applicationController: ProcessTestNilSnapshotController(),
            signalSender: ProcessTestSignalSender(delivery: .alreadyExited),
            waiter: ProcessTestWaiter(),
            eligibilityPolicy: policy
        )
        let esrchResult = await esrchProvider.requestDirectTermination(cli, kind: .forceQuit)
        XCTAssertEqual(esrchResult.outcome, .exited)

        let epermProvider = ProcessActionProvider(
            identityReader: ProcessTestSequencedIdentityReader(identityResult: cli.identity, statuses: [.identified(cli.identity)]),
            applicationController: ProcessTestNilSnapshotController(),
            signalSender: ProcessTestSignalSender(delivery: .permissionDenied),
            waiter: ProcessTestWaiter(),
            eligibilityPolicy: policy
        )
        let epermResult = await epermProvider.requestDirectTermination(cli, kind: .forceQuit)
        XCTAssertEqual(epermResult.outcome, .refused)
    }

    func testDirectProcessActionControllerConfirmationExitAndForceEscalation() async throws {
        let cli = directProcessTestTarget(pid: 5130, name: "language_server", bundle: nil, policy: nil)
        let rootTarget = directProcessTestTarget(pid: 5131, uid: 0, name: "rootd", bundle: nil, policy: nil)
        let executor = DirectTestExecutor(nextOutcome: .timedOut)
        let controller = DirectProcessActionController(
            executor: executor,
            coordinator: RemediationCoordinator(),
            eligibilityPolicy: policy
        )

        // Ineligible target never opens confirmation
        controller.request(.forceQuit, for: rootTarget)
        XCTAssertNil(controller.pendingRequest)

        // Normal quit times out -> exposes one-click Force Quit escalation
        controller.request(.normalQuit, for: cli)
        XCTAssertEqual(controller.pendingRequest?.kind, .normalQuit)
        controller.confirmPending()
        let timedOut = await waitUntil { controller.executingTargetID == nil && controller.statusMessage != nil }
        XCTAssertTrue(timedOut)
        XCTAssertEqual(controller.statusMessage?.isWarning, true)
        XCTAssertEqual(controller.statusMessage?.escalationTarget, cli)
        XCTAssertFalse(controller.isTerminated(cli))

        // Escalate to Force Quit -> confirmed exit marks target terminated
        await executor.setOutcome(.exited)
        controller.request(.forceQuit, for: cli)
        XCTAssertEqual(controller.pendingRequest?.kind, .forceQuit)
        controller.confirmPending()
        let exited = await waitUntil { controller.executingTargetID == nil && controller.isTerminated(cli) }
        XCTAssertTrue(exited)
        XCTAssertEqual(controller.statusMessage?.isWarning, false)
        XCTAssertNil(controller.statusMessage?.escalationTarget)
    }

    private func waitUntil(timeout: Duration = .seconds(2), predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }
}
@MainActor
private final class ProcessTestApplicationHandle: RunningApplicationHandle {
    let snapshot: RunningApplicationSnapshot
    var normalRequests = 0
    var forceRequests = 0
    init(snapshot: RunningApplicationSnapshot) { self.snapshot = snapshot }
    func requestQuit(force: Bool) -> Bool {
        if force { forceRequests += 1 } else { normalRequests += 1 }
        return true
    }
}
@MainActor
final class ProcessTestController: RunningApplicationControlling {
    var target: ProcessActionTarget
    var accepts = true
    var normalRequests = 0
    var forceRequests = 0
    init(target: ProcessActionTarget) { self.target = target }
    func snapshot(for pid: Int32) -> RunningApplicationSnapshot? { target.application }
    func requestQuit(target prepared: ProcessActionTarget, kind: ProcessActionKind, policy: ProcessActionEligibilityPolicy) -> ProcessQuitRequestResult {
        guard prepared.matchesActionIdentity(target) else { return .stale }
        if case let .ineligible(reason) = policy.evaluate(target) { return .ineligible(reason) }
        if kind == .forceQuit { forceRequests += 1 } else { normalRequests += 1 }
        return .accepted(accepts)
    }
}
struct ProcessTestIdentityReader: ProcessIdentityReading {
    let status: ProcessIdentityStatus
    func identity(for pid: Int32) async -> ProcessKernelIdentity? {
        if case let .identified(identity) = status { return identity }
        return nil
    }
    func status(for pid: Int32) async -> ProcessIdentityStatus { status }
}
struct ProcessTestWaiter: ProcessActionWaiting { func wait(for interval: Duration) async {} }
final class ProcessTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func value() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ interval: TimeInterval) { lock.lock(); defer { lock.unlock() }; date.addTimeInterval(interval) }
}

@MainActor
private final class ProcessTestEvidenceState {
    var isCurrent = true
}

private final class ProcessTestSignalSender: ProcessSignalSending, @unchecked Sendable {
    private let lock = NSLock()
    let delivery: ProcessSignalDelivery
    private var signals: [(signal: Int32, pid: Int32)] = []

    init(delivery: ProcessSignalDelivery) {
        self.delivery = delivery
    }

    var recordedSignals: [(signal: Int32, pid: Int32)] {
        lock.lock()
        defer { lock.unlock() }
        return signals
    }

    func sendSignal(_ signal: Int32, to pid: Int32) -> ProcessSignalDelivery {
        lock.lock()
        signals.append((signal, pid))
        lock.unlock()
        return delivery
    }
}

private struct ProcessTestSequencedIdentityReader: ProcessIdentityReading {
    let identityResult: ProcessKernelIdentity?
    let statuses: [ProcessIdentityStatus]

    func identity(for pid: Int32) async -> ProcessKernelIdentity? {
        identityResult
    }

    func status(for pid: Int32) async -> ProcessIdentityStatus {
        statuses.first ?? .exited
    }
}

@MainActor
private final class ProcessTestNilSnapshotController: RunningApplicationControlling {
    func snapshot(for pid: Int32) -> RunningApplicationSnapshot? { nil }
    func requestQuit(
        target: ProcessActionTarget,
        kind: ProcessActionKind,
        policy: ProcessActionEligibilityPolicy
    ) -> ProcessQuitRequestResult {
        .stale
    }
}

private actor DirectTestExecutor: ProcessActionExecuting {
    private var nextOutcome: ProcessActionOutcome

    init(nextOutcome: ProcessActionOutcome) {
        self.nextOutcome = nextOutcome
    }

    func setOutcome(_ outcome: ProcessActionOutcome) {
        nextOutcome = outcome
    }

    func currentTarget(pid: Int32) async -> ProcessActionTarget? { nil }
    func requestNormalQuit(_ preparedTarget: ProcessActionTarget) async -> ProcessActionResult {
        ProcessActionResult(kind: .normalQuit, outcome: nextOutcome, requestAccepted: true, forceQuitPermit: nil)
    }
    func requestForceQuit(_ preparedTarget: ProcessActionTarget, permit: ProcessForceQuitPermit) async -> ProcessActionResult {
        ProcessActionResult(kind: .forceQuit, outcome: nextOutcome, requestAccepted: true, forceQuitPermit: nil)
    }
    func requestDirectTermination(_ target: DirectProcessTarget, kind: ProcessActionKind) async -> ProcessActionResult {
        ProcessActionResult(kind: kind, outcome: nextOutcome, requestAccepted: true, forceQuitPermit: nil)
    }
}
