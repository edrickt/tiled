import ApplicationServices
import XCTest

@testable import tiled

/// The birth-subscription retry and the post-regrant rebuild, at the live
/// adapter's seams: a fake observer driver, a captured retry scheduler, and
/// an injected trust probe. Nothing here needs an Accessibility grant, a
/// real AXObserver, or a session event tap.
final class AccessibilityRearmTests: XCTestCase {
    private let created = kAXWindowCreatedNotification as String

    /// A retry the adapter asked for, held until the test fires it.
    private final class Scheduler {
        private(set) var delays: [TimeInterval] = []
        private var work: [() -> Void] = []

        func schedule(_ delay: TimeInterval, _ job: @escaping () -> Void) {
            delays.append(delay)
            work.append(job)
        }

        var pending: Int { work.count }

        /// Fires the oldest pending retry; false when none is waiting.
        @discardableResult
        func fireNext() -> Bool {
            guard !work.isEmpty else { return false }
            work.removeFirst()()
            return true
        }
    }

    private func makeGateway(
        driver: FakeAXObserverDriver, scheduler: Scheduler = Scheduler(),
        running: [pid_t] = [], trusted: Bool = true,
        tapFactory: @escaping (
            CGEventTapCallBack, CGEventMask, UnsafeMutableRawPointer?
        ) -> CFMachPort? = { _, _, _ in nil }
    ) -> LiveWindowGateway {
        LiveWindowGateway(
            observerDriver: driver,
            spaceTable: { [:] },
            workspaceNotifications: NotificationCenter(),
            writeRetrySleep: { _ in },
            runningProcessIDs: { running },
            ownProcessID: { 0 },
            windowList: { _ in [] },
            titleBarTapFactory: tapFactory,
            scheduleRetry: scheduler.schedule,
            trustProbe: { trusted })
    }

    // MARK: Birth subscription retry (M1)

    func testAFailedRegistrationAtLaunchIsRetriedAndLandsOnce() {
        let driver = FakeAXObserverDriver()
        driver.addFailures[created] = .cannotComplete
        let scheduler = Scheduler()
        let gateway = makeGateway(driver: driver, scheduler: scheduler)
        gateway.observeWindowCreations { _, _ in }

        gateway.appLaunched(pid: 11)
        XCTAssertEqual(scheduler.delays, [LiveWindowGateway.creationRetryDelays[0]])
        XCTAssertEqual(driver.observers.first?.notifications, [])

        driver.addFailures[created] = nil
        scheduler.fireNext()

        XCTAssertEqual(driver.observers.count, 1, "the retry reuses the pid's observer")
        XCTAssertEqual(driver.observers.first?.notifications, [created])
        XCTAssertEqual(scheduler.pending, 0, "a landed registration ends the sequence")
    }

    func testAFailedObserverCreationAtLaunchIsRetried() {
        let driver = FakeAXObserverDriver()
        driver.createError = .cannotComplete
        let scheduler = Scheduler()
        let gateway = makeGateway(driver: driver, scheduler: scheduler)
        gateway.observeWindowCreations { _, _ in }

        gateway.appLaunched(pid: 11)
        XCTAssertEqual(scheduler.pending, 1)

        driver.createError = nil
        scheduler.fireNext()

        XCTAssertEqual(driver.observers.map(\.pid), [11])
        XCTAssertEqual(driver.observers.first?.notifications, [created])
    }

    func testTheRetrySequenceIsBoundedAndBacksOff() {
        let driver = FakeAXObserverDriver()
        driver.addFailures[created] = .cannotComplete
        let scheduler = Scheduler()
        let gateway = makeGateway(driver: driver, scheduler: scheduler)
        gateway.observeWindowCreations { _, _ in }
        gateway.appLaunched(pid: 11)

        while scheduler.fireNext() {}

        XCTAssertEqual(
            scheduler.delays, LiveWindowGateway.creationRetryDelays,
            "one timer per attempt, spaced by the backoff, then silence")
    }

    func testRepeatedSubscribesWhilePendingScheduleOneTimer() {
        let driver = FakeAXObserverDriver()
        driver.addFailures[created] = .cannotComplete
        let scheduler = Scheduler()
        let gateway = makeGateway(driver: driver, scheduler: scheduler)
        gateway.observeWindowCreations { _, _ in }

        gateway.appLaunched(pid: 11)
        gateway.appLaunched(pid: 11)
        gateway.appActivated(pid: 11)

        XCTAssertEqual(scheduler.pending, 1)
        XCTAssertEqual(driver.observers.count, 1)
    }

    func testActivationHealsASubscriptionThatRanOutOfRetries() {
        let driver = FakeAXObserverDriver()
        driver.addFailures[created] = .cannotComplete
        let scheduler = Scheduler()
        let gateway = makeGateway(driver: driver, scheduler: scheduler)
        gateway.observeWindowCreations { _, _ in }
        gateway.appLaunched(pid: 11)
        while scheduler.fireNext() {}

        driver.addFailures[created] = nil
        gateway.appActivated(pid: 11)

        XCTAssertEqual(driver.observers.first?.notifications, [created])
    }

    func testActivationOfAnAlreadySubscribedAppRegistersNothingTwice() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(driver: driver, running: [11])
        gateway.observeWindowCreations { _, _ in }
        XCTAssertEqual(driver.observers.first?.notifications, [created])

        gateway.appActivated(pid: 11)
        gateway.appActivated(pid: 11)

        XCTAssertEqual(driver.observers.count, 1)
        XCTAssertEqual(driver.observers.first?.notifications, [created])
    }

    func testActivationDoesNotSubscribeBeforeTheControllerAsks() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(driver: driver)

        gateway.appActivated(pid: 11)

        XCTAssertTrue(driver.observers.isEmpty, "no creation handler, no subscription")
    }

    func testPreTrustFailuresScheduleNoRetry() {
        let driver = FakeAXObserverDriver()
        driver.createError = .apiDisabled
        let scheduler = Scheduler()
        let gateway = makeGateway(
            driver: driver, scheduler: scheduler, running: [11], trusted: false)

        gateway.observeWindowCreations { _, _ in }

        XCTAssertEqual(scheduler.pending, 0, "the grant re-runs the sweep itself")
    }

    func testARetryFiringAfterTheAppQuitDoesNothing() {
        let driver = FakeAXObserverDriver()
        driver.addFailures[created] = .cannotComplete
        let scheduler = Scheduler()
        let gateway = makeGateway(driver: driver, scheduler: scheduler)
        gateway.observeWindowCreations { _, _ in }
        gateway.appLaunched(pid: 11)

        gateway.appTerminated(pid: 11)
        driver.addFailures[created] = nil
        scheduler.fireNext()

        XCTAssertTrue(
            driver.observers.allSatisfy { $0.notifications.isEmpty },
            "a quit app's retry must not resubscribe")
        XCTAssertEqual(scheduler.pending, 0)
    }

    // MARK: Rebuild after a regrant (M2)

    func testRearmReinstallsTheTitleBarTap() {
        var attempts = 0
        let gateway = makeGateway(driver: FakeAXObserverDriver()) { _, _, _ in
            attempts += 1
            return nil
        }
        gateway.observeTitleBarDoubleClicks { _ in }
        XCTAssertEqual(attempts, 1)

        gateway.rearmAfterTrustRegained()

        XCTAssertEqual(attempts, 2, "the stale tap is dropped and a fresh one requested")
    }

    func testRearmKeepsADisabledGestureDisabled() {
        var attempts = 0
        let gateway = makeGateway(driver: FakeAXObserverDriver()) { _, _, _ in
            attempts += 1
            return nil
        }
        gateway.observeTitleBarDoubleClicks { _ in }
        gateway.setTitleBarDoubleClicksEnabled(false)
        let before = attempts

        gateway.rearmAfterTrustRegained()

        XCTAssertEqual(attempts, before, "a regrant must not arm a switched-off gesture")
    }

    func testRearmReRegistersObservedWindowsOnAFreshObserver() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(driver: driver)
        let frames = FakeWindowFrames(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let handle = gateway.registerTestWindow(pid: 21, token: 7001, frames: frames)
        var changes = 0
        gateway.observe(handle, onChange: { changes += 1 }, onDestroyed: {})
        let old = driver.observers[0]
        XCTAssertEqual(old.notifications.count, 3)

        gateway.rearmAfterTrustRegained()

        XCTAssertTrue(
            driver.removedRunLoopSources.contains { $0 === old },
            "the old observer's run-loop source is retired")
        XCTAssertEqual(driver.observers.count, 2)
        XCTAssertEqual(driver.observers[1].pid, 21)
        XCTAssertEqual(
            driver.observers[1].notifications.sorted(),
            old.notifications.sorted(),
            "the window's three notifications are registered again")
        gateway.handleAXNotification(
            notification: kAXWindowMovedNotification as String, token: 7001)
        XCTAssertEqual(changes, 1, "the stored handler still routes")
    }

    func testRearmResubscribesBirthsForRunningApps() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(driver: driver, running: [31, 32])
        gateway.observeWindowCreations { _, _ in }
        XCTAssertEqual(driver.observers.count, 2)

        gateway.rearmAfterTrustRegained()

        XCTAssertEqual(driver.observers.count, 4)
        XCTAssertTrue(
            driver.observers.suffix(2).allSatisfy { $0.notifications == [created] },
            "each running app's creation notification is registered on a fresh observer")
        XCTAssertEqual(driver.removedRunLoopSources.count, 2)
    }

    func testRearmCancelsPendingBirthRetries() {
        let driver = FakeAXObserverDriver()
        driver.addFailures[created] = .cannotComplete
        let scheduler = Scheduler()
        let gateway = makeGateway(driver: driver, scheduler: scheduler, running: [41])
        gateway.observeWindowCreations { _, _ in }
        XCTAssertEqual(scheduler.pending, 1)

        driver.addFailures[created] = nil
        gateway.rearmAfterTrustRegained()
        XCTAssertEqual(driver.observers.last?.notifications, [created])

        scheduler.fireNext()
        XCTAssertEqual(
            driver.observers.last?.notifications, [created],
            "the stale timer finds the subscription landed and adds nothing")
        XCTAssertEqual(
            driver.observers.last?.notifications.count, 1)
    }

    // MARK: The gate that decides when to rebuild

    func testOnlyARevokeAfterStartArmsTheNextGrant() {
        var gate = TrustRearmGate()
        XCTAssertFalse(gate.observe(trusted: true, started: true), "no revoke seen")
        XCTAssertFalse(gate.observe(trusted: false, started: true))
        XCTAssertTrue(gate.observe(trusted: true, started: true))
        XCTAssertFalse(
            gate.observe(trusted: true, started: true), "one rebuild per revoke")
    }

    func testAPreStartFlipNeverArms() {
        var gate = TrustRearmGate()
        XCTAssertFalse(gate.observe(trusted: false, started: false))
        XCTAssertFalse(
            gate.observe(trusted: true, started: false),
            "the first grant belongs to start(), not the rebuild")
        XCTAssertFalse(gate.observe(trusted: true, started: true))
    }

    func testRepeatedRevokesStillRebuildOnce() {
        var gate = TrustRearmGate()
        _ = gate.observe(trusted: false, started: true)
        _ = gate.observe(trusted: false, started: true)
        XCTAssertTrue(gate.observe(trusted: true, started: true))
        XCTAssertFalse(gate.observe(trusted: true, started: true))
    }

    func testTheControllerForwardsTheRebuildToTheGateway() {
        let harness = ControllerHarness(screens: [], isMouseDown: { false })
        harness.controller.rearmAfterTrustRegained()
        XCTAssertEqual(harness.gateway.trustRearms, 1)
    }
}
