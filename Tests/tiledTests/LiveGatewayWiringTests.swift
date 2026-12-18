import ApplicationServices
import CoreGraphics
import XCTest

@testable import tiled

/// The live adapter's wiring, exercised without an Accessibility grant:
/// the Space table and its cache, observer registration and routing, and
/// the frame write pair with its partial-write rollback. Fakes stand in
/// for the window server and AX, so no real observer, permission prompt,
/// or Space table is involved.
final class LiveGatewayWiringTests: XCTestCase {
    private func makeGateway(
        observerDriver: FakeAXObserverDriver = FakeAXObserverDriver(),
        spaceTable: @escaping () -> [CGDirectDisplayID: SpaceID] = { [:] },
        existingSpacesTable: @escaping () -> [CGDirectDisplayID: Set<SpaceID>] = { [:] },
        now: @escaping () -> Date = Date.init,
        writeRetrySleep: @escaping (TimeInterval) -> Void = { _ in },
        runningProcessIDs: @escaping () -> [pid_t] = { [] },
        ownProcessID: @escaping () -> pid_t = { 0 },
        windowList: @escaping (pid_t) -> [AXUIElement]? = { _ in nil },
        windowNumberReader: @escaping (AXUIElement?) -> CGWindowID? = { _ in nil },
        windowServerNumbers: @escaping () -> Set<CGWindowID>? = { nil },
        elementFrameReader: @escaping (AXUIElement?) -> CGRect? = { _ in nil },
        tabGroupTokenReader: @escaping (AXUIElement?) -> UInt? = { _ in nil },
        processBundleIdentifier: @escaping (pid_t) -> String? = { _ in nil },
        framesFactory: @escaping (AXUIElement) -> WindowFrames = {
            AXWindowFrames(element: $0)
        }
    ) -> LiveWindowGateway {
        LiveWindowGateway(
            observerDriver: observerDriver,
            spaceTable: spaceTable,
            existingSpacesTable: existingSpacesTable,
            now: now,
            workspaceNotifications: NotificationCenter(),
            writeRetrySleep: writeRetrySleep,
            runningProcessIDs: runningProcessIDs,
            ownProcessID: ownProcessID,
            windowList: windowList,
            windowNumberReader: windowNumberReader,
            windowServerNumbers: windowServerNumbers,
            elementFrameReader: elementFrameReader,
            tabGroupTokenReader: tabGroupTokenReader,
            processBundleIdentifier: processBundleIdentifier,
            framesFactory: framesFactory,
            // Never arm a real session tap in the suite: it would consume
            // the test machine's clicks for the rest of the run.
            titleBarTapFactory: { _, _, _ in nil })
    }

    // MARK: Birth subscription dedupe (TO-06)

    /// The launch sweep and the post-trust re-subscribe both loop every
    /// running app. The seed read came before the registry's dedupe, so the
    /// second sweep re-read every app's window list for observers that were
    /// already in place.
    func testReSubscribingAlreadyObservedAppsDoesNotReReadTheirWindowLists() {
        var reads: [pid_t] = []
        let gateway = makeGateway(
            runningProcessIDs: { [11, 12] },
            windowList: { pid in
                reads.append(pid)
                return []
            })

        gateway.observeWindowCreations { _, _ in }
        XCTAssertEqual(reads.sorted(), [11, 12], "the launch sweep baselines each app once")

        gateway.observeWindowCreations { _, _ in }

        XCTAssertEqual(
            reads.sorted(), [11, 12],
            "an already-observed app is not re-read on the post-trust sweep")
    }

    /// A first sweep whose window list would not read leaves no baseline.
    /// The already-registered observer then has no work, so the second
    /// subscribe used to skip the seed too; a later creation reported the
    /// app's pre-existing windows as births.
    func testAnUnreadableBaselineIsRetriedAndTheOldWindowIsNotABirth() {
        let pid: pid_t = 999_997
        let oldWindow = AXUIElementCreateApplication(pid)
        var reads = 0
        let gateway = makeGateway(
            runningProcessIDs: { [pid] },
            windowList: { _ in
                reads += 1
                return reads == 1 ? nil : [oldWindow]
            })
        var births: [WindowHandle] = []
        gateway.observeWindowCreations { handle, _ in births.append(handle) }
        XCTAssertEqual(reads, 1, "the app's list would not read")

        gateway.observeWindowCreations { handle, _ in births.append(handle) }

        XCTAssertEqual(
            reads, 2,
            "the second subscribe retries the missing baseline even though the observer is registered")
        gateway.handleAXNotification(
            notification: kAXWindowCreatedNotification as String,
            token: UInt(CFHash(oldWindow)), pid: pid, element: oldWindow)
        XCTAssertEqual(
            reads, 2,
            "the baselined window routes as already known; no list-diff fallback")
        XCTAssertTrue(
            births.isEmpty, "a window open before the subscription is never a birth")
    }

    // MARK: Churned identity unregisters (TO-07)

    /// An app that replaces its window element (Terminal does on every tab
    /// switch) re-registers on the new element but left the old element's
    /// three notifications on the shared per-pid observer forever.
    func testAChurnedIdentityUnregistersTheOldElementsNotifications() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let oldElement = AXUIElementCreateApplication(100)
        let newElement = AXUIElementCreateApplication(101)
        let frames = CGRect(x: 10, y: 20, width: 200, height: 100)
        let handle = gateway.registerTestWindow(
            pid: 100, token: UInt(CFHash(oldElement)),
            frames: FakeWindowFrames(frame: frames), element: oldElement)
        gateway.observe(handle, onChange: {}, onDestroyed: {})
        XCTAssertEqual(
            driver.observers.first?.notifications.count, 3,
            "the first registration covers the three window notifications")

        gateway.adoptTestWindow(
            handle, token: UInt(CFHash(newElement)),
            frames: FakeWindowFrames(frame: frames), element: newElement)

        let removals = driver.observers.first?.removedNotifications ?? []
        XCTAssertEqual(removals.count, 3, "the old element is unregistered")
        XCTAssertEqual(
            Set(removals.map(\.token)), [UInt(CFHash(oldElement))],
            "every removal names the element the identity left")
        XCTAssertEqual(
            driver.observers.first?.notifications.count, 6,
            "the new element still registers its three")
    }

    // MARK: Space inventory cache (TO-05)

    /// The inventory is a private window-server table copy plus a UUID
    /// string per display, and every action's vanished-canvas prune read
    /// it. It changes only when a Space is created or deleted.
    func testSpaceInventoryIsCachedAcrossActions() {
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(
            existingSpacesTable: {
                reads += 1
                return [7: [SpaceID(rawValue: 70), SpaceID(rawValue: 71)]]
            },
            now: { clock })

        XCTAssertEqual(gateway.existingSpaceIDs[7]?.count, 2)
        clock = clock.addingTimeInterval(1)
        XCTAssertEqual(gateway.existingSpaceIDs[7]?.count, 2)
        XCTAssertEqual(reads, 1, "two actions, one inventory read")
    }

    func testSpaceChangeDropsTheSpaceInventory() {
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(
            existingSpacesTable: {
                reads += 1
                return [7: [SpaceID(rawValue: 70)]]
            },
            now: { clock })

        _ = gateway.existingSpaceIDs
        gateway.spaceDidChange()
        clock = clock.addingTimeInterval(0.01)
        _ = gateway.existingSpaceIDs

        XCTAssertEqual(
            reads, 2,
            "a Space switch invalidates the inventory before the next action")
    }

    func testSpaceInventoryExpiresAtThePruneCadence() {
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(
            existingSpacesTable: {
                reads += 1
                return [7: [SpaceID(rawValue: 70)]]
            },
            now: { clock })

        _ = gateway.existingSpaceIDs
        clock = clock.addingTimeInterval(5.1)
        _ = gateway.existingSpaceIDs

        XCTAssertEqual(
            reads, 2,
            "the memo never outlives the deleted-Space detection window")
    }

    // MARK: Space lookup and cache

    func testSpaceLookupPopulatesTheCacheOnFirstUse() {
        let display: CGDirectDisplayID = 7
        let space = SpaceID(rawValue: 70)
        var reads = 0
        let gateway = makeGateway(spaceTable: {
            reads += 1
            return [display: space]
        })

        XCTAssertEqual(gateway.activeSpace(on: display), space)
        XCTAssertEqual(reads, 1, "the first lookup reads the window-server table")
    }

    func testRepeatedLookupInsideTheLifetimeUsesTheCachedTable() {
        let display: CGDirectDisplayID = 7
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(
            spaceTable: {
                reads += 1
                return [display: SpaceID(rawValue: 70)]
            },
            now: { clock })

        _ = gateway.activeSpace(on: display)
        clock = clock.addingTimeInterval(0.05)
        XCTAssertEqual(gateway.activeSpace(on: display), SpaceID(rawValue: 70))
        XCTAssertEqual(reads, 1, "a menu build's repeated rows share one table read")
    }

    func testLookupAfterTheLifetimeReReadsTheTable() {
        let display: CGDirectDisplayID = 7
        var space = SpaceID(rawValue: 70)
        var reads = 0
        var clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(
            spaceTable: {
                reads += 1
                return [display: space]
            },
            now: { clock })

        _ = gateway.activeSpace(on: display)
        space = SpaceID(rawValue: 71)
        clock = clock.addingTimeInterval(0.11)
        XCTAssertEqual(
            gateway.activeSpace(on: display), SpaceID(rawValue: 71),
            "a Space the notification missed is re-read once the cache goes stale")
        XCTAssertEqual(reads, 2)
    }

    func testDisplayZeroReturnsNilWithoutReadingTheTable() {
        var reads = 0
        let gateway = makeGateway(spaceTable: {
            reads += 1
            return [0: SpaceID(rawValue: 99)]
        })

        XCTAssertNil(gateway.activeSpace(on: 0))
        XCTAssertEqual(reads, 0, "display 0 is not a display: never consult the table")
    }

    func testSpaceChangeInvalidatesTheCacheAndNotifiesTheCanvasLayer() {
        let display: CGDirectDisplayID = 7
        var space = SpaceID(rawValue: 70)
        var reads = 0
        let clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(
            spaceTable: {
                reads += 1
                return [display: space]
            },
            now: { clock })
        var notified = 0
        gateway.observeSpaceChanges { notified += 1 }
        _ = gateway.activeSpace(on: display)

        space = SpaceID(rawValue: 71)
        gateway.spaceDidChange()

        XCTAssertEqual(notified, 1, "the swipe reaches the canvas layer")
        XCTAssertEqual(
            gateway.activeSpace(on: display), SpaceID(rawValue: 71),
            "the notification invalidates the cache, so the next lookup re-reads")
        XCTAssertEqual(reads, 2)
    }

    // MARK: Focus memo

    func testFocusedWindowMemoizesInsideTheLifetimeAndReReadsAfter() {
        var clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(now: { clock })
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        var reads = 0
        gateway.setTestFocusedWindow {
            reads += 1
            return handle
        }

        XCTAssertEqual(gateway.focusedWindow(), handle)
        XCTAssertEqual(gateway.focusedWindow(), handle)
        XCTAssertEqual(reads, 1, "a menu build's repeated asks share one focus read")

        clock = clock.addingTimeInterval(0.06)
        XCTAssertEqual(gateway.focusedWindow(), handle)
        XCTAssertEqual(reads, 2, "the lifetime only bounds a pass that races a notification")
    }

    func testReleasingTheFocusedHandleForcesAReRead() {
        let gateway = makeGateway()
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        var focused: WindowHandle? = handle
        gateway.setTestFocusedWindow { focused }
        XCTAssertEqual(gateway.focusedWindow(), handle)

        focused = nil
        gateway.release(handle)

        XCTAssertNil(
            gateway.focusedWindow(),
            "a released handle is never the memoized answer")
    }

    func testReleasingAnotherHandleKeepsTheFocusedAnswer() {
        let gateway = makeGateway()
        let focused = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        let other = gateway.registerTestWindow(
            pid: 100, token: 2, frames: FakeWindowFrames(frame: nil))
        var reads = 0
        gateway.setTestFocusedWindow {
            reads += 1
            return focused
        }
        XCTAssertEqual(gateway.focusedWindow(), focused)

        gateway.release(other)

        XCTAssertEqual(gateway.focusedWindow(), focused)
        XCTAssertEqual(reads, 1, "another window's release must not force an AX read")
    }

    // MARK: Observer registration

    func testFirstObserveCreatesOneObserverAndRegistersAllThreeNotifications() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let handle = gateway.registerTestWindow(
            pid: 100, token: 42,
            frames: FakeWindowFrames(
                frame: CGRect(x: 0, y: 0, width: 200, height: 100)))

        gateway.observe(handle, onChange: {}, onDestroyed: {})

        XCTAssertEqual(driver.observers.count, 1, "one observer per pid")
        XCTAssertEqual(driver.observers.first?.pid, 100)
        XCTAssertEqual(
            driver.observers.first?.notifications.sorted(),
            [
                kAXWindowResizedNotification, kAXWindowMovedNotification,
                kAXUIElementDestroyedNotification,
            ].map { $0 as String }.sorted(),
            "resize, move, and destroy all arrive through the one observer")
        XCTAssertTrue(
            driver.observers.first?.runLoopSourceAdded == true,
            "the observer's source is on the main runloop")
    }

    func testSecondHandleOnTheSamePIDReusesTheObserver() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let a = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        let b = gateway.registerTestWindow(
            pid: 100, token: 2, frames: FakeWindowFrames(frame: nil))

        gateway.observe(a, onChange: {}, onDestroyed: {})
        gateway.observe(b, onChange: {}, onDestroyed: {})

        XCTAssertEqual(
            driver.observers.count, 1,
            "one pid keeps one observer across its windows")
        XCTAssertEqual(
            driver.observers.first?.notifications.count, 6,
            "the second window registers its own three notifications")
    }

    func testFailedObserverCreationLeavesTheWindowRetryable() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let a = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        driver.createError = .cannotComplete

        gateway.observe(a, onChange: {}, onDestroyed: {})
        XCTAssertTrue(driver.observers.isEmpty)

        driver.createError = nil
        gateway.observe(a, onChange: {}, onDestroyed: {})
        XCTAssertEqual(driver.observers.count, 1)
        XCTAssertEqual(driver.observers.first?.notifications.count, 3)
    }

    func testFailedNotificationRegistrationLeavesTheWindowRetryable() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let a = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        driver.addFailures[kAXWindowResizedNotification as String] = .cannotComplete

        gateway.observe(a, onChange: {}, onDestroyed: {})
        XCTAssertEqual(driver.observers.first?.notifications.count, 2)

        driver.addFailures = [:]
        gateway.observe(a, onChange: {}, onDestroyed: {})
        XCTAssertEqual(
            driver.observers.first?.notifications.count, 5,
            "the retry re-adds all three, not just the failed one")
        XCTAssertEqual(driver.observers.count, 1, "the existing observer is reused")
    }

    func testDeliveredChangeNotificationCallsTheChangeHandler() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let a = gateway.registerTestWindow(
            pid: 100, token: 42, frames: FakeWindowFrames(frame: nil))
        var changes = 0
        var destroys = 0
        gateway.observe(
            a, onChange: { changes += 1 }, onDestroyed: { destroys += 1 })

        driver.deliver(kAXWindowResizedNotification as String, token: 42)
        driver.deliver(kAXWindowMovedNotification as String, token: 42)

        XCTAssertEqual(changes, 2)
        XCTAssertEqual(destroys, 0)
    }

    func testCreationPidResolvesTheDeliveredElementsOwner() {
        // The regression: a creation notification arrives with the
        // newborn window's element, never the subscribed app element, so
        // the app element's hash cannot route it. The owner is read off
        // the delivered element itself, with no Accessibility grant: the
        // pid travels with the proxy, nothing is read from the app.
        let me = ProcessInfo.processInfo.processIdentifier
        XCTAssertEqual(
            LiveAXObserverDriver.creationPid(
                from: AXUIElementCreateApplication(me)),
            me,
            "the delivered element must name its owning pid")
        XCTAssertEqual(
            LiveAXObserverDriver.creationPid(from: AXUIElementCreateApplication(1)),
            1,
            "resolution reads the proxy, never the app")
    }

    func testCreationNotificationForAnUnlistablePidDrawsNoBirth() {
        // A creation with an explicit owner whose app cannot list windows
        // has nothing to adopt: an unlistable pid draws no birth instead
        // of routing somewhere stale. (The owner is the delivered
        // window's pid, never the subscribed app element's token.)
        let gateway = makeGateway()
        var births = 0
        gateway.observeWindowCreations { _, _ in births += 1 }

        gateway.handleAXNotification(
            notification: kAXWindowCreatedNotification as String, token: 12345, pid: 999999)

        XCTAssertEqual(births, 0, "an unlistable pid draws no birth")
    }

    func testCreationNotificationWithoutAnOwnerMissesSilently() {
        // A creation whose delivered element could not name its pid (and
        // with no test-supplied owner) is unroutable: the app element's
        // token cannot stand in, because the callback token hashes the
        // newborn window. It must miss without crashing.
        let gateway = makeGateway()
        var births = 0
        gateway.observeWindowCreations { _, _ in births += 1 }

        gateway.handleAXNotification(
            notification: kAXWindowCreatedNotification as String, token: 12345)

        XCTAssertEqual(births, 0, "an unroutable creation draws no birth")
    }

    // MARK: Birth subscription

    func testBirthSubscriptionSkipsTheAppsOwnProcess() {
        // The audited bug: the running-app list contains Tiled itself, so
        // its own Settings/Welcome window was subscribed as a birth and
        // adopted as if it were a user window. The skip is subscribe-time.
        let driver = FakeAXObserverDriver()
        let ownPID: pid_t = 4242
        let otherPID: pid_t = 777
        let gateway = makeGateway(
            observerDriver: driver,
            runningProcessIDs: { [ownPID, otherPID] },
            ownProcessID: { ownPID })
        var births = 0
        gateway.observeWindowCreations { _, _ in births += 1 }

        XCTAssertEqual(
            driver.observers.map(\.pid), [otherPID],
            "only the other app's births are subscribed: Tiled's own pid never is")
    }

    func testLaunchSubscriptionSkipsTheAppsOwnProcess() {
        // The launch observer funnels through the same guard: a launch
        // report for the app itself can never subscribe its births.
        let driver = FakeAXObserverDriver()
        let ownPID: pid_t = 4242
        let otherPID: pid_t = 777
        let gateway = makeGateway(
            observerDriver: driver,
            runningProcessIDs: { [] },
            ownProcessID: { ownPID })
        var births = 0
        gateway.observeWindowCreations { _, _ in births += 1 }

        gateway.appLaunched(pid: ownPID)
        gateway.appLaunched(pid: otherPID)

        XCTAssertEqual(
            driver.observers.map(\.pid), [otherPID],
            "the launch path rejects the app's own pid too")
    }

    func testSelfPidCreationNotificationNeverDrawsABirth() {
        // The gateway wiring the controller sees: even a creation
        // delivered for the own pid (which no subscription can produce)
        // routes no handle to `handleWindowCreated`.
        let driver = FakeAXObserverDriver()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let gateway = makeGateway(
            observerDriver: driver,
            runningProcessIDs: { [ownPID] },
            ownProcessID: { ownPID })
        var births: [WindowHandle] = []
        gateway.observeWindowCreations { handle, _ in births.append(handle) }

        gateway.handleAXNotification(
            notification: kAXWindowCreatedNotification as String,
            token: 12345, pid: ownPID)

        XCTAssertTrue(births.isEmpty, "a self-pid creation is never a birth")
        XCTAssertTrue(
            driver.observers.isEmpty,
            "nothing subscribed the own pid, so no observer can deliver one")
    }

    func testManagedBirthNeedsAnObservedTokenOrIdentity() {
        // The rule behind focus-transparent births: only observed
        // bindings shadow a newborn. A focus-only token or element alone
        // never does, so a window adopted by a focus read still routes.
        let me = ProcessInfo.processInfo.processIdentifier
        let mine = AXUIElementCreateApplication(me)
        let mineAgain = AXUIElementCreateApplication(me)
        let other = AXUIElementCreateApplication(1)
        let myToken = UInt(CFHash(mine))
        XCTAssertTrue(
            LiveWindowGateway.isManagedBirth(
                token: myToken, element: mineAgain,
                observedTokens: [myToken], observedElements: []),
            "an observed token shadows even a reissued element")
        XCTAssertTrue(
            LiveWindowGateway.isManagedBirth(
                token: 12345, element: mineAgain,
                observedTokens: [], observedElements: [mine]),
            "identity with an observed window shadows without the token")
        XCTAssertFalse(
            LiveWindowGateway.isManagedBirth(
                token: UInt(CFHash(other)), element: other,
                observedTokens: [myToken], observedElements: [mine]),
            "a focus-only stranger routes: nothing observed matches it")
        XCTAssertFalse(
            LiveWindowGateway.isManagedBirth(
                token: myToken, element: mineAgain,
                observedTokens: [], observedElements: []),
            "a focus-only token alone never shadows")
    }

    func testChurnAdoptsStaleObservedWindowWithMatchingFrame() {
        // Terminal replaces its window element on every tab switch while
        // still reporting one window: the newborn shares the tile's
        // frame, and the held element is gone from the fresh list.
        let me = ProcessInfo.processInfo.processIdentifier
        let held = AXUIElementCreateApplication(me)
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: held, pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame)

        XCTAssertEqual(
            LiveWindowGateway.churnedHandle(
                frame: frame, listed: [stranger],
                candidates: [handle: binding]),
            handle,
            "the same window under a new identity adopts, never births")
    }

    func testChurnIgnoresObservedWindowTheAppStillLists() {
        // A Firefox tab tear-off shares the source frame mid-drag, but
        // the source window is still listed: that birth still parks for
        // the drop instead of adopting the source's handle.
        let me = ProcessInfo.processInfo.processIdentifier
        let held = AXUIElementCreateApplication(me)
        let heldAgain = AXUIElementCreateApplication(me)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: held, pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame)

        XCTAssertNil(
            LiveWindowGateway.churnedHandle(
                frame: frame, listed: [heldAgain],
                candidates: [handle: binding]),
            "a live window the app still lists never adopts")
    }

    func testChurnIgnoresADistantFrameWithoutAWindowNumber() {
        // A closed window replaced by a cascaded newcomer keeps the
        // count flat, but the frame moved: that birth still sizes. With
        // no server id to prove otherwise, the frame is all there is.
        let me = ProcessInfo.processInfo.processIdentifier
        let held = AXUIElementCreateApplication(me)
        let stranger = AXUIElementCreateApplication(1)
        let oldFrame = CGRect(x: 840, y: 0, width: 840, height: 1019)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: held, pid: me,
            frames: FakeWindowFrames(frame: oldFrame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: oldFrame)

        XCTAssertNil(
            LiveWindowGateway.churnedHandle(
                frame: CGRect(x: 10, y: 10, width: 800, height: 600),
                listed: [stranger], candidates: [handle: binding]),
            "without a server id, a frame that moved is a new window")
    }

    func testChurnNeedsALastFrame() {
        // No baseline read yet: membership is undeterminable, never an
        // adoption.
        let me = ProcessInfo.processInfo.processIdentifier
        let held = AXUIElementCreateApplication(me)
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: held, pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: nil)

        XCTAssertNil(
            LiveWindowGateway.churnedHandle(
                frame: frame, listed: [stranger],
                candidates: [handle: binding]),
            "without a baseline the match is a maybe, never an adopt")
    }

    func testChurnNeedsAHeldElement() {
        // A test binding with no AX element carries no identity to prove
        // stale: it never adopts.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: nil, pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame)

        XCTAssertNil(
            LiveWindowGateway.churnedHandle(
                frame: frame, listed: [stranger],
                candidates: [handle: binding]),
            "without a held element staleness cannot be shown")
    }

    func testChurnPicksClosestFrameBreakingTiesByHandleID() {
        // Two stale observed windows of one pid both within tolerance:
        // the adoption must be deterministic — closest frame wins, ties
        // go to the smallest handle id — never Dictionary order.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let drifted = CGRect(x: 0.9, y: 4, width: 839, height: 1015)
        let driftedBinding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: drifted), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: drifted)
        let exactBinding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 43,
            observedKey: 43, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame)
        XCTAssertEqual(
            LiveWindowGateway.churnedHandle(
                frame: frame, listed: [stranger],
                candidates: [
                    WindowHandle(id: 7): driftedBinding,
                    WindowHandle(id: 9): exactBinding,
                ]),
            WindowHandle(id: 9),
            "the closest frame wins, not the first iterated")
        XCTAssertEqual(
            LiveWindowGateway.churnedHandle(
                frame: frame, listed: [stranger],
                candidates: [
                    WindowHandle(id: 9): exactBinding,
                    WindowHandle(id: 7): exactBinding,
                ]),
            WindowHandle(id: 7),
            "exact ties break to the smallest handle id")
    }

    func testChurnAdoptsWithinTwoPoints() {
        // Rounding plus a one-point nudge (display change, Dock shift)
        // between the baseline and the newborn read is still the same
        // window: a 1.5-point drift adopts instead of quarter-sizing the
        // tile.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let drifted = CGRect(x: 1.5, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: drifted), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: drifted)

        XCTAssertEqual(
            LiveWindowGateway.churnedHandle(
                frame: frame, listed: [stranger],
                candidates: [handle: binding]),
            handle,
            "a jitter-scale drift is churn, not a birth")
    }

    func testChurnAdoptsTheSameWindowNumberAcrossAMovedFrame() {
        // Terminal replaces its window element on every tab switch, and
        // opening the first tab grows the window as the tab bar appears.
        // The frame moved, but the window server's id did not: the id is
        // the window's identity across the churn.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let slot = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let grown = CGRect(x: 0, y: 4, width: 839, height: 1061)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: slot), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: slot,
            windowNumber: 4242)

        XCTAssertEqual(
            LiveWindowGateway.churnedHandle(
                frame: grown, windowNumber: 4242, listed: [stranger],
                candidates: [handle: binding]),
            handle,
            "the same server id adopts even though the tab bar moved the frame")
    }

    func testChurnRejectsAMovedFrameWithADifferentWindowNumber() {
        // Both ids readable and different: this is a different window,
        // even at a frame the held window once had. The window server id
        // is what keeps Firefox's tear-out from stealing the source tile.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame,
            windowNumber: 4242)

        XCTAssertNil(
            LiveWindowGateway.churnedHandle(
                frame: frame, windowNumber: 9999, listed: [stranger],
                candidates: [handle: binding]),
            "a different server id is never this window")
    }

    func testChurnAdoptsATabBarFrameChangeAcrossAWindowSwap() {
        // Terminal represents each tab as its own window and shows one
        // at a time. Opening the first tab reveals a new window with a
        // new server id and grows it for the tab bar, keeping the screen
        // top-left. That is still the same terminal window to the user.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let oldFrame = CGRect(x: 0, y: 571, width: 902, height: 559)
        let tabBarFrame = CGRect(x: 0, y: 535, width: 902, height: 595)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: oldFrame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: oldFrame,
            windowNumber: 225)

        XCTAssertEqual(
            LiveWindowGateway.churnedHandle(
                frame: tabBarFrame, windowNumber: 234, listed: [stranger],
                candidates: [handle: binding]),
            handle,
            "a tab bar changing the height at the same top-left is the same window")
    }

    func testChurnRejectsATabBarFrameThatMovesItsTopEdge() {
        // A frame that moved its screen top edge is a different window,
        // not a tab bar appearing: the tab bar only changes the height.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let oldFrame = CGRect(x: 0, y: 571, width: 902, height: 559)
        let moved = CGRect(x: 0, y: 500, width: 902, height: 595)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: oldFrame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: oldFrame,
            windowNumber: 225)

        XCTAssertNil(
            LiveWindowGateway.churnedHandle(
                frame: moved, windowNumber: 234, listed: [stranger],
                candidates: [handle: binding]),
            "a moved top edge is not a tab-bar change")
    }

    func testChurnAdoptsATabGroupSwapAtTheSameFrame() {
        // Opening another Terminal tab while the tab bar is already shown
        // swaps to a fresh tab window with a new server id at the same
        // frame. The old visible window is hidden from the app's window
        // list, and both sides of the swap carry the same AXTabGroup token.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame,
            windowNumber: 4242, tabGroupToken: 77)

        XCTAssertEqual(
            LiveWindowGateway.churnedHandle(
                frame: frame, windowNumber: 9999, tabGroupToken: 77,
                listed: [stranger], candidates: [handle: binding]),
            handle,
            "the same tab group swaps to a new visible tab window at the same frame")
    }

    func testChurnRejectsATabGroupSwapWithADifferentToken() {
        // Another Terminal window can sit on the same frame, but its tab
        // group token differs: the window-server id and tab group both
        // say it is a different window, so it is a birth.
        let me = ProcessInfo.processInfo.processIdentifier
        let stranger = AXUIElementCreateApplication(1)
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame,
            windowNumber: 4242, tabGroupToken: 77)

        XCTAssertNil(
            LiveWindowGateway.churnedHandle(
                frame: frame, windowNumber: 9999, tabGroupToken: 88,
                listed: [stranger], candidates: [handle: binding]),
            "a different tab group token is never this window")
    }

    func testChurnCandidateFindsATabGroupSwapAtTheSameFrame() {
        // The direct birth path's prefilter must pay for the app-list read
        // when the tab group token matches, even though the frame did not
        // move and the server id changed.
        let me = ProcessInfo.processInfo.processIdentifier
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame,
            windowNumber: 4242, tabGroupToken: 77)

        XCTAssertTrue(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame, windowNumber: 9999, tabGroupToken: 77,
                pid: me, bindings: [handle: binding]),
            "the matching tab group token is a churn candidate at the same frame")
        XCTAssertFalse(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame, windowNumber: 9999, tabGroupToken: 88,
                pid: me, bindings: [handle: binding]),
            "a different tab group token is not a candidate")
    }

    func testChurnCandidateFindsATabBarFrameChange() {
        // The creation-notification prefilter must spend the app-list
        // read for the tab-bar shape: the server id changed with the
        // visible tab window, so geometry is the only signal left.
        let me = ProcessInfo.processInfo.processIdentifier
        let oldFrame = CGRect(x: 0, y: 571, width: 902, height: 559)
        let tabBarFrame = CGRect(x: 0, y: 535, width: 902, height: 595)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: oldFrame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: oldFrame,
            windowNumber: 225)

        XCTAssertTrue(
            LiveWindowGateway.hasChurnCandidate(
                frame: tabBarFrame, windowNumber: 234, pid: me,
                bindings: [handle: binding]),
            "a tab-bar change is a churn candidate despite the new server id")
    }

    func testChurnCandidateByWindowNumberNeedsNoCloseFrame() {
        // The direct birth path's cheap pre-filter must recognize the
        // same window by id even when the frame moved: Terminal grows the
        // window in the same gesture that replaces the element.
        let me = ProcessInfo.processInfo.processIdentifier
        let slot = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let grown = CGRect(x: 0, y: 4, width: 839, height: 1061)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: slot), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: slot,
            windowNumber: 4242)

        XCTAssertTrue(
            LiveWindowGateway.hasChurnCandidate(
                frame: grown, windowNumber: 4242, pid: me,
                bindings: [handle: binding]),
            "a matching server id is a churn candidate without a close frame")
        XCTAssertFalse(
            LiveWindowGateway.hasChurnCandidate(
                frame: grown, windowNumber: 9999, pid: me,
                bindings: [handle: binding]),
            "a different server id is not a candidate")
    }

    func testFocusReadAdoptsAChurnedElementByWindowNumber() {
        // A focus read is the cheap moment a tab switch is resolved. The
        // fresh element's frame has grown, so the geometry fallback would
        // issue a new handle; the cached server id keeps the tiled one.
        let driver = FakeAXObserverDriver()
        let me = ProcessInfo.processInfo.processIdentifier
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let gateway = makeGateway(
            observerDriver: driver,
            windowNumberReader: { _ in 4242 })
        let handle = gateway.registerTestWindow(
            pid: me, token: 7001, frames: FakeWindowFrames(frame: frame))
        var changes = 0
        gateway.observe(handle, onChange: { changes += 1 }, onDestroyed: {})
        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frame))
        let fresh = AXUIElementCreateApplication(me + 1)
        gateway.setTestFocusedAXWindow { (fresh, me) }

        let focused = gateway.focusedWindow()

        XCTAssertEqual(
            focused, handle,
            "the server id keeps the identity the frame fallback would fork")
        XCTAssertEqual(
            changes, 1,
            "the churned element reports its first frame through the change path")
    }

    func testFocusReadBackfillsAWindowNumberTheFirstAdoptionMissed() {
        // A newborn element can be adopted before the window server names
        // its id. The churn match must read the held element's id then,
        // or a later element churn has nothing to compare against.
        let driver = FakeAXObserverDriver()
        let me = ProcessInfo.processInfo.processIdentifier
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let held = AXUIElementCreateApplication(me)
        var number: CGWindowID?
        let gateway = makeGateway(
            observerDriver: driver,
            windowNumberReader: { _ in number })
        let handle = gateway.registerTestWindow(
            pid: me, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: held)
        var changes = 0
        gateway.observe(handle, onChange: { changes += 1 }, onDestroyed: {})
        // The first adoption's read raced the id: nothing cached.
        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: held)
        // The id answers by the next focus read.
        number = 4242
        let fresh = AXUIElementCreateApplication(me + 1)
        gateway.setTestFocusedAXWindow { (fresh, me) }

        let focused = gateway.focusedWindow()

        XCTAssertEqual(focused, handle, "the backfilled id keeps the handle")
        XCTAssertEqual(
            changes, 1,
            "the churned element still reports its first frame once")
    }

    func testFocusReadAdoptsATabGroupSwapAtTheSameFrame() {
        // Opening a tab while the tab bar is already shown swaps the
        // visible Terminal window at the same frame: a new server id, but
        // the same AXTabGroup token. The focus read must keep the handle.
        let driver = FakeAXObserverDriver()
        let me = ProcessInfo.processInfo.processIdentifier
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let held = AXUIElementCreateApplication(me)
        let fresh = AXUIElementCreateApplication(me + 1)
        let gateway = makeGateway(
            observerDriver: driver,
            windowList: { _ in [fresh] },
            windowNumberReader: { element in
                guard let element else { return nil }
                return CFEqual(element, held) ? 4242 : 9999
            },
            elementFrameReader: { element in
                guard let element else { return nil }
                return CFEqual(element, held) || CFEqual(element, fresh)
                    ? frame : nil
            },
            tabGroupTokenReader: { element in
                guard let element else { return nil }
                return CFEqual(element, held) || CFEqual(element, fresh)
                    ? 77 : nil
            },
            processBundleIdentifier: { _ in "com.apple.Terminal" })
        let handle = gateway.registerTestWindow(
            pid: me, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: held)
        var changes = 0
        var destroys = 0
        gateway.observe(
            handle, onChange: { changes += 1 },
            onDestroyed: { destroys += 1 })
        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: held)
        gateway.setTestFocusedAXWindow { (fresh, me) }

        let focused = gateway.focusedWindow()

        XCTAssertEqual(
            focused, handle,
            "the shared tab group token keeps the handle across the tab swap")
        XCTAssertEqual(
            changes, 1,
            "the swapped-in tab window reports its first frame through the change path")
        XCTAssertEqual(destroys, 0, "a focus read is never a destroy")
    }

    // MARK: Churn pre-filter (the direct birth path's one ambiguity)

    func testChurnCandidateIsACloseFrameOfTheSameObservedPid() {
        // The direct birth path consults the app's fresh window list only
        // for a shape that could be a churned identity: a held observed
        // window of the same pid whose last-read frame is within the churn
        // tolerance (or whose server id matches). Everything else is a
        // genuine newborn.
        let me = ProcessInfo.processInfo.processIdentifier
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)
        let binding = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame)
        let bindings = [handle: binding]

        XCTAssertTrue(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame, pid: me, bindings: bindings),
            "a same-app window at the newborn's exact frame may be churn")
        XCTAssertTrue(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame.offsetBy(dx: 1.5, dy: -1), pid: me,
                bindings: bindings),
            "jitter inside the churn tolerance is still a candidate")
        XCTAssertFalse(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame.offsetBy(dx: 20, dy: 0), pid: me,
                bindings: bindings),
            "without a server id, a frame the window moved to is not a candidate")
        XCTAssertFalse(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame, pid: me + 1, bindings: bindings),
            "another app's window never candidates")
    }

    func testChurnCandidateNeedsAnObservedHeldFrame() {        // Focus-only bindings never shadow a birth, and a candidate with no
        // held element or no last-read frame cannot be the churned
        // identity, so none of them buys the list read.
        let me = ProcessInfo.processInfo.processIdentifier
        let frame = CGRect(x: 0, y: 4, width: 839, height: 1015)
        let handle = WindowHandle(id: 7)

        let focusOnly = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: nil, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame)
        XCTAssertFalse(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame, pid: me, bindings: [handle: focusOnly]),
            "a focus-only binding is not a churn candidate")

        let noBaseline = LiveWindowGateway.WindowBinding(
            element: AXUIElementCreateApplication(me), pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: nil)
        XCTAssertFalse(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame, pid: me, bindings: [handle: noBaseline]),
            "without a last-read frame there is no candidate")

        let noElement = LiveWindowGateway.WindowBinding(
            element: nil, pid: me,
            frames: FakeWindowFrames(frame: frame), token: 42,
            observedKey: 42, changeHandler: nil,
            destructionHandler: nil, lastFrame: frame)
        XCTAssertFalse(
            LiveWindowGateway.hasChurnCandidate(
                frame: frame, pid: me, bindings: [handle: noElement]),
            "without a held element there is no identity to churn from")
    }

    // MARK: Direct birth route

    func testBirthRouteReportsAnAlreadyBoundElement() {
        // A focus read adopted the window before its creation notice, or an
        // earlier delivery won: the existing handle is reported, whatever
        // the frame says, and the controller's duplicate guard drops it.
        let existing = WindowHandle(id: 9)
        let frame = CGRect(x: 10, y: 10, width: 800, height: 600)

        XCTAssertEqual(
            LiveWindowGateway.birthRoute(
                frame: frame, existing: existing, managed: true, seen: false,
                churnCandidate: true),
            .existing(existing),
            "an already-bound element reports its handle before any other rule")
        XCTAssertEqual(
            LiveWindowGateway.birthRoute(
                frame: nil, existing: existing, managed: false, seen: false,
                churnCandidate: false),
            .existing(existing),
            "an unreadable frame cannot demote an already-bound element")
    }

    func testBirthRouteNeverBirthsAnObservedOrSeenWindow() {
        let frame = CGRect(x: 10, y: 10, width: 800, height: 600)

        XCTAssertEqual(
            LiveWindowGateway.birthRoute(
                frame: frame, existing: nil, managed: true, seen: false,
                churnCandidate: false),
            .alreadyKnown,
            "an observed token or identity is not a birth")
        XCTAssertEqual(
            LiveWindowGateway.birthRoute(
                frame: frame, existing: nil, managed: false, seen: true,
                churnCandidate: false),
            .alreadyKnown,
            "a token already seen is not a birth")
    }

    func testBirthRouteFallsBackOnlyForUnreadableOrChurnedDeliveries() {
        let frame = CGRect(x: 10, y: 10, width: 800, height: 600)

        XCTAssertEqual(
            LiveWindowGateway.birthRoute(
                frame: nil, existing: nil, managed: false, seen: false,
                churnCandidate: false),
            .unreadable,
            "an unreadable frame drops to the list diff, never to a report")
        XCTAssertEqual(
            LiveWindowGateway.birthRoute(
                frame: frame, existing: nil, managed: false, seen: false,
                churnCandidate: true),
            .confirmChurn,
            "a possible churned identity is confirmed before any report")
    }

    func testBirthRouteReportsEveryOtherNewborn() {
        XCTAssertEqual(
            LiveWindowGateway.birthRoute(
                frame: CGRect(x: 10, y: 10, width: 800, height: 600),
                existing: nil, managed: false, seen: false,
                churnCandidate: false),
            .birth,
            "a genuine newborn is reported at once")
    }

    func testDeliveredDestroyedNotificationCallsTheDestroyHandler() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let a = gateway.registerTestWindow(
            pid: 100, token: 42, frames: FakeWindowFrames(frame: nil))
        var changes = 0
        var destroys = 0
        gateway.observe(
            a, onChange: { changes += 1 }, onDestroyed: { destroys += 1 })

        driver.deliver(kAXUIElementDestroyedNotification as String, token: 42)

        XCTAssertEqual(destroys, 1)
        XCTAssertEqual(changes, 0, "destroy is not a change: never read the frame")
    }

    func testAdoptionRetargetsRoutingAndFrames() {
        // A fresh AXUIElement reference for the same window has a new
        // CFHash. Adoption must move the observation key with it, or the
        // window's notifications fall through for the rest of the session.
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let oldFrames = FakeWindowFrames(
            frame: CGRect(x: 10, y: 20, width: 200, height: 100))
        let newFrames = FakeWindowFrames(
            frame: CGRect(x: 30, y: 40, width: 300, height: 150))
        let a = gateway.registerTestWindow(pid: 100, token: 42, frames: oldFrames)
        var changes = 0
        gateway.observe(a, onChange: { changes += 1 }, onDestroyed: {})

        gateway.adoptTestWindow(a, token: 99, frames: newFrames)

        XCTAssertEqual(
            changes, 1,
            "the churned identity reports one frame read, so a resize that "
                + "the old element could not deliver still reaches the tracker")
        driver.deliver(kAXWindowResizedNotification as String, token: 42)
        XCTAssertEqual(changes, 1, "the stale token no longer routes")
        driver.deliver(kAXWindowResizedNotification as String, token: 99)
        XCTAssertEqual(changes, 2, "the adopted token routes")
        XCTAssertEqual(gateway.frame(of: a), newFrames.frame())
        XCTAssertEqual(
            driver.observers.first?.notifications.count, 6,
            "the adopted identity re-registers on the shared observer")
    }

    func testReleaseDropsTheFrameAndHandlersAndPrunesTheLastObserver() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let frame = CGRect(x: 10, y: 20, width: 200, height: 100)
        let a = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: frame))
        let b = gateway.registerTestWindow(
            pid: 100, token: 2, frames: FakeWindowFrames(frame: frame))
        var changes = 0
        gateway.observe(a, onChange: { changes += 1 }, onDestroyed: {})
        gateway.observe(b, onChange: { changes += 1 }, onDestroyed: {})

        gateway.release(a)

        XCTAssertNil(gateway.frame(of: a), "release drops the frame access")
        driver.deliver(kAXWindowResizedNotification as String, token: 1)
        XCTAssertEqual(changes, 0, "release drops the change handler")
        XCTAssertTrue(
            driver.removedRunLoopSources.isEmpty,
            "the shared observer stays while another window uses it")

        gateway.release(b)

        XCTAssertNil(gateway.frame(of: b))
        driver.deliver(kAXWindowResizedNotification as String, token: 2)
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(
            driver.removedRunLoopSources.count, 1,
            "the pid's last handle prunes the observer and its runloop source")
    }

    func testReleaseUnregistersTheWindowsNotificationsWhileCreationsKeepTheObserver() {
        // A birth subscription keeps the pid's observer alive past its
        // last record. The released window's three notifications must not
        // stay registered on it: the observer would retain every closed
        // window's AXUIElement for the process lifetime.
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let element = AXUIElementCreateApplication(100)
        let token = UInt(CFHash(element))
        let handle = gateway.registerTestWindow(
            pid: 100, token: token, frames: FakeWindowFrames(frame: nil),
            element: element)
        gateway.observe(handle, onChange: {}, onDestroyed: {})
        gateway.observeWindowCreations { _, _ in }

        gateway.release(handle)

        let removals = driver.observers.first?.removedNotifications ?? []
        XCTAssertEqual(removals.count, 3, "the released element is unregistered")
        XCTAssertEqual(
            Set(removals.map(\.token)), [token],
            "every removal names the element the window was observed on")
        XCTAssertTrue(
            driver.removedRunLoopSources.isEmpty,
            "the creation subscription keeps the shared observer alive")
    }

    func testReleaseForgetsTheObservationKeySoTheWindowCanRegisterAgain() {
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let a = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        let b = gateway.registerTestWindow(
            pid: 100, token: 2, frames: FakeWindowFrames(frame: nil))
        gateway.observe(a, onChange: {}, onDestroyed: {})
        gateway.observe(b, onChange: {}, onDestroyed: {})
        XCTAssertEqual(driver.observers.first?.notifications.count, 6)

        gateway.release(a)
        let c = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))
        var changes = 0
        gateway.observe(c, onChange: { changes += 1 }, onDestroyed: {})

        XCTAssertEqual(
            driver.observers.first?.notifications.count, 9,
            "the released element's key registered again on the shared observer")
        XCTAssertEqual(driver.observers.count, 1)
        driver.deliver(kAXWindowResizedNotification as String, token: 1)
        XCTAssertEqual(changes, 1)
    }

    func testReleaseDropsAnUnobservedBindingInOneRemoval() {
        // A scripted window can be registered and released without ever
        // being observed. Release must remove the whole binding, not
        // early-return for the missing observation key.
        let gateway = makeGateway()
        let frame = CGRect(x: 10, y: 20, width: 200, height: 100)
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: frame))
        XCTAssertEqual(gateway.frame(of: handle), frame)

        gateway.release(handle)

        XCTAssertNil(gateway.frame(of: handle), "the binding is gone")
        XCTAssertEqual(gateway.liveness(of: handle), .dead, "no element is left to probe")
    }

    func testAdoptingAScriptedWindowKeepsItsMissingElementExplicit() {
        // The test seam's handle has a frame source but no AX element;
        // adoption rewrites the token and frames without inventing an
        // element, so liveness still reports the honest .dead.
        let gateway = makeGateway()
        let updated = FakeWindowFrames(
            frame: CGRect(x: 30, y: 40, width: 300, height: 150))
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: FakeWindowFrames(frame: nil))

        gateway.adoptTestWindow(handle, token: 2, frames: updated)

        XCTAssertEqual(gateway.frame(of: handle), updated.frame())
        XCTAssertEqual(gateway.liveness(of: handle), .dead)
    }

    func testAppTerminationDropsBindingsOpenedOnlyForFocusReads() {
        // A window the controller merely asked about (menu build, glyph)
        // has no record for the death pass to release; its binding must
        // not outlive the app.
        let gateway = makeGateway()
        let frames = FakeWindowFrames(
            frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        let handle = gateway.registerTestWindow(pid: 4242, token: 1, frames: frames)
        XCTAssertNotNil(gateway.frame(of: handle))

        gateway.appTerminated(pid: 4242)

        XCTAssertNil(
            gateway.frame(of: handle),
            "a focus-only binding does not outlive its app")
    }

    // MARK: Binding lifetime

    func testFocusReadReleasesAFocusOnlyBindingForAClosedWindow() {
        // A window that merely held focus, then closed while its app kept
        // running: the next focus read in that app proves it absent from
        // the app's window list and releases it, so `handle(for:)`'s
        // linear scan stays bounded by live windows instead of growing
        // with every window ever focused.
        let closed = AXUIElementCreateApplication(999_990)
        let live = AXUIElementCreateApplication(999_991)
        var clock = Date(timeIntervalSince1970: 0)
        let gateway = makeGateway(
            now: { clock },
            windowList: { _ in [live] })
        let frame = CGRect(x: 10, y: 20, width: 200, height: 100)
        let closedHandle = gateway.registerTestWindow(
            pid: 4242, token: 1, frames: FakeWindowFrames(frame: frame),
            element: closed)
        XCTAssertEqual(gateway.frame(of: closedHandle), frame)

        gateway.setTestFocusedAXWindow { (live, 4242) }
        clock = clock.addingTimeInterval(0.1)
        let focused = gateway.focusedWindow()

        XCTAssertNotNil(focused)
        XCTAssertNotEqual(focused, closedHandle)
        XCTAssertNil(
            gateway.frame(of: closedHandle),
            "the closed window's focus-only binding is released on the next focus read")
    }

    func testAppTerminationDropsAnObservedBindingForAnUntiledWindow() {
        // A window that was tiled, then untiled, keeps its observation
        // binding but has no record: when its app quits, the controller's
        // death pass has nothing to release, so `appTerminated` itself
        // must drop the whole pid table and its token index.
        let driver = FakeAXObserverDriver()
        let gateway = makeGateway(observerDriver: driver)
        let frame = CGRect(x: 0, y: 0, width: 300, height: 200)
        let handle = gateway.registerTestWindow(
            pid: 4242, token: 7, frames: FakeWindowFrames(frame: frame))
        var changes = 0
        gateway.observe(handle, onChange: { changes += 1 }, onDestroyed: {})

        gateway.appTerminated(pid: 4242)

        XCTAssertNil(gateway.frame(of: handle), "the quit app's binding is gone")
        driver.deliver(kAXWindowResizedNotification as String, token: 7)
        XCTAssertEqual(changes, 0, "the quit app's stale token no longer routes")
        XCTAssertEqual(
            driver.removedRunLoopSources.count, 1,
            "the quit prunes the pid's observer once")

        gateway.appTerminated(pid: 4242)
        XCTAssertEqual(
            driver.removedRunLoopSources.count, 1,
            "a repeated termination report never prunes the same pid twice")
    }

    // MARK: Frame reads and the write pair

    /// The reported bug: a tiled window landed a full window-height below
    /// its slot, so the bottom row sat off the screen with only its title
    /// bar showing. The position write must use the AppKit top-left point,
    /// the counterpart of AX's top-left position, not the frame's
    /// bottom-left origin.
    func testSetFrameLandsTheExactRequestedFrame() {
        let gateway = makeGateway()
        let frames = FakeWindowFrames(
            frame: CGRect(x: 10, y: 20, width: 200, height: 100))
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: frames)
        let target = CGRect(x: 0, y: 0, width: 720, height: 437)

        XCTAssertTrue(gateway.setFrame(handle, to: target))
        XCTAssertEqual(
            frames.frame(), target,
            "the window must land exactly in its slot, not a height lower")
    }

    func testPartialWriteRestoresTheTopLeftWhenTheSizeIsRefused() {
        let gateway = makeGateway()
        let original = CGRect(x: 10, y: 20, width: 200, height: 100)
        let frames = FakeWindowFrames(frame: original)
        frames.sizeResults = [.failure]
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: frames)
        let target = CGRect(x: 50, y: 60, width: 300, height: 200)

        XCTAssertFalse(
            gateway.setFrame(handle, to: target),
            "a refused size means the placement did not land")

        XCTAssertEqual(
            frames.topLeftWrites,
            [
                CGPoint(x: target.minX, y: target.maxY),
                CGPoint(x: original.minX, y: original.maxY),
            ],
            "the landed position is rolled back after the refusal")
        XCTAssertEqual(
            frames.sizeWrites, [target.size],
            "a permanent refusal is not retried")
        XCTAssertEqual(
            frames.frame(), original,
            "the app's window is left at its old frame, not half-moved")
    }

    func testRefusedPositionNeverWritesTheSize() {
        // The mirror of the size-refusal case: sizing at the old origin
        // would half-apply the pair, leaving the window the wrong shape in
        // a place the state no longer believes in.
        let gateway = makeGateway()
        let original = CGRect(x: 10, y: 20, width: 200, height: 100)
        let frames = FakeWindowFrames(frame: original)
        frames.topLeftResults = [.failure]
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: frames)

        XCTAssertFalse(
            gateway.setFrame(
                handle, to: CGRect(x: 50, y: 60, width: 300, height: 200)),
            "a refused position means the placement did not land")

        XCTAssertEqual(
            frames.sizeWrites, [],
            "a refused position must not resize the window in place")
        XCTAssertEqual(frames.frame(), original, "the window is left alone")
    }

    func testTransientSizeFailureRetriesTheWholePairThroughTheAdapter() {
        var slept: [TimeInterval] = []
        let gateway = makeGateway(writeRetrySleep: { slept.append($0) })
        let frames = FakeWindowFrames(
            frame: CGRect(x: 10, y: 20, width: 200, height: 100))
        frames.sizeResults = [.cannotComplete]
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: frames)
        let target = CGRect(x: 50, y: 60, width: 300, height: 200)

        XCTAssertTrue(gateway.setFrame(handle, to: target))

        XCTAssertEqual(
            frames.topLeftWrites,
            [
                CGPoint(x: target.minX, y: target.maxY),
                CGPoint(x: target.minX, y: target.maxY),
            ],
            "the pair retries as a unit after a busy app")
        XCTAssertEqual(frames.sizeWrites, [target.size, target.size])
        XCTAssertEqual(slept, [0.1], "the adapter uses the AXWrite backoff")
        XCTAssertEqual(frames.frame(), target)
    }

    func testSilentIgnoreReportsSuccessButLeavesTheFrame() {
        let gateway = makeGateway()
        let original = CGRect(x: 10, y: 20, width: 200, height: 100)
        let frames = FakeWindowFrames(frame: original)
        frames.ignoresWrites = true
        let handle = gateway.registerTestWindow(
            pid: 100, token: 1, frames: frames)

        XCTAssertTrue(
            gateway.setFrame(
                handle, to: CGRect(x: 50, y: 60, width: 300, height: 200)),
            "the app claimed success, so the adapter reports success")
        XCTAssertEqual(
            gateway.frame(of: handle), original,
            "the live frame is still the old one: the caller sees the truth on its next read")
    }

    // MARK: Title-bar double-click

    /// The gesture consumes the second click and delivers the window after
    /// the tap callback returns: the expand writes frames on the main queue.
    func testTitleBarDoubleClickConsumesTheSecondClickAndDeliversTheWindow() {
        let gateway = makeGateway()
        let handle = WindowHandle(id: 41)
        let point = CGPoint(x: 10, y: 20)
        gateway.setTestTitleBarWindow { $0 == point ? handle : nil }
        let delivered = expectation(description: "expand delivered")
        var windows: [WindowHandle] = []
        gateway.observeTitleBarDoubleClicks {
            windows.append($0)
            delivered.fulfill()
        }

        XCTAssertTrue(
            gateway.handleTitleBarMouseEvent(.down(clickCount: 2, point: point)),
            "a second click on a title bar is Tiled's and never reaches the app")
        XCTAssertEqual(windows, [], "the expand runs after the tap returns")
        wait(for: [delivered], timeout: 1)
        XCTAssertEqual(windows, [handle])
    }

    /// The consumed down takes its paired up with it: the app must never
    /// receive an unmatched release.
    func testTheConsumedDownPairsWithAConsumedUp() {
        let gateway = makeGateway()
        gateway.setTestTitleBarWindow { _ in WindowHandle(id: 7) }
        gateway.observeTitleBarDoubleClicks { _ in }

        XCTAssertTrue(gateway.handleTitleBarMouseEvent(.down(clickCount: 2, point: .zero)))
        XCTAssertTrue(gateway.handleTitleBarMouseEvent(.up), "the release is consumed too")
        XCTAssertFalse(gateway.handleTitleBarMouseEvent(.up), "an unrelated release passes")
    }

    /// Single clicks and the odd counts inside a multi-click run belong to
    /// the app: only a completed double-click is the gesture.
    func testSingleClicksAndOddCountsReachTheApp() {
        let gateway = makeGateway()
        gateway.setTestTitleBarWindow { _ in WindowHandle(id: 1) }
        var windows: [WindowHandle] = []
        gateway.observeTitleBarDoubleClicks { windows.append($0) }

        XCTAssertFalse(gateway.handleTitleBarMouseEvent(.down(clickCount: 1, point: .zero)))
        XCTAssertFalse(gateway.handleTitleBarMouseEvent(.down(clickCount: 3, point: .zero)))
        XCTAssertTrue(windows.isEmpty)
    }

    /// Two quick double-clicks make the second pair click counts 3 and 4:
    /// the completed (even) click is the gesture both times.
    func testASecondQuickDoubleClickIsTheGestureAgain() {
        let gateway = makeGateway()
        gateway.setTestTitleBarWindow { _ in WindowHandle(id: 9) }
        let delivered = expectation(description: "both toggles delivered")
        delivered.expectedFulfillmentCount = 2
        var windows: [WindowHandle] = []
        gateway.observeTitleBarDoubleClicks {
            windows.append($0)
            delivered.fulfill()
        }

        XCTAssertTrue(gateway.handleTitleBarMouseEvent(.down(clickCount: 2, point: .zero)))
        XCTAssertTrue(gateway.handleTitleBarMouseEvent(.down(clickCount: 4, point: .zero)))
        wait(for: [delivered], timeout: 1)
        XCTAssertEqual(windows.count, 2, "each completed double-click toggles once")
    }

    /// A double-click whose point is content (or empty space) is not a
    /// title-bar hit, so the app keeps its own behavior.
    func testAContentDoubleClickReachesTheApp() {
        let gateway = makeGateway()
        gateway.setTestTitleBarWindow { _ in nil }
        var windows: [WindowHandle] = []
        gateway.observeTitleBarDoubleClicks { windows.append($0) }

        XCTAssertFalse(gateway.handleTitleBarMouseEvent(.down(clickCount: 2, point: .zero)))
        XCTAssertTrue(windows.isEmpty)
    }

    /// The role predicates name the answers a title bar can give: the
    /// window's own background, a unified toolbar's background, and the
    /// The window role names the title bar's own background: the hit
    /// element itself is the window, so no parent walk is needed. Every
    /// other role resolves through its enclosing window; the strip decides.
    func testTheTitleBarRolePredicateNamesTheWindowBackground() {
        XCTAssertTrue(LiveWindowGateway.isTitleBarRole("AXWindow" as CFString))
        XCTAssertFalse(LiveWindowGateway.isTitleBarRole("AXToolbar" as CFString))
        XCTAssertFalse(LiveWindowGateway.isTitleBarRole("AXRadioButton" as CFString))
        XCTAssertFalse(LiveWindowGateway.isTitleBarRole("AXScrollArea" as CFString))
        XCTAssertFalse(LiveWindowGateway.isTitleBarRole(nil))
    }

    // MARK: Title-bar strip

    /// The strip gate's worked example, with values taken outside the code
    /// under test: a window whose AX frame is (x: 100, y: 200, w: 800,
    /// h: 600). An AX frame is top-left-origin global (screen) coordinates —
    /// the same space as the Quartz event point — so the window's top edge
    /// is y 200 and its title-bar strip is y 200…228, the standard title-bar
    /// height.
    private static let stripFrame = CGRect(
        x: 100, y: 200, width: 800, height: 600)

    private func stripContains(_ point: CGPoint) -> Bool {
        LiveWindowGateway.pointIsInTitleBarStrip(point, of: Self.stripFrame)
    }

    /// A role answer must agree with geometry before it counts as a title
    /// bar: the point lies in the window's top strip. A point below the
    /// strip — the shape of an unwarmed accessibility tree answering the
    /// window role for any point in the window (Firefox over its content) —
    /// is content, not a title bar.
    func testTheStripAcceptsTheTitleBarAndRejectsPointsBelowIt() {
        XCTAssertTrue(stripContains(CGPoint(x: 500, y: 210)), "inside the strip")
        XCTAssertTrue(stripContains(CGPoint(x: 100, y: 200)), "the top-left corner")
        XCTAssertTrue(stripContains(CGPoint(x: 900, y: 228)), "the strip's last row")
        XCTAssertFalse(
            stripContains(CGPoint(x: 500, y: 500)),
            "the window's middle is content, however the app answers the hit test")
        XCTAssertFalse(stripContains(CGPoint(x: 500, y: 229)), "below the strip")
        XCTAssertFalse(
            stripContains(CGPoint(x: 500, y: 199)), "above the window's top edge")
    }

    /// The strip is bounded by the window horizontally too: a point in the
    /// strip's rows but outside the window's x range is not a title bar.
    func testTheStripRejectsPointsOutsideTheWindowHorizontally() {
        XCTAssertFalse(stripContains(CGPoint(x: 99, y: 210)))
        XCTAssertFalse(stripContains(CGPoint(x: 901, y: 210)))
    }

    /// The strip hangs from the window's own top edge, not from the screen
    /// top: a window lower on its display keeps its title bar. Re-flipping
    /// an AX frame that is already top-left-origin (measuring the strip from
    /// the screen top) is the exact regression this pins.
    func testTheStripFollowsTheWindowTopEdgeNotTheScreenTop() {
        let lowerFrame = CGRect(x: 100, y: 100, width: 800, height: 600)
        XCTAssertTrue(
            LiveWindowGateway.pointIsInTitleBarStrip(
                CGPoint(x: 500, y: 110), of: lowerFrame),
            "the window's top strip")
        XCTAssertFalse(
            LiveWindowGateway.pointIsInTitleBarStrip(
                CGPoint(x: 500, y: 310), of: lowerFrame),
            "a point the re-flip bug placed at the window top")
    }

    /// The reported shape: a tiled (or zoomed) window hangs from the visible
    /// frame below the menu bar, so its AX top edge is not 0. Its title-bar
    /// strip must still be found at the window's top — the exact case the
    /// re-flipped frame lost, handing the double-click back to macOS.
    func testTheStripFindsAWindowThatSitsBelowTheMenuBar() {
        let tiledFrame = CGRect(x: 0, y: 31, width: 840, height: 1019)
        XCTAssertTrue(
            LiveWindowGateway.pointIsInTitleBarStrip(
                CGPoint(x: 400, y: 31), of: tiledFrame),
            "the strip's first row, at the window's top edge")
        XCTAssertTrue(
            LiveWindowGateway.pointIsInTitleBarStrip(
                CGPoint(x: 400, y: 55), of: tiledFrame),
            "well inside the strip")
        XCTAssertFalse(
            LiveWindowGateway.pointIsInTitleBarStrip(
                CGPoint(x: 400, y: 60), of: tiledFrame),
            "below the strip")
        XCTAssertFalse(
            LiveWindowGateway.pointIsInTitleBarStrip(
                CGPoint(x: 400, y: 300), of: tiledFrame),
            "the tiled window's content")
    }

    /// The strip height is the standard macOS title-bar height (28pt —
    /// measured live: TextEdit answers the window role for the top 30pt and
    /// a content role from 35pt). Pinning it keeps a future edit from
    /// silently widening the swallow zone onto toolbar controls.
    func testTheTitleBarStripIsTheStandardTitleBarHeight() {
        XCTAssertEqual(LiveWindowGateway.titleBarStripHeight, 28)
    }

    /// The full hit verdict requires a live pid that is not Tiled's and a
    /// frame whose strip contains the point, together — whatever role the
    /// hit test named. This is the decision the AX shell feeds: the whole
    /// strip answers (a Firefox tab answers `AXRadioButton` for the same
    /// point that answers `AXWindow` on the next run), while a point below
    /// the strip — the shape of an unwarmed accessibility tree answering
    /// any point (Firefox over its content) — is content, and a frame the
    /// app will not answer fails closed.
    func testTheHitVerdictRequiresPidAndStripTogetherWhateverTheRole() {
        let stripPoint = CGPoint(x: 500, y: 210)
        func hit(_ frame: CGRect?, _ point: CGPoint,
                 pid: pid_t = 4021, ownProcessID: pid_t = 0) -> Bool {
            LiveWindowGateway.isTitleBarHit(
                axFrame: frame, point: point, pid: pid,
                ownProcessID: ownProcessID)
        }

        XCTAssertTrue(
            hit(Self.stripFrame, stripPoint),
            "pid and strip agree: the gesture answers, whatever the role")
        XCTAssertFalse(
            hit(Self.stripFrame, CGPoint(x: 500, y: 500)),
            "below the strip is content, however the app answers the hit test")
        XCTAssertFalse(
            hit(nil, stripPoint),
            "a frame the app will not answer fails closed")
        XCTAssertFalse(
            hit(Self.stripFrame, stripPoint, pid: 0),
            "a pid the window server did not name is no window at all")
        XCTAssertFalse(
            hit(Self.stripFrame, stripPoint, pid: 77, ownProcessID: 77),
            "Tiled never expands itself")
    }

    // MARK: Title-bar timing

    /// The timing window is two tenths of a second: only a crisp
    /// double-click expands, so two deliberate single clicks never do.
    func testTheTitleBarTimingWindowIsTwoTenthsOfASecond() {
        XCTAssertEqual(LiveWindowGateway.titleBarDoubleClickMaxInterval, 0.2)
    }

    /// A completing click that follows its opener within the window is the
    /// gesture: the odd down starts the window, the even down inside it
    /// consumes the click and delivers the window after the tap returns.
    func testACrispDoubleClickStillExpands() {
        let gateway = makeGateway()
        let handle = WindowHandle(id: 41)
        let point = CGPoint(x: 10, y: 20)
        gateway.setTestTitleBarWindow { $0 == point ? handle : nil }
        let delivered = expectation(description: "expand delivered")
        var windows: [WindowHandle] = []
        gateway.observeTitleBarDoubleClicks {
            windows.append($0)
            delivered.fulfill()
        }

        XCTAssertFalse(
            gateway.handleTitleBarMouseEvent(.down(clickCount: 1, point: point, time: 100.0)),
            "the opening click is the app's")
        XCTAssertTrue(
            gateway.handleTitleBarMouseEvent(.down(clickCount: 2, point: point, time: 100.15)),
            "the completing click inside the window is Tiled's")
        wait(for: [delivered], timeout: 1)
        XCTAssertEqual(windows, [handle])
    }

    /// A completing click past the window stays with the app: it consumes
    /// nothing and arms no paired release, so the release passes through
    /// too. A slow second click is two single clicks, not a double-click.
    func testASlowSecondClickStaysWithTheApp() {
        let gateway = makeGateway()
        gateway.setTestTitleBarWindow { _ in WindowHandle(id: 7) }
        var windows: [WindowHandle] = []
        gateway.observeTitleBarDoubleClicks { windows.append($0) }

        XCTAssertFalse(
            gateway.handleTitleBarMouseEvent(.down(clickCount: 1, point: .zero, time: 50.0)))
        XCTAssertFalse(
            gateway.handleTitleBarMouseEvent(.down(clickCount: 2, point: .zero, time: 50.5)),
            "half a second later is not a double-click")
        XCTAssertTrue(windows.isEmpty)
        XCTAssertFalse(
            gateway.handleTitleBarMouseEvent(.up),
            "nothing was swallowed, so the release passes too")
    }

    // MARK: Window-server death corroboration

    /// The close path's fast confirmation reads the window server's own
    /// window list, which needs the window's server id. That id is read
    /// once, at adoption: at death time the element that answers it is
    /// already gone.
    func testWindowServerListingAnswersFromTheNumberCachedAtAdoption() {
        var listed: Set<CGWindowID>? = [4242]
        let gateway = makeGateway(
            windowNumberReader: { _ in 4242 },
            windowServerNumbers: { listed })
        let frames = CGRect(x: 10, y: 20, width: 200, height: 100)
        let handle = gateway.registerTestWindow(
            pid: 100, token: 7001, frames: FakeWindowFrames(frame: frames))

        XCTAssertNil(
            gateway.windowServerListing(of: handle),
            "a handle whose number was never read has no window-server identity")

        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frames))
        XCTAssertEqual(
            gateway.windowServerListing(of: handle), true,
            "the cached number is in the server's list")

        listed = [9999]
        XCTAssertEqual(
            gateway.windowServerListing(of: handle), false,
            "a list without the cached number is an absence")

        listed = nil
        XCTAssertNil(
            gateway.windowServerListing(of: handle),
            "a listing read that failed is no answer, never an absence")
    }

    /// An app that will not name the window's server id gets no fast
    /// confirmation: the handle keeps no identity to ask about.
    func testWindowServerListingIsUnknownWithoutAWindowNumber() {
        let gateway = makeGateway(
            windowNumberReader: { _ in nil }, windowServerNumbers: { [4242] })
        let frames = CGRect(x: 10, y: 20, width: 200, height: 100)
        let handle = gateway.registerTestWindow(
            pid: 100, token: 7001, frames: FakeWindowFrames(frame: frames))

        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frames))

        XCTAssertNil(gateway.windowServerListing(of: handle))
    }

    /// A churned element re-adopts the same window, so an unreadable
    /// number on the fresh element must keep the id the first adoption
    /// read: the window itself outlives its element.
    func testAChurnedAdoptionKeepsTheCachedNumberWhenTheReadFails() {
        var answers: [CGWindowID?] = [4242, nil]
        let gateway = makeGateway(
            windowNumberReader: { _ in answers.isEmpty ? nil : answers.removeFirst() },
            windowServerNumbers: { [4242] })
        let frames = CGRect(x: 10, y: 20, width: 200, height: 100)
        let handle = gateway.registerTestWindow(
            pid: 100, token: 7001, frames: FakeWindowFrames(frame: frames))
        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frames))

        gateway.adoptTestWindow(
            handle, token: 7002, frames: FakeWindowFrames(frame: frames))

        XCTAssertEqual(
            gateway.windowServerListing(of: handle), true,
            "the churned element kept the window's server id")
    }

    // MARK: Terminal tab-group successor on destroy

    func testTabSuccessorPrefersTheMatchingTabGroupToken() {
        let old = CGRect(x: 0, y: 39, width: 902, height: 565)
        let candidates: [(frame: CGRect?, tabGroupToken: UInt?)] = [
            (frame: old, tabGroupToken: 88),
            (frame: old.offsetBy(dx: 40, dy: 0), tabGroupToken: 77),
            (frame: old, tabGroupToken: nil),
        ]

        XCTAssertEqual(
            LiveWindowGateway.tabGroupSuccessorIndex(
                oldFrame: old, oldTabGroupToken: 77, candidates: candidates),
            1,
            "the same tab group token outranks a closer frame")
    }

    func testTabSuccessorMatchesTheLastTabByTabBarShape() {
        // Closing the selected tab of a two-tab Terminal window leaves one
        // tab, so the surviving window loses the tab bar and shrinks while
        // keeping its top-left. It has no tab group child any more, so the
        // tab-bar frame shape is the successor signal.
        let old = CGRect(x: 0, y: 565, width: 902, height: 565)
        let withoutTabBar = CGRect(x: 0, y: 601, width: 902, height: 529)

        XCTAssertEqual(
            LiveWindowGateway.tabGroupSuccessorIndex(
                oldFrame: old, oldTabGroupToken: 77,
                candidates: [(frame: withoutTabBar, tabGroupToken: nil)]),
            0,
            "a tab-bar shrinking at the same screen top-left is the last tab")
        XCTAssertNil(
            LiveWindowGateway.tabGroupSuccessorIndex(
                oldFrame: old, oldTabGroupToken: 77,
                candidates: [
                    (frame: withoutTabBar, tabGroupToken: 88)
                ]),
            "a different tab group is never adopted by frame shape")
    }

    func testDestroyedTabWindowAdoptsTheRemainingTabWindow() {
        // Closing the selected Terminal tab destroys its window element
        // while a sibling tab remains. The gateway must adopt that
        // sibling onto the same handle and report its frame, not report
        // the window destroyed and release the tile.
        let driver = FakeAXObserverDriver()
        let me = ProcessInfo.processInfo.processIdentifier
        let oldElement = AXUIElementCreateApplication(me)
        let sibling = AXUIElementCreateApplication(me + 1)
        let oldFrame = CGRect(x: 0, y: 565, width: 902, height: 565)
        let siblingFrame = CGRect(x: 0, y: 565, width: 902, height: 565)
        let elementFrames: [UInt: CGRect] = [
            UInt(CFHash(oldElement)): oldFrame,
            UInt(CFHash(sibling)): siblingFrame,
        ]
        let tabTokens: [UInt: UInt] = [
            UInt(CFHash(oldElement)): 77,
            UInt(CFHash(sibling)): 77,
        ]
        let numbers: [UInt: CGWindowID] = [
            UInt(CFHash(oldElement)): 4242,
            UInt(CFHash(sibling)): 9999,
        ]
        let gateway = makeGateway(
            observerDriver: driver,
            windowList: { _ in [sibling] },
            windowNumberReader: { element in
                element.flatMap { numbers[UInt(CFHash($0))] }
            },
            windowServerNumbers: { [9999] },
            elementFrameReader: { element in
                element.flatMap { elementFrames[UInt(CFHash($0))] }
            },
            tabGroupTokenReader: { element in
                element.flatMap { tabTokens[UInt(CFHash($0))] }
            },
            processBundleIdentifier: { _ in "com.apple.Terminal" },
            framesFactory: { element in
                FakeWindowFrames(frame: elementFrames[UInt(CFHash(element))])
            })
        let handle = gateway.registerTestWindow(
            pid: me, token: 7001, frames: FakeWindowFrames(frame: oldFrame),
            element: oldElement)
        var changes = 0
        var destroys = 0
        gateway.observe(
            handle, onChange: { changes += 1 },
            onDestroyed: { destroys += 1 })
        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: oldFrame),
            element: oldElement)

        gateway.handleAXNotification(
            notification: kAXUIElementDestroyedNotification as String,
            token: 7001)

        XCTAssertEqual(destroys, 0, "the tab group is still open in another tab")
        XCTAssertEqual(
            changes, 1,
            "the surviving tab window inherits the handle and reports its frame")
        XCTAssertEqual(
            gateway.frame(of: handle), siblingFrame,
            "the handle now reads the surviving tab window's frame")
        XCTAssertEqual(
            gateway.windowServerListing(of: handle), true,
            "the handle cached the surviving tab window's server id")
    }

    func testDestroyedTabWindowWithoutASurvivingSiblingStillReportsDestroyed() {
        // Closing the last tab of a Terminal window has no successor:
        // another Terminal window at the same frame with a different tab
        // group must never inherit the closed window's handle.
        let driver = FakeAXObserverDriver()
        let me = ProcessInfo.processInfo.processIdentifier
        let oldElement = AXUIElementCreateApplication(me)
        let otherGroup = AXUIElementCreateApplication(me + 1)
        let frame = CGRect(x: 0, y: 565, width: 902, height: 565)
        let elementFrames: [UInt: CGRect] = [
            UInt(CFHash(oldElement)): frame,
            UInt(CFHash(otherGroup)): frame,
        ]
        let tabTokens: [UInt: UInt] = [
            UInt(CFHash(oldElement)): 77,
            UInt(CFHash(otherGroup)): 88,
        ]
        let gateway = makeGateway(
            observerDriver: driver,
            windowList: { _ in [otherGroup] },
            elementFrameReader: { element in
                element.flatMap { elementFrames[UInt(CFHash($0))] }
            },
            tabGroupTokenReader: { element in
                element.flatMap { tabTokens[UInt(CFHash($0))] }
            },
            processBundleIdentifier: { _ in "com.apple.Terminal" })
        let handle = gateway.registerTestWindow(
            pid: me, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: oldElement)
        var changes = 0
        var destroys = 0
        gateway.observe(
            handle, onChange: { changes += 1 },
            onDestroyed: { destroys += 1 })
        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: oldElement)

        gateway.handleAXNotification(
            notification: kAXUIElementDestroyedNotification as String,
            token: 7001)

        XCTAssertEqual(destroys, 1, "a closed window with no successor reports destroyed")
        XCTAssertEqual(changes, 0, "no frame report for a destroy")
    }

    func testDestroyedSingleTabTerminalWindowIsNotAdoptedByFrame() {
        // A single-tab Terminal window has no tab group token to prove a
        // surviving sibling. Closing it is a real close even when another
        // Terminal window happens to sit on the same frame.
        let driver = FakeAXObserverDriver()
        let me = ProcessInfo.processInfo.processIdentifier
        let oldElement = AXUIElementCreateApplication(me)
        let otherWindow = AXUIElementCreateApplication(me + 1)
        let frame = CGRect(x: 0, y: 565, width: 902, height: 565)
        let gateway = makeGateway(
            observerDriver: driver,
            windowList: { _ in [otherWindow] },
            elementFrameReader: { _ in frame },
            tabGroupTokenReader: { _ in nil },
            processBundleIdentifier: { _ in "com.apple.Terminal" })
        let handle = gateway.registerTestWindow(
            pid: me, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: oldElement)
        var changes = 0
        var destroys = 0
        gateway.observe(
            handle, onChange: { changes += 1 },
            onDestroyed: { destroys += 1 })
        gateway.adoptTestWindow(
            handle, token: 7001, frames: FakeWindowFrames(frame: frame),
            element: oldElement)

        gateway.handleAXNotification(
            notification: kAXUIElementDestroyedNotification as String,
            token: 7001)

        XCTAssertEqual(destroys, 1, "a single tab closing is a real close")
        XCTAssertEqual(changes, 0)
    }
}
