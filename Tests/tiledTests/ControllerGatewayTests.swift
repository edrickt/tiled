import AppKit
import XCTest
@testable import tiled

/// TilingController through the `WindowGateway` seam: the first tests that
/// drive `handle(slot:)` itself instead of re-implementing its plan/commit
/// dance in the test (cf. LayoutSwitchTests' "commits a plan exactly like
/// handle does" helpers). The fake stands in for AX.
final class ControllerGatewayTests: XCTestCase {
    /// Deterministic display: tile geometry comes from this rect, never
    /// the host Mac's screen.
    private static let screen = ScreenInfo(
        id: ScreenID(rawValue: 1),
        frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        name: "Display 1")

    /// Screen the fake tiles onto. Every window frame stays inside the
    /// injected rect, so state + written frames are checked against known
    /// bounds, never absolute host pixels.
    private var harness: ControllerHarness!
    private var gateway: FakeWindowGateway { harness.gateway }
    private var controller: TilingController { harness.controller }
    /// Drag-end fires captured from the injectable scheduler (latest wins).
    private var dragEndFires: [() -> Void] { harness.dragEndFires }
    /// Convergence verifications captured from the injectable scheduler.
    private var verifyFires: [() -> Void] {
        get { harness.verifyFires }
        set { harness.verifyFires = newValue }
    }
    /// How many scheduled verifications were cancelled (superseded).
    private var verifyCancels: Int { harness.verifyCancels }
    /// Injectable clock for the death-confirmation window (the transient
    /// tests advance it instead of waiting on real time).
    private var clock: Date = Date()
    /// Injectable monotonic awake clock: what the confirmation window
    /// actually measures (sleep excluded).
    private var awake: TimeInterval = 0

    override func setUp() {
        super.setUp()
        clock = Date()
        awake = 0
        // No runloop timer: tests drive pruneDeadWindows directly so a
        // live 5-second timer can't fire mid-test. Drag ends and
        // convergence checks fire via the harness's captured schedulers
        // instead of the runloop. Tests drive death directly: no
        // confirmation window, so a killed handle prunes on the first
        // call (the transient-death tests build their own harness with
        // the real window).
        harness = ControllerHarness(
            screens: [Self.screen],
            deathConfirmation: 0,
            now: { [self] in clock },
            isMouseDown: { true })
    }

    /// The canvas the test's single display tiles onto.
    private var canvas: TilingSpace { harness.canvas }

    /// One canvas of a controller built inside a test (the setup
    /// controller is not always the one acting).
    private func localCanvas(_ controller: TilingController) -> TilingSpace {
        controller.canvas(for: controller.focusedTilingSpace)
    }

    // MARK: Hotkey entry point

    func testRefusedMoveDoesNotEvictOnTheOldVerification() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        XCTAssertFalse(verifyFires.isEmpty, "the original placement armed a check")

        gateway.refuseNextWrites(handle)
        controller.handle(slot: .bottomRight)
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft, "the refusal keeps the slot")

        verifyFires.forEach { $0() }

        XCTAssertEqual(
            canvas.state.slot(of: 1), .topLeft,
            "a stale verification must not evict after the refusal")
    }

    func testHandleTilesFocusedWindow() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle

        controller.handle(slot: .topLeft)

        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        XCTAssertEqual(canvas.state.occupant(of: .topLeft), 1)
    }

    func testHandleWithNoFocusedWindowIsSafeNoop() {
        gateway.focused = nil

        controller.handle(slot: .topLeft)

        XCTAssertTrue(canvas.state.occupants.isEmpty)
        XCTAssertNil(canvas.error)
    }

    func testRetileOwnSlotIsNoop() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)

        controller.handle(slot: .topLeft)

        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        XCTAssertNil(canvas.error)
    }

    func testRefusedResizeRollsBackAndReports() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        gateway.refuseNextWrites(handle)

        controller.handle(slot: .topLeft)

        XCTAssertNil(canvas.state.slot(of: 1))
        XCTAssertNotNil(canvas.error)
    }

    // MARK: Observation wiring

    func testTilingRegistersObservation() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle

        controller.handle(slot: .topLeft)

        XCTAssertEqual(gateway.observedHandles(), [handle])
    }

    func testRetilingKeepsASingleObservation() {
        // Every placement re-registers (place calls observe unconditionally).
        // The gateway must collapse that to one live handler per window:
        // the fake overwrites like the live gateway's dedupe, so a second
        // registration replaces instead of stacking, and callbacks still
        // reach the tracker (a drag after the retile moves the splitter).
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        controller.handle(slot: .topRight)
        controller.handle(slot: .bottomLeft)

        XCTAssertEqual(gateway.observedHandles(), [handle])
        // An echo-converging tick first (swallowed, like the retile's own
        // animated write), then an escape the echo logic treats as a drag.
        var echo = gateway.frame(of: handle)!
        echo.size.width -= 10
        gateway.simulateChange(handle, to: echo)
        var moved = gateway.frame(of: handle)!
        moved.size.width -= 60
        gateway.simulateChange(handle, to: moved)
        XCTAssertNotEqual(
            canvas.grid.columnSplit, 0.5,
            "the surviving handler still routes drags after two retiles")
    }

    func testUserDragMovesSplitterAndNeighbors() {
        // Tile two left-column quads, then drag the shared row edge down:
        // the splitter follows the dragged window's actual frame, and the
        // neighbor is re-pushed on the next runloop tick.
        let top = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let bottom = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 800, height: 600))
        gateway.focused = top
        controller.handle(slot: .topLeft)
        gateway.focused = bottom
        controller.handle(slot: .bottomLeft)

        // Simulate the user grabbing BL's *top* edge (the row divider;
        // the bottom edge is a fixed screen edge): an echo-converging
        // tick first (swallowed, like an animated write), then a larger
        // move away: the escape the echo logic treats as a real drag.
        var first = gateway.frame(of: bottom)!
        first.size.height -= 10
        gateway.simulateChange(bottom, to: first)
        var moved = gateway.frame(of: bottom)!
        moved.size.height -= 60
        gateway.focused = bottom
        gateway.simulateChange(bottom, to: moved)

        // The splitter commits live; the neighbor re-push waits for the
        // mouse-up the real loop gets from the global event monitor.
        controller.mouseLifted()

        let expectation = XCTestExpectation(description: "coalesced apply")
        DispatchQueue.main.async {
            // The dragged window keeps its frame (source of truth); the
            // grid moved, so a re-tile would now use the new splitter.
            XCTAssertEqual(self.gateway.frame(of: bottom), moved)
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 1.0)
        // The grid runs in the injected screen's visible-frame
        // coordinates: the dragged top edge moved down 70pt from its pre-drag
        // position (a swallowed 10pt echo, then a 60pt escape), so the row
        // split must equal (final top edge - bounds.minY) / height.
        // Pure splitter math belongs to GridLayoutTests.
        let final = gateway.frame(of: bottom)!
        let bounds = Self.screen.visibleFrame
        let expectedSplit = (final.maxY - bounds.minY) / bounds.height
        XCTAssertEqual(self.canvas.grid.leftRowSplit, expectedSplit, accuracy: 0.01)
    }

    func testResizingTwoThirdsThroughItsAdjacentThirdCentersHiddenDivider() {
        // A left two-thirds window and the right third share the right
        // splitter. Dragging the third's left edge resizes the two-thirds
        // too, so the hidden divider inside it still has to bisect the
        // resized two-thirds span.
        let twoThirds = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = twoThirds
        controller.handle(slot: .sixthsLeftTwoThirds)
        let third = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 800, height: 600))
        gateway.focused = third
        controller.handle(slot: .sixthRight)

        var echo = gateway.frame(of: third)!
        echo.origin.x += 5
        echo.size.width -= 5
        gateway.simulateChange(third, to: echo)
        var moved = echo
        moved.origin.x -= 80
        moved.size.width += 80
        gateway.simulateChange(third, to: moved)

        XCTAssertEqual(
            canvas.grid.sixthsLeftSplit,
            canvas.grid.sixthsRightSplit / 2,
            accuracy: 0.01,
            "the hidden divider stays at the midpoint of the resized two-thirds window")
    }

    // MARK: Drag-out untile

    /// Tiles the window and streams a title-bar drag: an echo seed tick,
    /// then `dx`/`dy` per drag tick (two ticks, like a streamed hand drag).
    @discardableResult
    private func tileAndDrag(
        _ dx: CGFloat, _ dy: CGFloat
    ) -> (handle: WindowHandle, tiledFrame: CGRect, finalFrame: CGRect) {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiledFrame = gateway.frame(of: handle)!
        // The hand is on the title bar for the whole tick stream.
        controller.mousePressed(
            at: CGPoint(x: tiledFrame.midX, y: tiledFrame.midY))

        gateway.simulateChange(handle, to: tiledFrame) // echo seed
        var mid = tiledFrame
        mid.origin.x += dx
        mid.origin.y += dy
        gateway.simulateChange(handle, to: mid)
        var far = mid
        far.origin.x += dx
        far.origin.y += dy
        gateway.simulateChange(handle, to: far)
        // The hand releases: the fallback debounce below is the missed-
        // mouse-up path, not a covered held pause.
        controller.mouseLifted()
        dragEndFires.last?()
        return (handle, tiledFrame, far)
    }

    func testDragPastUntileDistanceUntilesWhereDropped() {
        let drag = tileAndDrag(60, 60) // net displacement ~170pt

        XCTAssertNil(canvas.state.slot(of: 1), "long drag releases the slot")
        XCTAssertNil(canvas.state.occupant(of: .topLeft))
        XCTAssertEqual(
            gateway.frame(of: drag.handle), CGRect(x: 120, y: 500, width: 800, height: 500),
            "the drop's origin takes the quarter footprint, repinned inside the visible frame")
    }

    func testSingleTickHandDragAtMouseUpUntiles() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiled = CGRect(x: 0, y: 500, width: 800, height: 500)
        XCTAssertEqual(gateway.frame(of: handle), tiled)
        gateway.simulateChange(handle, to: tiled) // settle the placement echo

        // The whole hand drag coalesces into one far tick. The button
        // was down on the window when it arrived, so the mouse-up decides
        // it as a drag-out.
        controller.mousePressed(at: CGPoint(x: tiled.midX, y: tiled.midY))
        var far = tiled
        far.origin.x += 200
        far.origin.y += 200
        gateway.simulateChange(handle, to: far)
        controller.mouseLifted()

        XCTAssertNil(canvas.state.slot(of: 1), "a one-tick hand drag still untiles")
        XCTAssertEqual(
            gateway.frame(of: handle), CGRect(x: 200, y: 500, width: 800, height: 500),
            "the drop's origin takes the quarter footprint, repinned inside the visible frame")
    }

    func testLateCoalescedTickAfterTheReleaseUntilesWhereDropped() {
        // The reported fast-drag bug: the whole drag coalesces in AX to
        // one far tick delivered just after the physical mouse-up. The
        // release has no drag state to end, so before the fix that tick
        // read as a one-tick programmatic move and the drop snapped back
        // into its tile. The release just made carries the hand evidence;
        // the trailing tick is the drop.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiled = CGRect(x: 0, y: 500, width: 800, height: 500)
        XCTAssertEqual(gateway.frame(of: handle), tiled)
        gateway.simulateChange(handle, to: tiled) // settle the placement echo

        controller.mousePressed(at: CGPoint(x: tiled.midX, y: tiled.midY))
        controller.mouseDragged() // the pointer moved with the button down
        controller.mouseLifted() // the physical release, before the AX tick
        XCTAssertEqual(
            canvas.state.slot(of: 1), .topLeft,
            "the release alone decides nothing while the drag's tick is in flight")

        var far = tiled
        far.origin.x += 200
        far.origin.y += 200
        gateway.simulateChange(handle, to: far)

        XCTAssertNil(canvas.state.slot(of: 1), "the coalesced trailing tick drops the slot")
        XCTAssertEqual(
            gateway.frame(of: handle), CGRect(x: 200, y: 500, width: 800, height: 500),
            "the drop's origin takes the quarter footprint, repinned inside the visible frame")
    }

    func testSlowStartFastFinishDragUntilesWhereDropped() {
        // The hybrid shape a live probe confirmed: a slow start emits one
        // short pre-release frame tick, then the fast finish's only frame
        // arrives after the release. The tracked frame is still short at
        // the mouse-up while the window already sits at the drop; the
        // release decision waits one beat for that trailing frame, so the
        // window untiles where it was dropped instead of snapping back.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiled = CGRect(x: 0, y: 500, width: 800, height: 500)
        XCTAssertEqual(gateway.frame(of: handle), tiled)
        gateway.simulateChange(handle, to: tiled) // settle the placement echo

        controller.mousePressed(at: CGPoint(x: tiled.midX, y: tiled.maxY - 10))
        controller.mouseDragged()
        var short = tiled
        short.origin.x += 10
        short.origin.y += 10
        gateway.simulateChange(handle, to: short) // the slow start's pre-release tick
        controller.mouseLifted()
        XCTAssertEqual(
            canvas.state.slot(of: 1), .topLeft,
            "the short tracked frame waits one beat for the trailing drop frame")

        var far = tiled
        far.origin.x += 200
        far.origin.y += 200
        gateway.simulateChange(handle, to: far) // the fast finish, after the release
        dragEndFires.last?() // the release beat

        XCTAssertNil(canvas.state.slot(of: 1), "the drop decides from the trailing frame")
        XCTAssertEqual(
            gateway.frame(of: handle), CGRect(x: 200, y: 500, width: 800, height: 500),
            "the drop's origin takes the quarter footprint, repinned inside the visible frame")
    }

    func testQuartzMouseDownAtTheWindowCenterAuthorizesAOneTickDrag() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiled = CGRect(x: 0, y: 500, width: 800, height: 500)
        gateway.simulateChange(handle, to: tiled) // settle the placement echo

        // A real mouse event reports Quartz coordinates (y down from the
        // screen top); the tracker compares AppKit frames (y up from the
        // bottom). The production registrar must convert before recording
        // hand evidence, or the press falls outside the window's frame.
        let quartzCenter = CGPoint(x: tiled.midX, y: 1000 - tiled.midY)
        let handler = TilingController.mouseDownHandler(
            primaryTop: { 1000 }
        ) { [weak controller] point in
            controller?.mousePressed(at: point)
        }
        var seen: [CGPoint] = []
        let spy = TilingController.mouseDownHandler(primaryTop: { 1000 }) {
            seen.append($0)
        }
        spy(quartzCenter)
        XCTAssertEqual(
            seen, [CGPoint(x: tiled.midX, y: tiled.midY)],
            "the production handler converts Quartz coordinates into the tracker's AppKit space")

        handler(quartzCenter)
        var far = tiled
        far.origin.x += 200
        far.origin.y += 200
        gateway.simulateChange(handle, to: far)
        controller.mouseLifted()

        XCTAssertNil(
            canvas.state.slot(of: 1),
            "a one-tick hand drag whose press arrived in Quartz coordinates still untiles")
    }

    func testRefusedMoveSeedsTheBaselineForAShortDrag() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiled = CGRect(x: 0, y: 500, width: 800, height: 500)
        gateway.simulateChange(handle, to: tiled)

        gateway.refuseNextWrites(handle)
        controller.handle(slot: .bottomRight)
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft, "the refusal kept the slot")

        controller.mousePressed(at: CGPoint(x: tiled.midX, y: tiled.midY))
        var short = tiled
        short.origin.x += 10
        short.origin.y += 10
        gateway.simulateChange(handle, to: short)
        controller.mouseLifted()
        dragEndFires.last?() // a short hand drag's drop is judged one beat after the release

        XCTAssertEqual(
            gateway.frame(of: handle), tiled,
            "the refusal reseeded the baseline, so a short drag still snaps back")
    }

    func testProgrammaticJumpThenUnrelatedClickSnapsBack() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiled = CGRect(x: 0, y: 500, width: 800, height: 500)
        XCTAssertEqual(gateway.frame(of: handle), tiled)
        gateway.simulateChange(handle, to: tiled) // settle the placement echo

        // A programmatic move arrives as one far tick with no hand
        // evidence; the click that follows is elsewhere. Its mouse-up
        // must snap the window back, not decide the jump as a drag-out.
        var far = tiled
        far.origin.x += 200
        far.origin.y += 200
        gateway.simulateChange(handle, to: far)
        controller.mousePressed(at: CGPoint(x: 1400, y: 100))
        controller.mouseLifted()

        XCTAssertEqual(
            canvas.state.slot(of: 1), .topLeft,
            "an unrelated click does not untile a programmatically moved window")
        XCTAssertEqual(gateway.frame(of: handle), tiled, "the snapback reasserts the tile")
    }

    func testPruneDuringDragDropsTheDragWithoutUntiling() {
        // A title-bar drag is in flight (ticks streamed, drag-end
        // pending) when the window dies: pruning releases the slot and
        // clears the tracker's drag state, so the late drag-end finds
        // no slot and fires no untile, and nothing crashes.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiledFrame = gateway.frame(of: handle)!
        gateway.simulateChange(handle, to: tiledFrame) // echo seed
        var mid = tiledFrame
        mid.origin.x += 60
        mid.origin.y += 60
        gateway.simulateChange(handle, to: mid)
        XCTAssertFalse(dragEndFires.isEmpty, "a drag is in flight")

        gateway.kill(handle)
        controller.pruneDeadWindows()
        XCTAssertNil(canvas.state.slot(of: 1), "prune released the slot")
        dragEndFires.last?()
        XCTAssertNil(canvas.state.slot(of: 1))
        XCTAssertTrue(canvas.state.occupants.isEmpty)
    }

    func testPruneKeepsBusyWindows() {
        // A busy app cannot answer the liveness probe: unknown, not dead.
        // Pruning on that maybe would untile a live window and drop its
        // record; only a confirmed death releases the slot.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        XCTAssertNotNil(canvas.state.slot(of: 1))
        gateway.busy.insert(handle)

        controller.pruneDeadWindows()

        XCTAssertEqual(
            canvas.state.slot(of: 1), .topLeft,
            "an unanswerable probe must never prune a live window")
    }

    func testUnreadableFrameIsNotASilentIgnore() {
        // The lid-close transition: a placement lands, then the frame
        // read starts failing for the live window (observed on live AX:
        // `verify FAILED … rolled back` fired 3.5s after placement, mid
        // lid cycle). An unreadable live frame is can't-judge, never a
        // silent ignore — the rollback untiled the window.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        gateway.hideFrames.insert(handle)

        verifyFires.forEach { $0() }

        XCTAssertEqual(
            canvas.state.slot(of: 1), .topLeft,
            "an unreadable frame must not roll the placement back")
    }

    func testTransientDeathDoesNotPruneTiledWindows() {
        // The lid-close transient: AX answers `.invalidUIElement` for live
        // windows during display teardown (observed on live AX: three
        // tiled windows all pruned by one tick during a lid cycle). One
        // dead probe is a maybe; the slot only releases once death is
        // confirmed across the confirmation window.
        let transient = ControllerHarness(
            screens: [Self.screen],
            gateway: gateway,
            deathConfirmation: 3,
            now: { [self] in clock },
            uptime: { [self] in awake }).controller
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        transient.handle(slot: .topLeft)
        gateway.probeDead.insert(handle)

        transient.pruneDeadWindows()
        XCTAssertEqual(
            localCanvas(transient).state.slot(of: 1), .topLeft,
            "one dead probe is a maybe, never an eviction")

        // Still dead but inside the window: still a maybe.
        clock = clock.addingTimeInterval(1)
        awake += 1
        transient.pruneDeadWindows()
        XCTAssertEqual(
            localCanvas(transient).state.slot(of: 1), .topLeft,
            "death inside the confirmation window does not release the slot")

        // The transient recovers (the lid reopens, probes answer again).
        gateway.probeDead.remove(handle)
        transient.pruneDeadWindows()
        XCTAssertEqual(
            localCanvas(transient).state.slot(of: 1), .topLeft,
            "a recovered probe clears the pending death")
    }

    func testConfirmedDeathPrunes() {
        // A probe that stays dead across the confirmation window is a
        // real death: the slot releases on the next tick.
        let timed = ControllerHarness(
            screens: [Self.screen],
            gateway: gateway,
            deathConfirmation: 3,
            now: { [self] in clock },
            uptime: { [self] in awake }).controller
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        timed.handle(slot: .topLeft)
        gateway.probeDead.insert(handle)

        timed.pruneDeadWindows()
        XCTAssertEqual(localCanvas(timed).state.slot(of: 1), .topLeft, "first sighting only marks")

        clock = clock.addingTimeInterval(4)
        awake += 4
        timed.pruneDeadWindows()
        XCTAssertNil(
            localCanvas(timed).state.slot(of: 1),
            "death confirmed across the window releases the slot")
    }

    // MARK: No-op re-push convergence

    /// Tiles the focused window into `slot` and returns its handle.
    /// The placement write echoes (a real app moves and emits AX
    /// notifications), so the placement's echo entry is consumed here;
    /// otherwise the fake's silence swallows the drag below as a
    /// "converging echo" and the test never reaches the re-push.
    @discardableResult
    private func tileFocused(_ slot: Slot) -> WindowHandle {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: slot)
        if let frame = gateway.frame(of: handle) {
            gateway.simulateChange(handle, to: frame)
        }
        return handle
    }

    func testNoOpPlacementDoesNotEvictOnVerification() {
        // The placement flavor of the same bug: tiling a window whose
        // frame already equals the slot rect writes nothing observable:
        // no echo can follow, and the placement's own late convergence
        // check evicted it.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tileRect = gateway.frame(of: handle)!
        verifyFires.removeAll()

        controller.untile(window: 1)
        // Silently park the untiled window exactly at the tile rect.
        gateway.simulateSilentChange(handle, to: tileRect)
        gateway.focused = handle
        controller.handle(slot: .topLeft)

        for fire in verifyFires { fire() }

        // Untiling cleared the record, so the re-tile runs under a fresh
        // window id; resolve it from the occupancy, not the old id.
        XCTAssertNotNil(
            canvas.state.occupant(of: .topLeft),
            "a no-op placement write must not read as a silent ignore")
        XCTAssertEqual(gateway.frame(of: handle), tileRect)
    }

    func testNoOpWriteAtANewTargetLeavesTheWindowTiled() {
        // Two writes to one window: the first armed an expectation at Top
        // Left; the window then moved silently to Bottom Right (no echo,
        // no notification), so the second placement's write there is a
        // no-op skip. The skip must cancel the stale Top Left
        // expectation: otherwise the late check reads total silence
        // against a frame the window left on purpose and discards a
        // correctly laid-out window.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let target = GridLayout().rect(for: .bottomRight, in: Self.screen.visibleFrame)
        gateway.simulateSilentChange(handle, to: target)
        verifyFires.removeAll()

        controller.handle(slot: .bottomRight)

        XCTAssertEqual(canvas.state.slot(of: 1), .bottomRight, "the second placement commits")
        XCTAssertEqual(gateway.frame(of: handle), target, "the no-op write moved nothing")
        for fire in verifyFires { fire() }

        XCTAssertEqual(
            canvas.state.slot(of: 1), .bottomRight,
            "the no-op write supersedes the stale expectation: the window keeps its slot")
        XCTAssertNil(canvas.error)
    }

    func testGridRoundedPlacementStaysTiled() {
        // Terminal-style grid rounding: the app applies the write, but its
        // frame lands ~5pt off the target (rounded to its own internal
        // grid) and it emits no notification for the absorbed write. The
        // late convergence check must consult the live frame before
        // calling that silence a silent ignore; the window is tiled.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let target = gateway.frame(of: handle)!
        verifyFires.removeAll()

        // Re-place from an untiled state parked at the rounded frame:
        // the write goes out (5pt off target: a real write, not skipped),
        // the app absorbs it back to the same rounded frame, no echo.
        controller.untile(window: 1)
        // Park the untiled window at the grid-rounded frame it had in the
        // previous session: 5pt off the target, outside the no-op skip,
        // so the placement write is real.
        let rounded = CGRect(x: target.minX, y: target.minY + 5,
                             width: target.width - 1, height: target.height)
        gateway.simulateSilentChange(handle, to: rounded)
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        // The app absorbs the write back to its rounded frame; no echo.
        gateway.simulateSilentChange(handle, to: rounded)

        for fire in verifyFires { fire() }

        XCTAssertNotNil(
            canvas.state.occupant(of: .topLeft),
            "a grid-rounded placement must not read as a silent ignore")
    }

    func testNoOpRepushDoesNotEvictUnchangedNeighbor() {
        // THE random-eviction bug: every resize drag re-pushes every
        // occupant of the screen, and a push whose target equals the
        // window's current frame is a no-op write: the app emits no AX
        // notification for it, so the late convergence check read total
        // silence as a silent ignore and rolled the UNINVOLVED window
        // back (evicted ~3.5s after a drag it wasn't part of).
        let a = tileFocused(.topLeft)    // win 1
        let b = tileFocused(.bottomLeft) // win 2
        _ = tileFocused(.topRight)       // win 3, untouched by the drag below
        verifyFires.removeAll()

        // Resize-drag B's top edge up 100: B changes, its re-push changes
        // A (shares the left row splitter), and C is re-pushed at its
        // already-correct rect: a no-op write with no echo.
        let bFrame = gateway.frame(of: b)!
        var dragged = bFrame
        dragged.size.height += 100 // top edge (maxY) rises; bottom stays
        gateway.simulateChange(b, to: dragged)
        controller.mouseLifted()

        // The re-push is coalesced onto the next runloop tick.
        let pushed = XCTestExpectation(description: "coalesced push")
        DispatchQueue.main.async { pushed.fulfill() }
        wait(for: [pushed], timeout: 1.0)

        // The apps echo their real frame changes (A and B really moved);
        // C emitted nothing; its write changed nothing.
        gateway.simulateChange(a, to: gateway.frame(of: a)!)
        gateway.simulateChange(b, to: gateway.frame(of: b)!)

        // The convergence checks fire one verify-delay later.
        for fire in verifyFires { fire() }

        XCTAssertEqual(
            canvas.state.slot(of: 3), .topRight,
            "a no-op re-push must never evict the uninvolved window")
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft, "echoed re-push keeps the window tiled")
        XCTAssertEqual(canvas.state.slot(of: 2), .bottomLeft, "dragged window stays tiled")
    }

    // MARK: Resize reassert (the drag's end)

    func testMouseUpReassertsTheNeighbourFlushAgainstTheDraggedWindow() {
        // The user-facing fix: an edge drag's mouse-up reasserts the
        // canvas, the dragged window ends in its reconciled tile, and the
        // neighbour abuts it. No gap, no overlap.
        let middle = tileFocused(.sixthMiddle)
        let right = tileFocused(.sixthRight)
        let bounds = Self.screen.visibleFrame

        // A real edge drag of the middle third's right edge out to 0.8 of
        // the canvas frame: echo tick, then the escape.
        var echo = gateway.frame(of: middle)!
        echo.size.width -= 10
        gateway.simulateChange(middle, to: echo)
        var dragged = gateway.frame(of: middle)!
        dragged.size.width = bounds.minX + 0.8 * bounds.width - dragged.minX
        gateway.simulateChange(middle, to: dragged)

        controller.mouseLifted()

        let edge = bounds.minX + 0.8 * bounds.width
        XCTAssertEqual(
            gateway.frame(of: middle)!.maxX, edge, accuracy: 0.5,
            "the dragged window ends in its reconciled tile")
        XCTAssertEqual(
            gateway.frame(of: right)!.minX, edge, accuracy: 0.5,
            "the neighbour abuts the dragged window")
        XCTAssertEqual(
            gateway.frame(of: middle)!.maxX, gateway.frame(of: right)!.minX,
            "flush: no gap, no overlap")
    }

    func testUnreadableAchievedFrameStillReassertsTheNeighbour() {
        let middle = tileFocused(.sixthMiddle)
        let right = tileFocused(.sixthRight)
        let bounds = Self.screen.visibleFrame

        var echo = gateway.frame(of: middle)!
        echo.size.width -= 10
        gateway.simulateChange(middle, to: echo)
        var dragged = gateway.frame(of: middle)!
        dragged.size.width = bounds.minX + 0.8 * bounds.width - dragged.minX
        gateway.simulateChange(middle, to: dragged)
        gateway.clearWrites()

        gateway.hideFrames.insert(middle)
        controller.mouseLifted()

        let edge = bounds.minX + 0.8 * bounds.width
        XCTAssertTrue(
            gateway.writes.contains {
                $0.handle == right && abs($0.frame.minX - edge) <= 0.5
            },
            "release maps every rect even when the achieved frame is unreadable")
    }

    func testResizeThatEndsOnTheTileIssuesNoWrites() {
        let middle = tileFocused(.sixthMiddle)
        _ = tileFocused(.sixthRight)
        let tile = gateway.frame(of: middle)!
        gateway.clearWrites()

        // A drag out and back onto the tile: the splitter moves live,
        // then the window returns to its starting frame before release.
        // Every occupant is already correct, so the reassert writes
        // nothing: a clean drag costs nothing.
        var echo = tile
        echo.size.width -= 10
        gateway.simulateChange(middle, to: echo)
        var far = tile
        far.size.width += 100
        gateway.simulateChange(middle, to: far)
        gateway.simulateSilentChange(middle, to: tile)

        controller.mouseLifted()

        XCTAssertTrue(
            gateway.writes.isEmpty,
            "a drag that ended on the tile asserts every occupant as already correct")
    }

    func testRefusedReassertWriteLandsOnTheCanvas() {
        let middle = tileFocused(.sixthMiddle)
        let right = tileFocused(.sixthRight)

        // The neighbour refuses the reassert's resize write.
        gateway.refuseNextWrites(right, count: 1)
        gateway.clearWrites()

        var echo = gateway.frame(of: middle)!
        echo.size.width -= 10
        gateway.simulateChange(middle, to: echo)
        var dragged = gateway.frame(of: middle)!
        dragged.size.width += 100
        gateway.simulateChange(middle, to: dragged)

        controller.mouseLifted()

        XCTAssertEqual(
            canvas.error, "Couldn't move that window: the app refused to resize it.",
            "a refused reassert write lands the standard message on the canvas")
    }

    func testExpandedTwoThirdsDoesNotDriveTheHiddenDivider() {
        // An expanded window covers the layout: it no longer occupies its
        // slot for the two-thirds divider rule. Dragging an adjacent
        // third's edge must move only that splitter, never a hidden
        // divider inside a covering window that is not on the grid.
        let covering = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = covering
        controller.handle(slot: .sixthsLeftTwoThirds)
        controller.handleExpandToggle()
        let third = tileFocused(.sixthRight)
        let bounds = Self.screen.visibleFrame

        var echo = gateway.frame(of: third)!
        echo.origin.x += 5
        echo.size.width -= 5
        gateway.simulateChange(third, to: echo)
        var dragged = echo
        dragged.origin.x = 0.5 * bounds.width
        dragged.size.width = bounds.maxX - dragged.minX
        gateway.simulateChange(third, to: dragged)

        XCTAssertEqual(canvas.grid.sixthsRightSplit, 0.5, accuracy: 0.01)
        XCTAssertEqual(
            canvas.grid.sixthsLeftSplit, 1.0 / 3.0, accuracy: 0.01,
            "an expanded covering window does not drive the hidden divider")
    }

    func testExpandedTwoThirdsDoesNotDriveTheHiddenDividerOnMouseUp() {
        // The same exclusion on the reassert half of the gesture: the
        // live loop already ignores the expanded window, and the mouse-up
        // must not move the hidden divider the live loop left alone. A
        // reassert that read every stored slot would move it only on
        // release.
        let covering = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = covering
        controller.handle(slot: .sixthsLeftTwoThirds)
        controller.handleExpandToggle()
        let third = tileFocused(.sixthRight)
        let bounds = Self.screen.visibleFrame

        var echo = gateway.frame(of: third)!
        echo.origin.x += 5
        echo.size.width -= 5
        gateway.simulateChange(third, to: echo)
        var dragged = echo
        dragged.origin.x = 0.5 * bounds.width
        dragged.size.width = bounds.maxX - dragged.minX
        gateway.simulateChange(third, to: dragged)

        controller.mouseLifted()

        XCTAssertEqual(
            canvas.grid.sixthsRightSplit, 0.5, accuracy: 0.01,
            "the dragged third's splitter stays where the drag left it")
        XCTAssertEqual(
            canvas.grid.sixthsLeftSplit, 1.0 / 3.0, accuracy: 0.01,
            "mouse-up does not move the hidden divider for a covering window")
        XCTAssertEqual(
            gateway.frame(of: covering), bounds,
            "the expanded window is never written by the reassert")
    }

    func testShortDragSnapsBackIntoTile() {
        let drag = tileAndDrag(5, 5) // net displacement ~14pt
        let expectation = XCTestExpectation(description: "snapback")
        DispatchQueue.main.async {
            XCTAssertEqual(self.canvas.state.slot(of: 1), .topLeft, "still tiled")
            XCTAssertEqual(
                self.gateway.frame(of: drag.handle), drag.tiledFrame,
                "the window snapped back to its slot rect")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 1.0)
    }

    // MARK: App self-resize

    /// The reported bug end to end: a Terminal window whose tab bar goes
    /// away shrinks itself, so the tracker sees a handless resize and the
    /// canvas re-holds the slot once the app's frames go quiet. The setup
    /// controller holds the button down (a hand drag), so this one is
    /// built with it up.
    func testAppSelfResizeIsRepairedOnItsSlot() {
        let resizing = ControllerHarness(
            screens: [Self.screen],
            deathConfirmation: 0,
            now: { [self] in clock },
            isMouseDown: { false })
        let window = resizing.gateway.addWindow(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        resizing.gateway.focused = window
        resizing.controller.handle(slot: .topLeft)
        let canvas = localCanvas(resizing.controller)
        let topLeft = canvas.rect(for: .topLeft)
        XCTAssertEqual(resizing.gateway.frame(of: window), topLeft)
        clock = clock.addingTimeInterval(5) // the user closes a tab later

        // A one-line shrink: still inside the 32pt echo radius, which is
        // why the tracker's stale and settle windows have to look at the
        // write's age rather than only its distance.
        var shrunk = topLeft
        shrunk.size.height -= 20
        resizing.gateway.simulateChange(window, to: shrunk)

        XCTAssertEqual(
            resizing.gateway.frame(of: window), shrunk,
            "nothing writes while the app's frames are still arriving")
        resizing.dragEndFires.last?()

        XCTAssertEqual(
            resizing.gateway.frame(of: window), topLeft,
            "the app's own resize is repaired onto its slot")
        XCTAssertEqual(
            localCanvas(resizing.controller).grid, canvas.grid,
            "the repair never derives a splitter from the app's frame")
    }

    func testAppSelfResizeGrowthIsRepairedOnItsSlot() {
        // The reported bug: opening Terminal's first tab shows the tab
        // bar and grows the window, with no hand on it. The slot still
        // owns the frame, so the grown window is re-held there once its
        // frames go quiet.
        let resizing = ControllerHarness(
            screens: [Self.screen],
            deathConfirmation: 0,
            now: { [self] in clock },
            isMouseDown: { false })
        let window = resizing.gateway.addWindow(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        resizing.gateway.focused = window
        resizing.controller.handle(slot: .topLeft)
        let canvas = localCanvas(resizing.controller)
        let topLeft = canvas.rect(for: .topLeft)
        XCTAssertEqual(resizing.gateway.frame(of: window), topLeft)
        clock = clock.addingTimeInterval(5) // the user opens a tab later

        // Terminal keeps the top edge and grows the bottom down.
        var grown = topLeft
        grown.origin.y -= 46
        grown.size.height += 46
        resizing.gateway.simulateChange(window, to: grown)

        XCTAssertEqual(
            resizing.gateway.frame(of: window), grown,
            "nothing writes while the app's frames are still arriving")
        resizing.dragEndFires.last?()

        XCTAssertEqual(
            resizing.gateway.frame(of: window), topLeft,
            "the app's own growth is repaired onto its slot")
        XCTAssertEqual(
            localCanvas(resizing.controller).grid, canvas.grid,
            "the repair never derives a splitter from the app's frame")
    }

    // MARK: Undo integrity

    func testUndoDoesNotClobberAWindowThatRetookTheSlot() {
        // A evicted, then D evicted from the same slot, then two undos:
        // the second undo restores A into a slot D (just restored by the
        // first undo) holds again. The restoration is honored like any
        // tile: D steps aside to its pre-tile frame instead of being
        // silently clobbered into a ghost that overlaps A on screen.
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .topLeft)
        let d = gateway.addWindow(frame: CGRect(x: 50, y: 50, width: 700, height: 500))
        gateway.focused = d
        controller.handle(slot: .topLeft) // evicts a
        let e = gateway.addWindow(frame: CGRect(x: 60, y: 60, width: 600, height: 400))
        gateway.focused = e
        controller.handle(slot: .topLeft) // evicts d
        XCTAssertEqual(canvas.state.occupant(of: .topLeft), 3)

        controller.undoLastDisplacement() // d returns (fresh id 4)
        XCTAssertEqual(canvas.state.slot(of: 4), .topLeft, "d reissued under a fresh id")

        controller.undoLastDisplacement() // a returns; d must yield
        XCTAssertEqual(canvas.state.occupant(of: .topLeft), 5, "a reissued under a fresh id")
        XCTAssertNil(canvas.state.slot(of: 4), "d stepped aside, not silently clobbered")
        XCTAssertEqual(
            gateway.frame(of: d), CGRect(x: 50, y: 50, width: 800, height: 500),
            "d steps aside to its sized frame, not left overlapping a's tile")
        XCTAssertEqual(
            gateway.frame(of: e), CGRect(x: 60, y: 0, width: 800, height: 500),
            "e stayed untiled at its sized frame")
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)
    }

    // MARK: Expansion vs. tiling

    func testTilingOverAnExpandedWindowEvictsIt() {
        // a holds top left and is expanded over the screen; tiling b into
        // left half must honor the tile. a is evicted: its pre-tile frame
        // is restored and its expansion dies with the restore write.
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .topLeft)
        controller.handleExpandToggle()
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft, "expansion keeps the slot")
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 800, height: 600))
        gateway.focused = b
        controller.handle(slot: .leftHalf)

        XCTAssertEqual(canvas.state.slot(of: 2), .leftHalf)
        XCTAssertNil(canvas.state.slot(of: 1), "the blocker was evicted")
        XCTAssertEqual(
            gateway.frame(of: a), CGRect(x: 0, y: 100, width: 800, height: 500),
            "a untangles to the quarter footprint, not left expanded")
    }

    // MARK: Ghost cleanup

    func testClosedWindowPrunesOnNextHandle() {
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.occupant(of: .topLeft), 1)

        gateway.kill(handle)
        let other = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        gateway.focused = other
        controller.handle(slot: .topRight)

        XCTAssertNil(canvas.state.slot(of: 1))
        XCTAssertEqual(canvas.state.occupant(of: .topRight), 2)
    }

    // MARK: Liveness probe cost (TO-03)

    /// Every adopted window keeps a record until it dies: sheets,
    /// palettes, dialogs, every birth. Sweeping them all before every
    /// action made hotkey latency grow with the number of open windows in
    /// the system; only a tiled record can hold a slot a dead window keeps.
    func testASlotActionProbesOnlyTiledRecordsForLiveness() {
        for index in 0..<10 {
            gateway.simulateWindowCreated(
                frame: CGRect(x: CGFloat(index) * 60, y: 0, width: 320, height: 200))
        }
        let handle = gateway.addWindow(
            frame: CGRect(x: 100, y: 100, width: 600, height: 400))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)

        gateway.resetLivenessProbes()
        controller.handle(slot: .topRight)

        XCTAssertEqual(
            gateway.livenessProbes.count, 1,
            "one tiled record, not every adopted window")
    }

    func testUntileAllProbesEachTiledRecordOnce() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.resetLivenessProbes()

        controller.untileAll()

        XCTAssertEqual(gateway.livenessProbes.count, 1, "one prune, not two")
    }

    func testUntileProbesEachTiledRecordOnce() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        gateway.resetLivenessProbes()

        controller.untile(window: id)

        XCTAssertEqual(gateway.livenessProbes.count, 1, "one prune, not two")
    }

    func testTileHereProbesEachTiledRecordOnce() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        let other = gateway.addWindow(
            frame: CGRect(x: 900, y: 0, width: 400, height: 300))
        gateway.focused = other
        gateway.resetLivenessProbes()

        controller.handleTileHere(window: id)

        XCTAssertEqual(gateway.livenessProbes.count, 1, "one prune, not two")
    }

    // MARK: Convergence verification (silent ignores)

    func testConvergedWriteSurvivesVerification() {
        // The app applies the write (echo tick converges): the late
        // check sees a settled entry and leaves the tile alone.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        let tiledFrame = gateway.frame(of: handle)!
        gateway.simulateChange(handle, to: tiledFrame) // echo converges
        XCTAssertFalse(verifyFires.isEmpty, "placements schedule a check")

        verifyFires.last?()

        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        XCTAssertNil(canvas.error)
    }

    /// The fake can deliver the app's echo as part of the write, so a
    /// test exercises the whole write -> echo -> late-check loop without
    /// hand-driving an intermediate frame.
    func testAHarnessEchoSettlesThePlacementWithoutASecondWrite() {
        gateway.echoesWrites = true
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        XCTAssertEqual(
            gateway.writes.filter { $0.handle == handle }.count, 1,
            "one placement write, echoed by the fake")

        verifyFires.last?()

        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        XCTAssertNil(canvas.error)
    }

    func testSilentIgnoreRollsBackAtVerification() {
        // The gateway reports success but the app never moves: total AX
        // silence past the check, so the tile rolls back exactly like a
        // refused write: slot released, standard refusal surfaced.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        gateway.silentIgnore.insert(handle)
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft, "commits at write time")

        verifyFires.last?()

        XCTAssertNil(canvas.state.slot(of: 1), "rolled back like a refusal")
        XCTAssertNotNil(canvas.error)
    }

    func testUserDragBeforeVerificationLeavesTheWindowAlone() {
        // The app produces frames (user grabbed the window mid-flight):
        // inconclusive, never a rollback: a takeover is activity, not
        // an ignore.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        controller.handle(slot: .topLeft)
        var dragged = gateway.frame(of: handle)!
        dragged.origin.x += 200
        dragged.origin.y += 200
        gateway.simulateChange(handle, to: dragged) // escapes: takeover

        verifyFires.last?()

        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        XCTAssertNil(canvas.error)
    }

    func testNewerPlacementSupersedesItsVerification() {
        // A second placement cancels the first check. A move of an
        // already-tiled requester is not a first placement, so the safe
        // late check is none at all: the superseded closure must judge
        // nothing rather than discard the window's new tile.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        gateway.silentIgnore.insert(handle)
        controller.handle(slot: .topLeft)
        XCTAssertEqual(verifyFires.count, 1)
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        controller.handle(slot: .topRight)
        XCTAssertEqual(verifyCancels, 1, "the first check was superseded")
        XCTAssertEqual(
            canvas.state.slot(of: 1), .topRight,
            "the second placement commits")
        verifyFires.last?()
        XCTAssertEqual(
            canvas.state.slot(of: 1), .topRight,
            "a superseded first-placement check cannot roll back the move")
    }

    func testAnExpandCancelsThePendingPlacementCheck() {
        // Tile a silently ignoring window (its placement check is
        // pending), then expand it. The expand write is a `.none` repair:
        // it supersedes the placement check. Firing the older closure must
        // judge nothing instead of untiling the window.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        gateway.silentIgnore.insert(handle)
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft)
        XCTAssertFalse(verifyFires.isEmpty)

        controller.handleExpandToggle()
        XCTAssertTrue(canvas.isExpanded(1))

        for fire in verifyFires { fire() }

        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft, "the tile survives")
        XCTAssertTrue(canvas.isExpanded(1), "the expansion survives")
    }

    func testAReassertSilentIgnoreDoesNotDiscardTheTile() {
        // A display change reasserts every occupant. Its writes are
        // repairs, not placements: an app that answers with silent
        // success must not schedule the placement rollback that would
        // untile a window the user still sees on its tile.
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        var resized = Self.screen
        resized = ScreenInfo(
            id: resized.id,
            frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
            visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
            name: resized.name,
            displayID: resized.displayID)
        harness.screens = [resized]
        harness.verifyFires.removeAll()
        gateway.silentIgnore.insert(handle)

        NotificationCenter.default.post(
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil)

        XCTAssertTrue(harness.verifyFires.isEmpty, "a repair schedules no placement check")
        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft, "the tile survives")
    }

    func testASwapWithOneSilentIgnoreKeepsBothWindowsTiled() {
        // A swap schedules no per-window discard. One participant's app
        // ignores its move; the other side must not be stranded by a
        // half-rollback that releases only the ignored window.
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = harness.addFocusedWindow(frame: CGRect(x: 900, y: 0, width: 800, height: 600))
        controller.handle(slot: .topRight)
        gateway.silentIgnore.insert(a)
        harness.verifyFires.removeAll()

        gateway.focused = b
        controller.handle(slot: .topLeft)

        XCTAssertEqual(canvas.state.slot(of: controller.registeredID(for: b)!), .topLeft)
        XCTAssertEqual(canvas.state.slot(of: controller.registeredID(for: a)!), .topRight)
        for fire in harness.verifyFires { fire() }
        XCTAssertEqual(
            canvas.state.slot(of: controller.registeredID(for: b)!), .topLeft,
            "the requester stays in the swapped tile")
        XCTAssertEqual(
            canvas.state.slot(of: controller.registeredID(for: a)!), .topRight,
            "the ignored displaced window stays tiled")
    }

    /// A swap's silent ignore is narrated as one plan, not rolled back
    /// per window: both participants stay tiled in their swapped slots.
    func testASwapSilentIgnoreNarratesWithoutDiscardingEitherSide() {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = harness.addFocusedWindow(frame: CGRect(x: 900, y: 0, width: 800, height: 600))
        controller.handle(slot: .topRight)
        gateway.silentIgnore.insert(a)
        harness.verifyFires.removeAll()
        var late: ActionReceipt?
        controller.onLateReceipt = { late = $0 }

        gateway.focused = b
        controller.handle(slot: .topLeft)
        for fire in harness.verifyFires { fire() }

        XCTAssertEqual(
            late?.announcement,
            "TestApp couldn't move: the app ignored the resize.",
            "the ignored participant is named")
        XCTAssertFalse(late?.performed ?? true)
        XCTAssertEqual(
            canvas.state.slot(of: controller.registeredID(for: b)!), .topLeft,
            "the requester keeps the swapped tile")
        XCTAssertEqual(
            canvas.state.slot(of: controller.registeredID(for: a)!), .topRight,
            "the ignored window is not discarded from its new tile")
    }

    /// A moved requester with a prior slot is a plan, not a first
    /// placement: a silent ignore is narrated and the new tile survives.
    func testAMovedRequesterSilentIgnoreIsNarratedWithoutADiscard() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.silentIgnore.insert(handle)
        harness.verifyFires.removeAll()
        var late: ActionReceipt?
        controller.onLateReceipt = { late = $0 }

        controller.handle(slot: .topRight)
        for fire in harness.verifyFires { fire() }

        XCTAssertEqual(
            late?.announcement,
            "TestApp couldn't move: the app ignored the resize.")
        XCTAssertEqual(
            canvas.state.slot(of: controller.registeredID(for: handle)!),
            .topRight,
            "the moved window keeps the slot the event committed")
        XCTAssertEqual(
            canvas.error, late?.announcement,
            "the canvas carries the same sentence as the receipt")
    }

    func testInertSlotKeyChangesNothingAndNamesItsLayout() {
        let handle = harness.addFocusedWindow()
        controller.handleSwitchLayout(to: .quarters)
        controller.handle(slotKey: .topLeft)
        let before = canvas.state
        let id = controller.registeredID(for: handle)

        let receipt = controller.handle(slotKey: .topMiddle)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement,
            "“Top Middle” has no slot in Quarters. It belongs to Sixths. "
                + "Switch to Sixths from the Tiled menu.",
            "no live provider in this harness, so the menu path is the fallback")
        XCTAssertEqual(canvas.state, before, "an inert key changes no occupancy or layout")
        XCTAssertEqual(controller.registeredID(for: handle), id, "the key claims no window")
        XCTAssertEqual(canvas.notice, receipt.announcement, "the sentence is the canvas notice")
    }

    /// A manage row can outlive the window's tile (the menu was built,
    /// then the window was untiled). "Here" has no slot to place the
    /// focused window into, so it answers once instead of guessing one.
    func testTileHereOnAWindowNoLongerTiledAnswersInsteadOfGuessing() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        XCTAssertTrue(controller.untile(window: id).performed)
        gateway.clearWrites()

        let receipt = controller.handleTileHere(window: id)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement, MenuText.tileHereNoLongerTiledAnnouncement())
        XCTAssertEqual(receipt.notice, receipt.announcement)
        XCTAssertTrue(gateway.writes.isEmpty, "the refusal writes nothing")
    }

    func testSwitchLayoutWithNoFocusedWindowSwitchesTheEmptyCanvas() {
        XCTAssertNil(gateway.focused)

        let receipt = controller.handleSwitchLayout()

        XCTAssertTrue(receipt.performed)
        XCTAssertEqual(receipt.announcement, "Switched to Sixths.")
        XCTAssertEqual(canvas.state.layout, .sixths)
    }

    func testUntileBeforeVerificationCancelsTheCheck() {
        // The window is untiled before its check fires: the forget path
        // cancels, so the late fire is a safe no-op, not a stray error.
        let handle = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = handle
        gateway.silentIgnore.insert(handle)
        controller.handle(slot: .topLeft)
        controller.untile(window: 1)
        XCTAssertTrue(canvas.state.occupants.isEmpty)

        verifyFires.last?()

        XCTAssertTrue(canvas.state.occupants.isEmpty)
        XCTAssertNil(canvas.error)
    }

    func testLateRollbackWithAnEarlierCanvasErrorKeepsOneStory() {
        // Safari's placement draws AX silence; before its verification
        // fires, Mail's placement is refused, leaving Mail's error on the
        // canvas. The late rollback must still speak about Safari: the
        // receipt's notice may not borrow Mail's error (which already has
        // its own menu row) while the announcement names Safari.
        let safari = gateway.addWindow(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600), appName: "Safari")
        gateway.focused = safari
        gateway.silentIgnore.insert(safari)
        controller.handle(slot: .topLeft)
        let safariVerification = verifyFires.last!

        let mail = gateway.addWindow(
            frame: CGRect(x: 900, y: 0, width: 800, height: 600), appName: "Mail")
        gateway.focused = mail
        gateway.refuseNextWrites(mail)
        controller.handle(slot: .topRight)
        XCTAssertEqual(
            canvas.error,
            "Mail couldn't be tiled: the app refused to resize it.",
            "a newer refusal owns the canvas error")

        var late: ActionReceipt?
        controller.onLateReceipt = { late = $0 }
        safariVerification()

        XCTAssertEqual(
            late?.notice, late?.announcement,
            "the menu notice and the spoken sentence are one story")
        XCTAssertEqual(
            late?.announcement,
            "Safari couldn't be tiled: the app refused to resize it.",
            "the late rollback names the window it rolled back")
        XCTAssertFalse(late?.performed ?? true)
        XCTAssertEqual(
            canvas.error,
            "Mail couldn't be tiled: the app refused to resize it.",
            "the newer error keeps its own row, never overwritten")
    }
}
