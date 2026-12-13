import XCTest
@testable import tiled

/// DragTracker through its own interface: echo suppression, edge-to-
/// splitter mapping against the canvas's visible frame, and the drag-end
/// decision it hands the coordinator. Driven by direct `handleChange`
/// calls. No controller, no AX; the loop tested where it lives. The
/// tracker computes no rect: the rect assertions live with the canvas.
final class DragTrackerTests: XCTestCase {
    private var gateway: FakeWindowGateway!
    /// The drag-end decisions the tracker emitted, in order.
    private var decisions: [DragTracker.DragDecision]!
    private var tracker: DragTracker!
    private var slots: [WindowID: Slot]!
    private var handles: [WindowID: WindowHandle]!
    private var occupants: [Slot: WindowID]!
    /// Injectable clock backing the tracker's echo timestamps.
    private var now = Date()
    /// Drag-end fires captured from the injectable scheduler (latest wins).
    private var dragEndFires: [() -> Void]!
    /// The splitter fractions the tracker reads and writes, standing in
    /// for the canvas that owns them in production.
    private var grids: [TilingSpaceKey: GridLayout] = [:]
    /// The canvas's stored visible frame the live splitter commit divides
    /// against. The tracker never resolves one from a window's geometry.
    private var visibleFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
    /// The display's full frame, menu bar and Dock included: the geometry
    /// a native fullscreen window covers. Zero until a test stages one.
    private var screenFrame = CGRect.zero
    /// The button state the resize-commit gate reads. Down by default so
    /// bare `handleChange` streams keep simulating hand drags; tests
    /// staging programmatic ticks set it false.
    private var isDown = true
    /// The Features switches the tracker's context reads live.
    private var dragOutEnabled = true
    private var edgeResizeEnabled = true
    /// The canvas's tile gap the provider serves. Zero is a flush canvas;
    /// the gap tests stage one of their own.
    private var windowGap: CGFloat = 0

    override func setUp() {
        super.setUp()
        gateway = FakeWindowGateway()
        decisions = []
        slots = [:]
        handles = [:]
        occupants = [:]
        now = Date()
        dragEndFires = []
        grids = [:]
        visibleFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        screenFrame = .zero
        isDown = true
        dragOutEnabled = true
        edgeResizeEnabled = true
        windowGap = 0
        tracker = configuredTracker()
    }

    /// The shared rig: every grid and visible frame is served from the
    /// test's stores, and every drag-end decision is recorded.
    private func configuredTracker() -> DragTracker {
        DragTracker(
            context: DragTracker.Context(
                slotOf: { [weak self] in self?.slots[$0] },
                occupants: { [weak self] in self?.occupants ?? [:] },
                now: { [weak self] in self?.now ?? Date() },
                isMouseDown: { [weak self] in self?.isDown ?? true },
                dragOutEnabled: { [weak self] in self?.dragOutEnabled ?? true },
                edgeResizeEnabled: {
                    [weak self] in self?.edgeResizeEnabled ?? true
                }),
            gridProvider: provider(),
            onDragEnd: { [weak self] in self?.decisions.append($0) },
            scheduleDragEnd: { [weak self] fire in
                self?.dragEndFires.append(fire)
                return {}
            })
    }

    /// A tracker wired like the shared one but with an injectable
    /// `liveFrameOf` (the seam the silent-convergence check reads).
    private func makeTracker(
        liveFrameOf: @escaping (WindowID) -> CGRect?
    ) -> DragTracker {
        DragTracker(
            context: DragTracker.Context(
                slotOf: { [weak self] in self?.slots[$0] },
                occupants: { [weak self] in self?.occupants ?? [:] },
                now: { [weak self] in self?.now ?? Date() },
                liveFrameOf: liveFrameOf,
                isMouseDown: { [weak self] in self?.isDown ?? true },
                dragOutEnabled: { [weak self] in self?.dragOutEnabled ?? true },
                edgeResizeEnabled: {
                    [weak self] in self?.edgeResizeEnabled ?? true
                }),
            gridProvider: provider(),
            onDragEnd: { [weak self] in self?.decisions.append($0) },
            scheduleDragEnd: { [weak self] fire in
                self?.dragEndFires.append(fire)
                return {}
            })
    }

    /// The grid store the tracker reads and writes through, standing in
    /// for the canvas provider production wires, plus the canvas's one
    /// stored visible frame.
    private func provider() -> DragTracker.GridProvider {
        DragTracker.GridProvider(
            grid: { [weak self] key in
                self?.grids[key ?? .displayless] ?? GridLayout()
            },
            setGrid: { [weak self] updated, key in
                self?.grids[key ?? .displayless] = updated
            },
            visibleFrame: { [weak self] _ in self?.visibleFrame ?? .zero },
            windowGap: { [weak self] _ in self?.windowGap ?? 0 },
            screenFrame: { [weak self] _ in self?.screenFrame ?? .zero })
    }

    /// The current splitter set the tracker moved.
    private func grid(_ key: TilingSpaceKey? = nil) -> GridLayout {
        grids[key ?? .displayless] ?? GridLayout()
    }

    private func tile(_ id: WindowID, _ slot: Slot, frame: CGRect) {
        tile(id, slot, frame: frame, tracker: tracker)
    }

    private func tile(
        _ id: WindowID, _ slot: Slot, frame: CGRect, tracker: DragTracker
    ) {
        handles[id] = gateway.addWindow(frame: frame)
        slots[id] = slot
        occupants[slot] = id
        tracker.markExpected(id, frame)
    }

    /// Seeds the diff baseline without an echo entry, so the next tick is
    /// classified live instead of swallowed as a converging write.
    private func armBaseline(_ id: WindowID, _ slot: Slot, frame: CGRect) {
        tile(id, slot, frame: frame)
        tracker.cancelExpected(id)
    }

    /// Streams a real edge drag: a close echo tick is swallowed, then the
    /// far frame escapes the tolerance radius and reaches the splitters.
    private func drag(_ id: WindowID, from frame: CGRect, to target: CGRect, tracker: DragTracker) {
        var echo = frame
        echo.size.width += min(8, abs(target.width - frame.width))
        tracker.handleChange(id: id, frame: echo)
        tracker.handleChange(id: id, frame: target)
    }

    /// Streams a title-bar drag after clearing the echo entry: tick 1
    /// seeds the diff baseline, ticks 2+ register as drag movement.
    private func dragTicks(_ id: WindowID, size: CGSize, to origins: [(CGFloat, CGFloat)]) {
        for (x, y) in origins {
            tracker.handleChange(id: id, frame: CGRect(origin: CGPoint(x: x, y: y), size: size))
        }
    }

    // MARK: Echo suppression

    func testConvergingTickIsSwallowed() {
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        var echo = CGRect(x: 0, y: 400, width: 500, height: 400)
        echo.origin.x += 10 // within tolerance on every edge
        tracker.handleChange(id: 1, frame: echo)

        XCTAssertTrue(decisions.isEmpty)
        XCTAssertTrue(dragEndFires.isEmpty, "the echo path is the only outcome that never schedules a drag end")
        XCTAssertEqual(grid(), GridLayout())
    }

    func testDivergingTickMovesSplitterAgainstTheCanvasFrame() {
        // Both windows sit in the canvas frame's own quarter tiles: an
        // edge drag divides the edge against the canvas's stored visible
        // frame (height 800), never the window's own geometry.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tile(2, .bottomLeft, frame: CGRect(x: 0, y: 0, width: 500, height: 400))

        // Converge first (like an animated write), then escape: the top
        // edge of BottomLeft drops to y=240.
        var first = CGRect(x: 0, y: 0, width: 500, height: 400)
        first.size.height += 8
        tracker.handleChange(id: 2, frame: first)
        tracker.handleChange(id: 2, frame: CGRect(x: 0, y: 0, width: 500, height: 240))

        // 240 / 800 = 0.3: the canvas frame's fraction, not the window's.
        XCTAssertEqual(grid().leftRowSplit, 0.3, accuracy: 0.001,
            "the dragged edge divides against the canvas frame")
    }

    func testResizingLeftTwoThirdsCentersItsHiddenDivider() {
        let tiled = GridLayout().rect(for: .sixthsLeftTwoThirds, in: visibleFrame)
        tile(1, .sixthsLeftTwoThirds, frame: tiled)

        var resized = tiled
        resized.size.width = 0.78 * visibleFrame.width
        drag(1, from: tiled, to: resized, tracker: tracker)

        XCTAssertEqual(
            grid().sixthsRightSplit, 0.78, accuracy: 0.001,
            "the dragged edge lands where the user put it")
        XCTAssertEqual(
            grid().sixthsLeftSplit, 0.39, accuracy: 0.001,
            "the hidden divider bisects the resized two-thirds window")
    }

    func testResizingRightTwoThirdsCentersItsHiddenDivider() {
        let tiled = GridLayout().rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        tile(1, .sixthsRightTwoThirds, frame: tiled)

        var resized = tiled
        resized.origin.x = 0.22 * visibleFrame.width
        resized.size.width = visibleFrame.maxX - resized.minX
        drag(1, from: tiled, to: resized, tracker: tracker)

        XCTAssertEqual(grid().sixthsLeftSplit, 0.22, accuracy: 0.001)
        XCTAssertEqual(
            grid().sixthsRightSplit, 0.61, accuracy: 0.001,
            "the hidden divider bisects the resized right two-thirds window")
    }

    func testResizingTheAdjacentThirdAlsoCentersTheTwoThirdsHiddenDivider() {
        // The third's edge and the two-thirds window's edge are the same
        // splitter; grabbing either one resizes both windows and must keep
        // the two-thirds window's hidden divider centered.
        let leftTwo = GridLayout().rect(for: .sixthsLeftTwoThirds, in: visibleFrame)
        let rightThird = GridLayout().rect(for: .sixthRight, in: visibleFrame)
        tile(1, .sixthsLeftTwoThirds, frame: leftTwo)
        tile(2, .sixthRight, frame: rightThird)

        var resized = rightThird
        resized.origin.x = 0.7 * visibleFrame.width
        resized.size.width = visibleFrame.maxX - resized.minX
        drag(2, from: rightThird, to: resized, tracker: tracker)

        XCTAssertEqual(grid().sixthsRightSplit, 0.7, accuracy: 0.001)
        XCTAssertEqual(
            grid().sixthsLeftSplit, 0.35, accuracy: 0.001,
            "the two-thirds window still reads as two equal thirds")
    }

    func testCornerDragMovesTwoBoundariesInOneChange() {
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        // Echo tick first (swallowed), then a corner drag: the right edge
        // moves to 600 (columnSplit) and the bottom edge to 300
        // (leftRowSplit) in a single change; both boundaries must update.
        var echo = CGRect(x: 0, y: 400, width: 500, height: 400)
        echo.size.width += 8
        tracker.handleChange(id: 1, frame: echo)
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 300, width: 600, height: 500))

        XCTAssertEqual(grid().columnSplit, 0.6, accuracy: 0.001,
            "right edge at 600/1000")
        XCTAssertEqual(grid().leftRowSplit, 0.375, accuracy: 0.001,
            "bottom edge at 300/800")
    }

    func testOriginOnlyMoveTracksDragWithoutMovingSplitter() {
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.forget(1)

        // Same size, shifted origin across two ticks: a title-bar move.
        // The first tick seeds the baseline (no echo entry after forget).
        tracker.handleChange(id: 1, frame: CGRect(x: 50, y: 450, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 100, y: 500, width: 500, height: 400))

        // Drag tracking never touches the grid and decides nothing until
        // the drag end fires.
        XCTAssertEqual(grid(), GridLayout())
        XCTAssertTrue(decisions.isEmpty)
        XCTAssertFalse(dragEndFires.isEmpty, "move ticks schedule a drag end")
    }

    func testUntrackedWindowIsIgnored() {
        tracker.handleChange(id: 99, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertTrue(decisions.isEmpty)
        XCTAssertTrue(dragEndFires.isEmpty, "no drag is tracked, so no drag end is scheduled")
        XCTAssertEqual(grid(), GridLayout(), "the grid is untouched")
    }

    // MARK: Drag-end decisions

    /// The Features switch can turn drag-out off without changing the
    /// drag gesture itself: a long title-bar drag still tracks, then
    /// snaps back at the release instead of releasing the slot.
    func testDragOutDisabledTurnsALongTitleBarDragIntoASnapback() {
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled)
        now += TimeInterval(5)
        dragOutEnabled = false

        tracker.mousePressed(at: CGPoint(x: 250, y: 790))
        tracker.mouseDragged()
        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))
        tracker.mouseLifted()

        XCTAssertEqual(
            decisions, [.snapback(1)],
            "a disabled drag-out never releases the slot")
    }

    /// The shared-edge switch stops the live splitter commit but keeps the
    /// mouse-up reassert: the stored split wins and the dragged window
    /// snaps back under it.
    func testEdgeResizeDisabledCommitsNoSplitterButStillReasserts() {
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        armBaseline(1, .topLeft, frame: tiled)
        edgeResizeEnabled = false
        tracker.mousePressed(at: CGPoint(x: 250, y: 400)) // the bottom edge
        tracker.mouseDragged()

        tracker.handleChange(
            id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 320))

        XCTAssertEqual(
            grid(), GridLayout(),
            "a disabled resize commits no splitter fraction")
        tracker.mouseLifted()
        XCTAssertEqual(
            decisions, [.resize(1)],
            "the release still reasserts, and the controller snaps to the stored grid")
    }

    func testEdgeDragEmitsResizeOnMouseUp() {
        // The tracker decides only: an edge drag commits the splitter
        // live, then names the window on mouse-up. It computes no rect
        // and schedules no write.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tile(2, .bottomLeft, frame: CGRect(x: 0, y: 0, width: 500, height: 400))

        drag(2, from: CGRect(x: 0, y: 0, width: 500, height: 400),
             to: CGRect(x: 0, y: 0, width: 500, height: 240), tracker: tracker)
        XCTAssertEqual(grid().leftRowSplit, 0.3, accuracy: 0.001)
        XCTAssertTrue(decisions.isEmpty, "an edge drag decides nothing until mouse-up")

        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.resize(2)])
    }

    /// A gapped canvas: the edge the user drags sits half a gap inside the
    /// splitter it rides, so the commit must add that half back. Without
    /// it every gapped drag would store a fraction half a gap short and
    /// the tiles would creep towards each other as the gap grew.
    func testAGappedEdgeCommitsTheSplitterBehindItsInset() {
        windowGap = 20 // half a gap: 10 points towards a splitter, 20 to a screen edge
        // The left third on a gapped canvas: 20pt in from the screen's
        // left edge, and its right edge 10pt short of the 1/3 splitter.
        let leftThird = CGRect(x: 20, y: 20, width: 1000.0 / 3.0 - 30, height: 760)
        tile(1, .sixthLeft, frame: leftThird)
        XCTAssertEqual(
            leftThird.maxX + 10, 1000.0 / 3.0, accuracy: 0.5,
            "the tile's edge is one half gap inside the splitter")

        // The hand takes that edge out to x=400. The splitter belongs at
        // 400 + half the gap = 410, so the stored fraction is 0.41, not
        // the window's own 0.4.
        drag(1, from: leftThird,
             to: CGRect(x: 20, y: 20, width: 380, height: 760), tracker: tracker)

        XCTAssertEqual(
            grid().sixthsLeftSplit, 0.41, accuracy: 0.001,
            "the splitter sits half a gap beyond the window edge the drag landed on")
    }

    func testMarkingAnExpectedWriteKeepsThePendingEdgeReassert() {
        // Marking an expected write happens before the gateway answers.
        // The write may be refused, so the mark alone must not discard
        // the edge drag the user is still owed on mouse-up.
        let tiled = GridLayout().rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        tile(1, .sixthsRightTwoThirds, frame: tiled)

        var resized = tiled
        resized.size.height -= 100
        drag(1, from: tiled, to: resized, tracker: tracker)
        XCTAssertTrue(decisions.isEmpty, "the edge drag is pending until mouse-up")

        tracker.markExpected(1, visibleFrame)
        tracker.mouseLifted()

        XCTAssertEqual(
            decisions, [.resize(1)],
            "marking a write is not proof it landed: the edge drag stays pending")
    }

    func testClearingAPendingReassertDiscardsTheEdgeDrag() {
        // A landed expand or collapse supersedes the edge drag that never
        // reached mouse-up: the next release must not reconcile the
        // splitters from the frame that action replaced.
        let tiled = GridLayout().rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        tile(1, .sixthsRightTwoThirds, frame: tiled)

        var resized = tiled
        resized.size.height -= 100
        drag(1, from: tiled, to: resized, tracker: tracker)
        XCTAssertTrue(decisions.isEmpty, "the edge drag is pending until mouse-up")

        tracker.clearPendingReassert(1)
        tracker.mouseLifted()

        XCTAssertTrue(
            decisions.isEmpty,
            "a landed expand or collapse supersedes the edge drag")
    }

    func testScreenEdgeDragEmitsResizeOnMouseUp() {
        // Screen edges are fixed, not splitters: the drag commits no
        // fraction, but the release still owes the canvas a reassert or
        // the edge stays wherever the user let go. Regression: the
        // pending mark rode on a splitter update alone, so a pure
        // screen-edge drag decided nothing and never snapped back.
        let tiled = GridLayout().rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        tile(1, .sixthsRightTwoThirds, frame: tiled)

        // The top edge is the screen's top edge; dragging it down moves
        // no movable edge.
        var resized = tiled
        resized.size.height -= 100
        drag(1, from: tiled, to: resized, tracker: tracker)

        XCTAssertEqual(grid(), GridLayout(), "a screen edge maps to no splitter")
        XCTAssertTrue(decisions.isEmpty, "an edge drag decides nothing until mouse-up")

        tracker.mouseLifted()

        XCTAssertEqual(
            decisions, [.resize(1)],
            "the release names the window so the canvas can snap the fixed edge back")
    }

    func testOverriddenSettleIsReissued() {
        // The reassert write can lose a race with the app's own resize
        // session: the session ends AFTER the write and re-posts the
        // gesture's final frame over it (observed live: the write is not
        // refused, the frame just reverts). The tracker sees that tick
        // and must re-issue the settle — the session has now ended, so
        // the second write sticks. One shot: the repair itself is not
        // armed again.
        let tiled = GridLayout().rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        tile(1, .sixthsRightTwoThirds, frame: tiled)

        var resized = tiled
        resized.size.height -= 100
        drag(1, from: tiled, to: resized, tracker: tracker)
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)])

        // The coordinator's write (FrameWriter marks every expected
        // write), then the app's session-end frame re-reporting the
        // gesture geometry. One sighting is not proof (a departing
        // animation matches the gesture frame on its first step); a
        // repeated sighting is.
        tracker.markExpected(1, tiled)
        tracker.handleChange(id: 1, frame: resized)
        XCTAssertEqual(
            decisions, [.resize(1)],
            "one sighting is not yet an override")

        // A second, genuinely new frame near the gesture geometry: a
        // duplicated notification of one app change is not two sightings.
        tracker.handleChange(id: 1, frame: resized.offsetBy(dx: 2, dy: 0))
        XCTAssertEqual(
            decisions, [.resize(1), .snapback(1)],
            "the overridden settle is re-issued as a grid re-write")

        // The repair's own write, then repeated override ticks: nothing
        // re-issues again (the arm is consumed).
        tracker.markExpected(1, tiled)
        tracker.handleChange(id: 1, frame: resized)
        tracker.handleChange(id: 1, frame: resized)

        XCTAssertEqual(
            decisions, [.resize(1), .snapback(1)],
            "the repair is one shot")
    }

    func testASettleOverrideCanRestartAfterAnEchoConvergingFrame() {
        // The departing-animation guard must not poison the arm forever:
        // after a close match, a non-close frame resets the sighting run
        // (the animation moved on), and a later session-end revert to the
        // same gesture frame must start a fresh run. The reset used to keep
        // the old last-sighted frame, so the new run's first close tick was
        // swallowed as a duplicate and its second could only count one
        // sighting: the stuck session was never re-issued.
        let tiled = GridLayout().rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        tile(1, .sixthsRightTwoThirds, frame: tiled)

        var gesture = tiled
        gesture.size.height -= 100
        drag(1, from: tiled, to: gesture, tracker: tracker)
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)])

        tracker.markExpected(1, tiled)

        // The departing animation's first match at the gesture frame.
        tracker.handleChange(id: 1, frame: gesture)
        XCTAssertEqual(decisions, [.resize(1)], "one sighting is not proof")

        // A frame that converges on the echo instead (same distance from
        // the write, but not a match of the gesture): the run resets.
        tracker.handleChange(id: 1, frame: tiled.offsetBy(dx: 50, dy: 0))
        XCTAssertEqual(decisions, [.resize(1)], "the animation moved on")

        // The app's session really reverts to the gesture frame. Its first
        // close tick repeats the pre-reset frame and must count again; the
        // second, distinct close frame proves the override.
        tracker.handleChange(id: 1, frame: gesture)
        XCTAssertEqual(
            decisions, [.resize(1)],
            "the restarted run needs its second sighting")
        tracker.handleChange(id: 1, frame: gesture.offsetBy(dx: 2, dy: 0))

        XCTAssertEqual(
            decisions, [.resize(1), .snapback(1)],
            "the restarted sighting run re-issues the settle")
    }

    func testSubNoiseFinalTickKeepsATitleBarDragAlive() {
        // A 1pt tick in a title-bar drag classifies as shape-less and
        // takes the conservative resize fallback. It must not clear the
        // drag: the mouse-up would then find nothing to decide and the
        // window would stay dropped over its still-occupied slot.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        // The press sits inside the frame the drag's first tracked tick
        // leaves behind: the first tick only seeds the baseline.
        tracker.mousePressed(at: CGPoint(x: 70, y: 470))
        dragTicks(
            1, size: CGSize(width: 500, height: 400),
            to: [(60, 460), (120, 520)])

        tracker.handleChange(
            id: 1, frame: CGRect(x: 121, y: 521, width: 500, height: 400))
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.untile(1)], "the drop still decides")
    }

    func testMouseUpDecidesALiveDragBeforeReassertingIt() {
        // The coordinator's reassert writes every occupant, and
        // FrameWriter marks the write expected, which drops the dragged
        // window's in-flight drag. If mouse-up reasserts the pending edge
        // first, the drag-out is lost and the splitters reconcile from the
        // drop. Model that synchronous write here.
        var liveTracker: DragTracker!
        var liveDecisions: [DragTracker.DragDecision] = []
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        liveTracker = DragTracker(
            context: DragTracker.Context(
                slotOf: { [weak self] in self?.slots[$0] },
                occupants: { [weak self] in self?.occupants ?? [:] },
                now: { [weak self] in self?.now ?? Date() }),
            gridProvider: provider(),
            onDragEnd: { decision in
                liveDecisions.append(decision)
                if case .resize(let id) = decision {
                    liveTracker.markExpected(id, tiled)
                }
            },
            scheduleDragEnd: { [weak self] fire in
                self?.dragEndFires.append(fire)
                return {}
            })
        tracker = liveTracker
        tile(1, .topLeft, frame: tiled)

        var widened = tiled
        widened.size.width += 100
        drag(1, from: tiled, to: widened, tracker: liveTracker)
        XCTAssertTrue(liveDecisions.isEmpty, "the edge drag is pending")

        liveTracker.mousePressed(at: CGPoint(x: 10, y: 410))
        dragTicks(
            1, size: widened.size,
            to: [(60, 460), (120, 520)])
        liveTracker.mouseLifted()

        XCTAssertEqual(
            liveDecisions, [.untile(1)],
            "the live drop decides; the pending reassert is dropped with it")
    }

    func testPendingReassertOnOneWindowDoesNotEraseAnotherWindowsLiveDrag() {
        // Window 1 has a pending edge reassert (a trailing tick re-armed
        // it after its own drag ended); window 2 is in a live title-bar
        // drag past the untile distance. A reassert of window 1 writes
        // every occupant of the canvas, including window 2, and the
        // write's echo clears window 2's drag state. If the pending loop
        // runs first, window 2's endDrag finds no drag and its drop is
        // erased: it snaps back into its tile instead of untiling. The
        // drop owns the gesture, so the live drag must be decided first.
        var liveTracker: DragTracker!
        var liveDecisions: [DragTracker.DragDecision] = []
        let aFrame = CGRect(x: 0, y: 0, width: 500, height: 400)
        let bFrame = CGRect(x: 0, y: 400, width: 500, height: 400)
        liveTracker = DragTracker(
            context: DragTracker.Context(
                slotOf: { [weak self] in self?.slots[$0] },
                occupants: { [weak self] in self?.occupants ?? [:] },
                now: { [weak self] in self?.now ?? Date() }),
            gridProvider: provider(),
            onDragEnd: { decision in
                liveDecisions.append(decision)
                if case .resize = decision {
                    // Model the coordinator's synchronous reassert write:
                    // every occupant of the canvas is marked expected,
                    // which clears any in-flight drag for it.
                    liveTracker.markExpected(1, aFrame)
                    liveTracker.markExpected(2, bFrame)
                }
            },
            scheduleDragEnd: { [weak self] fire in
                self?.dragEndFires.append(fire)
                return {}
            })
        tracker = liveTracker
        tile(1, .bottomLeft, frame: aFrame)
        tile(2, .topLeft, frame: bFrame)

        // Window 1's edge drag arms a pending reassert, then ends.
        drag(
            1, from: aFrame,
            to: CGRect(x: 0, y: 0, width: 500, height: 320),
            tracker: liveTracker)
        XCTAssertTrue(liveDecisions.isEmpty, "window 1's reassert waits for the release")

        // Window 2's title-bar drag is live at the release: a hand press
        // inside its start frame and two moved ticks past untile distance.
        liveTracker.forget(2)
        liveTracker.mousePressed(at: CGPoint(x: 250, y: 600))
        dragTicks(
            2, size: bFrame.size,
            to: [(0, 400), (40, 440), (100, 500)])

        liveTracker.mouseLifted()

        XCTAssertEqual(
            liveDecisions, [.untile(2), .resize(1)],
            "window 2's drop is decided before window 1's reassert can erase it")
    }

    func testSettledWriteRevertedByTheSessionIsReissued() {
        // The other order the race loses in, observed live: the write
        // APPLIES (its echo settles) and the app's own resize session
        // then reverts to the gesture frame a few ms later — a single
        // tick escaping the settled trail. That tick is the override;
        // the settle is re-issued.
        let tiled = GridLayout().rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        tile(1, .sixthsRightTwoThirds, frame: tiled)

        var resized = tiled
        resized.size.height -= 100
        drag(1, from: tiled, to: resized, tracker: tracker)
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)])

        // The write, then its close echo: the tracker reads the settle
        // as taken (consumed).
        tracker.markExpected(1, tiled)
        tracker.handleChange(id: 1, frame: tiled)
        XCTAssertEqual(decisions, [.resize(1)])

        // The app's finale reverts to the gesture frame: escape from the
        // settled trail, straight back to where the drag left it.
        tracker.handleChange(id: 1, frame: resized)

        XCTAssertEqual(
            decisions, [.resize(1), .snapback(1)],
            "a settled write the session reverts is re-issued as a grid re-write")
    }

    func testMouseUpWithoutPendingResizeDecidesNothing() {
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        tracker.mouseLifted()

        XCTAssertTrue(decisions.isEmpty, "a click commits nothing on its own")
    }

    func testTwoWindowsEdgeDraggingOnOneCanvasBothReassertOnMouseUp() {
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tile(2, .bottomLeft, frame: CGRect(origin: .zero, size: size))

        drag(1, from: CGRect(origin: CGPoint(x: 0, y: 400), size: size),
             to: CGRect(x: 0, y: 400, width: 500, height: 320), tracker: tracker)
        drag(2, from: CGRect(origin: .zero, size: size),
             to: CGRect(x: 0, y: 0, width: 500, height: 320), tracker: tracker)
        tracker.mouseLifted()

        XCTAssertEqual(
            decisions, [.resize(1), .resize(2)],
            "each window's achieved frame reconciles, not only the last drag")
    }

    func testTrailingTickAfterMouseUpDecidesAgainOnTheNextMouseUp() {
        // AX can stream the drag's final frame after the mouse-up fired:
        // that tick re-arms the pending resize (splitter already moved),
        // and the next mouse-up anywhere decides again. Documented
        // residual: one stale neighbor layout between the trailing tick
        // and the next click.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tile(2, .bottomLeft, frame: CGRect(x: 0, y: 0, width: 500, height: 400))

        drag(2, from: CGRect(x: 0, y: 0, width: 500, height: 400),
             to: CGRect(x: 0, y: 0, width: 500, height: 320), tracker: tracker)
        let firstSplit = grid().leftRowSplit
        XCTAssertNotEqual(firstSplit, 0.5)
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(2)])

        // The drag's final frame trails the mouse-up: a new splitter
        // fraction, no decision of its own.
        tracker.handleChange(id: 2, frame: CGRect(x: 0, y: 0, width: 500, height: 240))
        XCTAssertNotEqual(
            grid().leftRowSplit, firstSplit,
            "the trailing tick moved the splitter further")
        XCTAssertEqual(
            decisions, [.resize(2)],
            "the trailing tick waits for the next mouse-up")

        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(2), .resize(2)], "the next mouse-up commits the trailing tick")
    }

    func testShortDragEmitsSnapback() {
        let size = CGSize(width: 500, height: 400)
        let tileRect = CGRect(origin: CGPoint(x: 0, y: 400), size: size)
        tile(1, .topLeft, frame: tileRect)
        tracker.forget(1)

        dragTicks(1, size: size, to: [(0, 400), (10, 410), (15, 415)])
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()

        XCTAssertEqual(decisions, [.snapback(1)], "a short title-bar drag snaps back")
    }

    func testDragPastUntileDistanceEmitsUntile() {
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        dragTicks(1, size: size, to: [(0, 400), (40, 440), (100, 500)])
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()

        XCTAssertEqual(decisions, [.untile(1)], "drag distance ~141pt crosses the untile distance")
    }

    func testMouseUpEndsAnInProgressTitleBarDragImmediately() {
        // The reported lag: dragging a tiled window out of its tile (far
        // enough to untile, even out of its Space) left the slot occupied
        // and the neighbours un-reflowed for ~1s after the drop, because
        // the untile waited for the 0.5s move-silence debounce. The
        // mouse-up must end an in-progress title-bar drag the way it ends
        // an edge drag.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        dragTicks(1, size: size, to: [(0, 400), (40, 440), (100, 500)])
        XCTAssertTrue(decisions.isEmpty, "streaming ticks decide nothing on their own")

        tracker.mouseLifted()

        XCTAssertEqual(
            decisions, [.untile(1)],
            "the mouse-up decides the title-bar drag immediately, no debounce")
    }

    func testMouseUpEndsAShortTitleBarDragWithSnapback() {
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        dragTicks(1, size: size, to: [(0, 400), (10, 410), (15, 415)])
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.snapback(1)], "a short drag snaps back at mouse-up")
    }

    func testTrailingTickAfterTitleBarMouseUpWaitsForTheNextMouseUpOrDebounce() {
        // AX can stream the drag's final frame after the mouse-up: the
        // tracker re-tracks it and the next mouse-up (or the fallback
        // debounce) decides, mirroring the resize path's documented
        // residual. That trailing tick did not begin under the held
        // button — the drag-out already ended — so the next click snaps it
        // back instead of treating the far frame as another drag.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        dragTicks(1, size: size, to: [(0, 400), (40, 440), (100, 500)])
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.untile(1)])

        // The final frame trails the mouse-up, far from the drop: a new
        // drag the tracker re-tracks, deciding nothing on its own.
        tracker.handleChange(id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))
        XCTAssertEqual(
            decisions, [.untile(1)],
            "a trailing tick after the mouse-up does not decide on its own")

        tracker.mouseLifted()
        XCTAssertEqual(
            decisions, [.untile(1), .snapback(1)],
            "the next mouse-up decides the trailing tick; it began with no button "
                + "held, so it is a programmatic jump and snaps back")
    }

    // MARK: A fast drag's drop tick trails the physical release

    /// Stages the live-observed fast-drag ordering: the window is tiled
    /// and its placement echo settled, the hand presses and moves, the
    /// physical release fires with no AX frame tick yet, and only then the
    /// whole coalesced drag arrives as one far tick (measured ~4-21ms after
    /// the release on macOS 26).
    private func fastDragRelease() {
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled) // the placement echo settles
        now += TimeInterval(5) // the user comes back after the settle window

        tracker.mousePressed(at: CGPoint(x: 250, y: 790)) // on the title bar
        tracker.mouseDragged() // the pointer moved with the button down
        tracker.mouseLifted() // the release: no AX frame tick has arrived
    }

    func testLateCoalescedTickAfterTheMouseUpUntilesWhereDropped() {
        // The reported bug: a genuinely fast drag past the untile
        // distance snapped back into its tile, while a slow drag untiled.
        // The whole drag coalesces in AX to one far tick that lands after
        // the physical mouse-up. The release has no drag state to decide,
        // so that tick used to read as a one-tick programmatic jump and
        // its debounce snapped the window back. The release just made is
        // the hand evidence the trailing tick inherits.
        fastDragRelease()
        XCTAssertTrue(decisions.isEmpty, "the release alone decides nothing")

        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))

        XCTAssertEqual(
            decisions, [.untile(1)],
            "the coalesced tick that trails the release is the drag's drop, not a programmatic jump")
    }

    func testADuplicateMouseUpKeepsTheTrailingRelease() {
        // Live-observed: a title-bar gesture's release reaches the global
        // monitors twice (the drag session's release and a second
        // leftMouseUp a few milliseconds later). The second call carries no
        // press evidence and must not clear the permit the first recorded,
        // or the trailing drop tick snaps back again.
        fastDragRelease()
        tracker.mouseLifted() // the platform's duplicate release

        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))

        XCTAssertEqual(
            decisions, [.untile(1)],
            "a duplicate mouse-up does not erase the release the drag's tick claims")
    }

    func testAnEdgeDragReleaseArmsNoTrailingPermit() {
        // A resize gesture ends with the pointer moved and the press inside
        // the window's frame, but it is not a title-bar drag. Its release
        // must not authorize a later programmatic translation of that
        // window as a drag-out: the edge drag owns the gesture and its
        // splitter reassert.
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        armBaseline(1, .topLeft, frame: tiled)
        tracker.mousePressed(at: CGPoint(x: 250, y: 400)) // the bottom edge
        tracker.mouseDragged()

        // Drag the bottom edge up: commits the row splitter and arms the
        // pending resize reassert.
        tracker.handleChange(
            id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 320))
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)], "the edge drag's release reasserts")

        // Within the release window the app translates the window
        // programmatically. The press point sits inside its frame, but the
        // release belonged to the edge drag, so this is no drag-out.
        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 320))

        XCTAssertEqual(
            decisions, [.resize(1)],
            "an edge drag's release must not decide a programmatic translation")
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.resize(1), .snapback(1)])
    }

    func testATrailingTickJustInsideTheReleaseWindowClaimsTheDrag() {
        // The release permit's boundary: 240ms after the release still
        // claims it (the live tail arrives within ~20ms).
        fastDragRelease()
        now += 0.24

        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))

        XCTAssertEqual(decisions, [.untile(1)], "inside the release window the tick claims the drop")
    }

    func testATrailingTickJustOutsideTheReleaseWindowDoesNotClaim() {
        // 260ms after the release is past the quarter-second permit: the
        // tick is an ordinary programmatic move and snaps back.
        fastDragRelease()
        now += 0.26

        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))

        XCTAssertTrue(decisions.isEmpty, "past the release window nothing is claimed")
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testATrailingTickJustShortOfTheUntileDistanceSnapsBack() {
        // 24pt is inside the untile distance: snap back like any mouse-up
        // decision would.
        fastDragRelease()

        tracker.handleChange(
            id: 1, frame: CGRect(x: 24, y: 400, width: 500, height: 400))

        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testATrailingTickJustPastTheUntileDistanceUntilse() {
        // 26pt is past the untile distance: the drop releases the slot.
        fastDragRelease()

        tracker.handleChange(
            id: 1, frame: CGRect(x: 26, y: 400, width: 500, height: 400))

        XCTAssertEqual(decisions, [.untile(1)])
    }

    func testShortHandDragAtReleaseWaitsForItsTrailingDropTick() {
        // Live-observed hybrid: a slow start emits one short pre-release
        // tick, then the fast finish's only tick lands after the release.
        // At the mouse-up the tracked frame still reads the start (the
        // window itself is already at the drop), so a decision now would
        // snap back a drop that visibly happened. The short decision waits
        // one beat for the trailing tick and reads the drop.
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled) // the placement echo settles
        now += TimeInterval(5)

        tracker.mousePressed(at: CGPoint(x: 250, y: 790)) // on the title bar
        tracker.mouseDragged()
        tracker.handleChange(
            id: 1, frame: CGRect(x: 10, y: 400, width: 500, height: 400))
        tracker.mouseLifted()
        tracker.mouseLifted() // the platform delivers a title-bar release twice
        XCTAssertTrue(decisions.isEmpty, "the short frame waits one beat for the drop tick")

        let scheduled = dragEndFires.count
        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))
        XCTAssertEqual(
            dragEndFires.count, scheduled,
            "the released gesture's trailing tick must not restart the move-silence debounce")
        XCTAssertTrue(decisions.isEmpty, "the trailing tick keeps the pending decision")

        dragEndFires.last?() // the release beat
        XCTAssertEqual(decisions, [.untile(1)], "the decision reads the drop the tick carried")
    }

    func testShortHandDragAtReleaseWithNoTrailingTickSnapsBackAfterTheBeat() {
        // A plain short drag: no trailing drop tick, so the beat decides
        // the short frame and the window goes back into its slot.
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled)
        now += TimeInterval(5)

        tracker.mousePressed(at: CGPoint(x: 250, y: 790))
        tracker.mouseDragged()
        tracker.handleChange(
            id: 1, frame: CGRect(x: 10, y: 400, width: 500, height: 400))
        tracker.mouseLifted()
        XCTAssertTrue(decisions.isEmpty, "the short drag waits its beat")

        dragEndFires.last?()
        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testANewPressDecidesThePendingShortDrag() {
        // A new press is a new gesture: the previous release's pending
        // decision must be made before the new hand replaces its evidence.
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled)
        now += TimeInterval(5)

        tracker.mousePressed(at: CGPoint(x: 250, y: 790))
        tracker.mouseDragged()
        tracker.handleChange(
            id: 1, frame: CGRect(x: 10, y: 400, width: 500, height: 400))
        tracker.mouseLifted()
        XCTAssertTrue(decisions.isEmpty)

        tracker.mousePressed(at: CGPoint(x: 900, y: 100)) // a new gesture

        XCTAssertEqual(
            decisions, [.snapback(1)],
            "the new press resolves the old drag before replacing its evidence")
    }

    func testAStaleReleaseBeatCannotDecideANewGesture() {
        // The release beat is a timer. Ending the drag it belongs to must
        // retire it, and a beat that fires anyway must not decide a new
        // gesture the user started on the same window in the meantime.
        var cancels = 0
        var fires: [() -> Void] = []
        tracker = DragTracker(
            context: DragTracker.Context(
                slotOf: { [weak self] in self?.slots[$0] },
                occupants: { [weak self] in self?.occupants ?? [:] },
                now: { [weak self] in self?.now ?? Date() },
                isMouseDown: { [weak self] in self?.isDown ?? true }),
            gridProvider: provider(),
            onDragEnd: { [weak self] in self?.decisions.append($0) },
            scheduleDragEnd: { fire in
                fires.append(fire)
                return { cancels += 1 }
            })

        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled)
        now += TimeInterval(5)

        tracker.mousePressed(at: CGPoint(x: 250, y: 790))
        tracker.mouseDragged()
        tracker.handleChange(
            id: 1, frame: CGRect(x: 10, y: 400, width: 500, height: 400))
        tracker.mouseLifted() // a short hand drag: its beat is pending
        let beat = fires.last
        let cancelsBeforeTheNewPress = cancels

        tracker.mousePressed(at: CGPoint(x: 900, y: 100)) // a new gesture flushes it
        XCTAssertEqual(decisions, [.snapback(1)])
        XCTAssertEqual(
            cancels, cancelsBeforeTheNewPress + 1,
            "the ended drag's pending beat is retired")

        // A new long drag on the same window; the retired beat firing late
        // must not decide this gesture.
        tracker.mouseDragged()
        tracker.handleChange(
            id: 1, frame: CGRect(x: 400, y: 800, width: 500, height: 400))
        beat?()

        XCTAssertEqual(decisions, [.snapback(1)], "a stale beat cannot decide a new gesture")
    }

    func testAProgrammaticShortDragAtReleaseDecidesImmediately() {
        // No hand press: a programmatic short move ending at a mouse-up
        // carries no trailing-drop expectation and decides now, keeping
        // the one-tick programmatic rule.
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled)
        now += TimeInterval(5)

        tracker.handleChange(
            id: 1, frame: CGRect(x: 10, y: 400, width: 500, height: 400))
        tracker.mouseLifted()

        XCTAssertEqual(
            decisions, [.snapback(1)],
            "a programmatic one-tick short move snaps back at the mouse-up")
    }

    func testLateCoalescedTickInsideTheUntileDistanceSnapsBack() {
        // The same trailing tick for a short drag: the drop decides as it
        // would have at a mouse-up, and a drag inside the untile distance
        // goes back into its slot.
        fastDragRelease()

        tracker.handleChange(
            id: 1, frame: CGRect(x: 10, y: 410, width: 500, height: 400))

        XCTAssertEqual(
            decisions, [.snapback(1)],
            "a trailing tick's short drop snaps back like any title-bar drag")
    }

    func testLateTickPastTheReleaseGraceIsNotHandEvidence() {
        // The release permit is short-lived: a programmatic jump long
        // after the click cannot borrow the gesture the click ended.
        fastDragRelease()
        now += 1

        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))

        XCTAssertTrue(
            decisions.isEmpty,
            "a tick past the release grace tracks as an ordinary move")
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()
        XCTAssertEqual(
            decisions, [.snapback(1)],
            "the ordinary two-tick programmatic rule decides it: one far tick snaps back")
    }

    func testAReleaseWithoutPointerMotionDoesNotAuthorizeALateTick() {
        // A click is not a drag: the pointer never moved with the button
        // down, so the release authorizes nothing and a programmatic jump
        // that follows still snaps back.
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled)
        now += TimeInterval(5)

        tracker.mousePressed(at: CGPoint(x: 250, y: 790))
        tracker.mouseLifted() // a click, not a drag

        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))

        XCTAssertTrue(decisions.isEmpty, "the click authorizes no trailing drag")
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testAPressAfterTheReleaseCancelsTheTrailingRelease() {
        // A new press is a new gesture: the previous release's evidence
        // cannot be claimed by a tick that arrives after the new press.
        fastDragRelease()
        tracker.mousePressed(at: CGPoint(x: 900, y: 100)) // elsewhere

        tracker.handleChange(
            id: 1, frame: CGRect(x: 300, y: 800, width: 500, height: 400))

        XCTAssertTrue(decisions.isEmpty, "the new press cancels the old release")
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testALateTickForAnotherWindowDoesNotBorrowTheRelease() {
        // The release's press point must fall inside the window the tick
        // moves, the same containment rule a held-button tick obeys. A
        // programmatic jump by a window the hand never pressed is not a
        // drag-out.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tile(2, .bottomLeft, frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 2, frame: CGRect(x: 0, y: 0, width: 500, height: 400))

        tracker.mousePressed(at: CGPoint(x: 250, y: 790)) // window 1's title bar
        tracker.mouseDragged()
        tracker.mouseLifted()

        // Window 2 jumps programmatically, far from its slot; the press
        // point is not inside window 2's frame.
        tracker.handleChange(
            id: 2, frame: CGRect(x: 400, y: 0, width: 500, height: 400))

        XCTAssertTrue(decisions.isEmpty, "window 2's jump is not the hand's drag")
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.snapback(2)])
    }

    func testAbsorbedSizeTickDuringTitleDragTracksAsAMove() {
        // Captured live: the app absorbed the placement write (its true
        // frame 559x505 vs the 560x509.5 target, no notification), then
        // the user's first title-drag tick arrived as (82, 510, 559, 505).
        // The 5.5pt size delta against the phantom baseline misread as an
        // edge drag and yanked sixthsLeftSplit by the full 82pt origin
        // delta — the reported "expand the tile". A hand on the title bar
        // translates the window; an edge grab pins the opposite edge. The
        // origin moved farther than the size: it is a move.
        tile(1, .sixthTopLeft, frame: CGRect(x: 0, y: 509.5, width: 560, height: 509.5))
        // The placement echo expires un-consumed: the app emitted nothing
        // for it (silent absorption), as on live AX.
        now += TimeInterval(4)
        tracker.mousePressed(at: CGPoint(x: 280, y: 760))

        tracker.handleChange(id: 1, frame: CGRect(x: 82, y: 510, width: 559, height: 505))

        XCTAssertEqual(
            grid(), GridLayout(),
            "an origin-dominant tick is a translation, never a splitter yank")

        // The drag tracks: the drop untiles.
        tracker.handleChange(id: 1, frame: CGRect(x: 200, y: 520, width: 559, height: 505))
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.untile(1)])
    }

    func testSizeDominantTickStillResizes() {
        // An edge grab pins the opposite edge: the size moves at least as
        // far as the origin. That stays a resize.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        // Close tick first (a fresh echo entry swallows the first tick by
        // design), then the grab: origin pinned, width grows 100.
        var echo = CGRect(x: 0, y: 400, width: 500, height: 400)
        echo.size.width += 8
        tracker.handleChange(id: 1, frame: echo)
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 600, height: 400))
        XCTAssertEqual(grid().columnSplit, 0.6, accuracy: 0.001)
    }

    func testAbsorbedTranslationPastTheNoiseBoundDoesNotYankASplitter() {
        // F23: the app silently absorbed the placement write by 50pt of
        // width, then the first title-bar tick translated the window
        // 100pt. The left edge moved 100 and the right edge moved 50 in the
        // same direction. A size-only gate reads 50 > 8 and moves the
        // column splitter by the absorbed width; the shape is a move.
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        now = now.addingTimeInterval(4) // silent absorption aged the echo out
        tracker.mousePressed(at: CGPoint(x: 250, y: 600))

        tracker.handleChange(
            id: 1, frame: CGRect(x: 100, y: 400, width: 450, height: 400))

        XCTAssertEqual(
            grid(), GridLayout(),
            "an app-absorbed size change is not a splitter drag")
        tracker.mouseLifted()
        XCTAssertEqual(
            decisions, [.untile(1)],
            "the first tick of a 100pt title-bar drag is a move, not a resize")
    }

    func testDriftyGrabWithOppositeEdgeJitterStillResizes() {
        // A hand on the right edge travels 20 while the left edge drifts 2
        // the same way. The opposite edge stays inside the noise bound, so
        // this is a grab, not a title-bar translation.
        armBaseline(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        tracker.handleChange(
            id: 1, frame: CGRect(x: 2, y: 400, width: 518, height: 400))

        XCTAssertEqual(
            grid().columnSplit, 0.52, accuracy: 0.001,
            "the dragged right edge lands where the hand put it")
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)])
    }

    func testCleanGrabStillResizes() {
        // One edge moves 20, the opposite stays pinned: a clean grab.
        armBaseline(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        tracker.handleChange(
            id: 1, frame: CGRect(x: 0, y: 400, width: 520, height: 400))

        XCTAssertEqual(grid().columnSplit, 0.52, accuracy: 0.001)
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)])
    }

    func testOpposingEdgeResizeStillResizes() {
        // Both horizontal edges moved beyond the noise bound in opposite
        // directions: the window is resized from both sides, not moved.
        armBaseline(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        tracker.handleChange(
            id: 1, frame: CGRect(x: -50, y: 400, width: 600, height: 400))

        XCTAssertEqual(grid().columnSplit, 0.55, accuracy: 0.001)
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)])
    }

    func testSingleFarJumpEmitsSnapback() {
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        // One far tick: a programmatic move, not a hand drag (hand drags
        // stream). It must snap back, never untile.
        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()

        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testSingleFarTickAtMouseUpUntiles() {
        // A fast hand drag coalesces in AX: the whole drag can arrive as
        // ONE far tick (observed live: ticks=1, distance=748). The
        // single-tick rule exists to reject programmatic jumps, but a
        // decision at the physical mouse-up has the signal the debounce
        // never had: a recent press on the window. The mouse-up must
        // untile the drag.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 250, y: 600)) // on the window
        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.untile(1)])
    }

    func testProgrammaticFarTickThenAnUnrelatedClickSnapsBack() {
        // A programmatic move streams one far tick with no button held.
        // The unrelated click that follows — press elsewhere, then lift
        // inside the move-silence debounce — must not turn that jump into
        // a drag-out: the press is not on the dragged window.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.mousePressed(at: CGPoint(x: 900, y: 100))
        tracker.mouseLifted()

        XCTAssertEqual(
            decisions, [.snapback(1)],
            "an unrelated click's mouse-up does not decide a programmatic jump as a drag-out")
    }

    func testPressOutsideTheWindowDoesNotAuthorizeAProgrammaticJump() {
        // The press precedes the AX tick, but it landed elsewhere. It is
        // not per-window hand evidence, so the mouse-up still snaps back.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 900, y: 100))
        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testMultiTickProgrammaticMoveThenMouseUpSnapsBack() {
        // The press signal gates the mouse-up branch even after two ticks:
        // a programmatic move that streamed more than once is still not a
        // hand drag, so an unrelated click cannot untile it.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        dragTicks(1, size: size, to: [(0, 400), (400, 800), (420, 820)])
        tracker.mousePressed(at: CGPoint(x: 900, y: 100))
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testStalePressDoesNotAuthorizeALaterProgrammaticJump() {
        // A press that never became a drag goes stale; a later AX jump
        // must not borrow it.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        now += 1
        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testMouseUpWithoutADragClearsTheHandEvidence() {
        // A click that never moved the window must not leave a press
        // stamp for a later programmatic jump to borrow.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        tracker.mouseLifted()
        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.mousePressed(at: CGPoint(x: 900, y: 100))
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testMouseDraggedRefreshesTheHandEvidence() {
        // Holding still after the press must not make a real drag stale:
        // the drag event refreshes the stamp before the AX tick.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        now += 1
        tracker.mouseDragged()
        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.untile(1)])
    }

    func testDragToTheDropPointStillCountsThePressOnTheWindow() {
        // A coalesced single-tick drag's last mouse-drag event is at the
        // drop, outside the window's start frame. The press point remains
        // the containment witness, so the drag still untiles.
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        tracker.mouseDragged()
        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.untile(1)])
    }

    func testResizeCancelsPendingDrag() {
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        dragTicks(1, size: size, to: [(0, 400), (30, 430)])
        // The user switches to an edge drag: size changes mid-drag.
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 300, width: 500, height: 500))
        tracker.mouseLifted()
        dragEndFires.last?()

        XCTAssertEqual(
            decisions, [.resize(1)],
            "the abandoned title-bar drag emits no snapback; only the resize decides")
    }

    func testForgetClearsPendingDrag() {
        let size = CGSize(width: 500, height: 400)
        tile(1, .topLeft, frame: CGRect(origin: CGPoint(x: 0, y: 400), size: size))
        tracker.forget(1)

        dragTicks(1, size: size, to: [(0, 400), (400, 800)])
        tracker.forget(1)
        dragEndFires.last?()

        XCTAssertTrue(decisions.isEmpty)
    }

    // MARK: Lifecycle

    func testForgetClearsEchoEntry() {
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.forget(1)
        slots[1] = nil

        // No crash, no decision, no splitter move, no drag tracking for a
        // forgotten window.
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertTrue(decisions.isEmpty)
        XCTAssertTrue(dragEndFires.isEmpty, "a forgotten window tracks no drag")
        XCTAssertEqual(grid(), GridLayout(), "the grid is untouched")
    }

    // MARK: Stale writes

    func testConvergenceVerdictReadsTheEchoTrail() {
        // No entry (consumed/takeover/superseded): inconclusive.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        now += TimeInterval(5)
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        XCTAssertNil(tracker.convergence(for: 1), "consumed entry: inconclusive")

        // Total silence with an answerable live frame far from target:
        // ignored — the write never took effect.
        let ignoring = makeTracker(liveFrameOf: { _ in
            CGRect(x: 4000, y: 4000, width: 500, height: 400)
        })
        tile(2, .topRight, frame: CGRect(x: 500, y: 400, width: 500, height: 400),
             tracker: ignoring)
        XCTAssertEqual(ignoring.convergence(for: 2), .ignored)

        // Total silence with an UNREADABLE live frame: inconclusive.
        // During a lid close/open the frame read fails for live windows;
        // judging that as ignored rolled fresh placements back
        // (observed on live AX).
        tile(4, .bottomRight, frame: CGRect(x: 500, y: 0, width: 500, height: 400))
        XCTAssertNil(
            tracker.convergence(for: 4),
            "an unreadable live frame is can't-judge, not ignored")

        // A converging tick settles the entry: converged.
        tile(3, .bottomLeft, frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        var echo = CGRect(x: 0, y: 0, width: 500, height: 400)
        echo.origin.x += 10
        tracker.handleChange(id: 3, frame: echo)
        XCTAssertEqual(tracker.convergence(for: 3), .converged)

        // Frames that never approach the target: inconclusive (alive,
        // leave it alone); the controller compares live frames.
        tile(4, .bottomRight, frame: CGRect(x: 500, y: 0, width: 500, height: 400))
        tracker.handleChange(id: 4, frame: CGRect(x: 0, y: 0, width: 500, height: 200))
        XCTAssertNil(tracker.convergence(for: 4))
    }

    func testStaleWriteStopsWaitingAndProcessesLaterTicks() {
        tile(1, .bottomLeft, frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        tile(2, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        // An animated write that converges slowly: each tick moves toward
        // the expected frame (so it is never an escape) but stays far
        // enough away that it is never within echo tolerance either.
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 0, width: 500, height: 200))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 0, width: 500, height: 220))
        XCTAssertEqual(grid(), GridLayout())

        // Past the stale window, the next non-escaping tick is processed:
        // the echo entry clears and the resize moves the row splitter.
        now += TimeInterval(4)
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 0, width: 500, height: 240))

        XCTAssertEqual(
            grid().leftRowSplit, 0.3, accuracy: 0.001,
            "stale entry cleared; 240/800 is the dragged fraction")
        XCTAssertTrue(decisions.isEmpty, "the resize only decides at mouse-up")
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [.resize(1)])
    }

    // MARK: Post-converge settling

    func testSettlingTailAfterConvergeNeverMovesSplitters() {
        // The reported bug: sixths R2/3 + TL + BL tiled, the R2/3 window
        // retiled into TL. The swap writes converge, then macOS streams
        // an animation tail that stops a few points off target and ends.
        // Those tail frames must never reach the splitters: before the
        // settle guard, the tail's absolute positions yanked
        // sixthsLeftSplit and the BL window was re-pushed smaller,
        // leaving empty space.
        visibleFrame = CGRect(x: 0, y: 0, width: 1680, height: 1019)
        slots = [1: .sixthTopLeft, 2: .sixthsRightTwoThirds, 3: .sixthBottomLeft]
        occupants = [.sixthTopLeft: 1, .sixthsRightTwoThirds: 2, .sixthBottomLeft: 3]
        let defaultGrid = GridLayout()
        let tl = defaultGrid.rect(for: .sixthTopLeft, in: visibleFrame)
        let r23 = defaultGrid.rect(for: .sixthsRightTwoThirds, in: visibleFrame)
        handles[1] = gateway.addWindow(frame: tl)
        handles[2] = gateway.addWindow(frame: r23)
        handles[3] = gateway.addWindow(frame: defaultGrid.rect(for: .sixthBottomLeft, in: visibleFrame))
        tracker.markExpected(1, tl)
        tracker.markExpected(2, r23)
        tracker.handleChange(id: 1, frame: tl) // converges
        tracker.handleChange(id: 2, frame: r23) // converges
        // Tail stops 8pt narrow and the stream ends: swallowed, not a drag.
        var tail = tl
        tail.size.width -= 8
        tracker.handleChange(id: 1, frame: tail)
        XCTAssertEqual(grid(), GridLayout(), "a settling tail must not move any splitter")
    }

    func testRealDragDuringSettleStillMovesSplitter() {
        // The guard must not blunt real input: a resize that leaves the
        // tolerance radius right after convergence lands on its absolute
        // position, settle window or not.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 300, width: 600, height: 500))
        XCTAssertEqual(grid().columnSplit, 0.6, accuracy: 0.001)
        XCTAssertEqual(grid().leftRowSplit, 0.375, accuracy: 0.001)
    }

    func testTitleBarGrabDuringSettleStillSnapsBack() {
        // A hand on the title bar the instant a write lands: origin-only
        // ticks inside the radius track a drag (splitters untouched), so
        // releasing short of the untile distance snaps back to the slot.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 6, y: 406, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 10, y: 410, width: 500, height: 400))
        XCTAssertEqual(grid(), GridLayout(), "drag tracking never moves splitters")
        XCTAssertFalse(dragEndFires.isEmpty, "settle must not swallow a title-bar grab")

        // Release (~14pt of drag, well inside the untile distance): the
        // pending drag end snaps the window back into its slot.
        isDown = false // the release: the debounce is the missed-mouse-up fallback
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testTinyTitleBarDragAfterSettleExpiresSnapsBack() {
        // The reported bug: a very small whole-window drag (a few points,
        // one AX tick, still inside the 32pt echo tolerance) leaves the
        // window offset from its tile until the next reflow. Every tiled
        // window carries a settled echo entry after its placement write;
        // past the settle window the first close tick hits the
        // settle-expired branch, which swallows it without tracking a
        // drag — so the mouse-up finds no drag and no snapback fires.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 400)) // converges
        now = now.addingTimeInterval(5) // the user returns later

        // A tiny hand drag: one origin-only tick 6pt off the tile.
        tracker.handleChange(id: 1, frame: CGRect(x: 6, y: 406, width: 500, height: 400))
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [.snapback(1)], "a tiny drag must still snap back")
    }

    func testExpiredSettleGoesLive() {
        // Past the settle window the entry is gone: the next tick diffs
        // live, so a slow follow-up resize still works.
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        now = now.addingTimeInterval(5)
        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 300, width: 600, height: 500))
        XCTAssertEqual(grid().columnSplit, 0.6, accuracy: 0.001)
    }

    // MARK: liveFrameOf seam

    func testSilentConvergenceChecksTheLiveFrameBeforeCallingItIgnored() {
        // Total echo silence is not automatically a silent ignore: apps
        // that round frames to an internal grid can absorb a write whose
        // target sits within their rounding distance, emitting no
        // notification. The live frame is the tiebreaker: within the
        // echo tolerance of the target means converged; far from it
        // means genuinely ignored.
        var liveFrames: [WindowID: CGRect] = [:]
        let tracker = makeTracker(liveFrameOf: { liveFrames[$0] })

        // Silent but at target: converged, and the entry is cleared.
        let target = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: target, tracker: tracker)
        liveFrames[1] = CGRect(x: 5, y: 405, width: 500, height: 400)
        XCTAssertEqual(
            tracker.convergence(for: 1), .converged,
            "the live frame sits within tolerance of the target")
        XCTAssertNil(
            tracker.convergence(for: 1),
            "the entry is consumed by the convergence win")

        // Silent and far from target: the write never took effect.
        let farTarget = CGRect(x: 500, y: 400, width: 500, height: 400)
        tile(2, .topRight, frame: farTarget, tracker: tracker)
        liveFrames[2] = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertEqual(tracker.convergence(for: 2), .ignored)
    }

    // MARK: Fullscreen is never a gesture

    func testFullscreenFrameRule() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        XCTAssertTrue(DragTracker.isFullscreenFrame(screen, on: screen))
        XCTAssertTrue(
            DragTracker.isFullscreenFrame(
                CGRect(x: 2, y: 2, width: 1596, height: 996), on: screen),
            "rounding insets still read as fullscreen")
        XCTAssertFalse(
            DragTracker.isFullscreenFrame(
                CGRect(x: 0, y: 0, width: 1600, height: 950), on: screen),
            "an expanded window covers only the visible frame, not the screen")
        XCTAssertFalse(
            DragTracker.isFullscreenFrame(
                CGRect(x: 0, y: 400, width: 500, height: 400), on: screen))
        XCTAssertFalse(
            DragTracker.isFullscreenFrame(screen, on: .zero),
            "no display geometry never reads as fullscreen")
    }

    func testButtonUpResizeTickMovesNoSplitter() {
        // A programmatic resize carries no hand: no splitter moves and no
        // mouse-up reassert arms. The slot is still owed (the repair the
        // next section covers), but the grid must never follow a frame the
        // app chose.
        isDown = false
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        armBaseline(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))

        tracker.handleChange(id: 1, frame: CGRect(x: 0, y: 400, width: 700, height: 400))
        XCTAssertEqual(grid(), GridLayout(), "button-up edge movement never reaches the splitters")
        tracker.mouseLifted()
        XCTAssertEqual(decisions, [], "no pending reassert means no decision")
        // The baseline did advance: a later hand drag diffs from the
        // programmatic frame, not from the stale tile.
        isDown = true
        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        tracker.handleChange(id: 1, frame: CGRect(x: 5, y: 405, width: 700, height: 400))
        tracker.mouseLifted()
        dragEndFires.last?() // a short hand drag's drop is judged one beat after the release
        XCTAssertEqual(decisions, [.snapback(1)])
    }

    func testFullscreenTickIsSwallowed() {
        screenFrame = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let tiled = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: tiled)
        tracker.handleChange(id: 1, frame: tiled) // settle the placement echo
        let gridBefore = grid()

        // Click the fullscreen button, then the window covers the screen.
        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        tracker.handleChange(id: 1, frame: screenFrame)
        tracker.mouseLifted()

        XCTAssertEqual(grid(), gridBefore, "fullscreen geometry never reaches the splitters")
        XCTAssertEqual(decisions, [], "no drag tracks, so no decision fires")
        XCTAssertNil(
            tracker.convergence(for: 1),
            "the cancelled echo reads inconclusive, never a silent ignore")
    }

    func testFullscreenLandingDropsSilently() {
        // A drag in flight whose drop lands fullscreen: neither the
        // snapback (which would reassert-write the presentation back to
        // its tile) nor an untile.
        screenFrame = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        tile(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        armBaseline(1, .topLeft, frame: CGRect(x: 0, y: 400, width: 500, height: 400))
        tracker.mousePressed(at: CGPoint(x: 250, y: 600))
        tracker.handleChange(id: 1, frame: CGRect(x: 400, y: 800, width: 500, height: 400))
        // The display re-resolves mid-drag so the drop covers the screen.
        screenFrame = CGRect(x: 400, y: 800, width: 500, height: 400)
        tracker.mouseLifted()

        XCTAssertEqual(decisions, [], "a fullscreen landing decides nothing")
    }

    // MARK: App self-resize

    func testButtonUpSizeChangeAsksForTheSlotBack() {
        // The reported bug: Terminal drops a line when a tab bar goes away,
        // and a tiled window's frame belongs to its slot. No hand is on the
        // window, so no splitter moves — but the slot is still owed, once
        // the app's own frames go quiet.
        isDown = false
        let slot = CGRect(x: 0, y: 400, width: 500, height: 400)
        armBaseline(1, .topLeft, frame: slot)

        var shrunk = slot
        shrunk.size.height -= 20
        tracker.handleChange(id: 1, frame: shrunk)

        XCTAssertEqual(decisions, [], "the repair waits for the frames to go quiet")
        XCTAssertEqual(grid(), GridLayout(), "a handless resize never moves a splitter")
        XCTAssertEqual(dragEndFires.count, 1, "the quiet frame schedules the repair")

        dragEndFires.last?()
        XCTAssertEqual(decisions, [.selfResize(1)], "the slot is re-held, not reasserted")
        XCTAssertEqual(grid(), GridLayout(), "and the grid still has not moved")
    }

    func testButtonUpGrowthAlsoAsksForTheSlotBack() {
        // The other direction of the same bug: opening Terminal's first
        // tab shows the tab bar and grows the window, with no hand on it.
        // The slot still owns the frame, so the growth is repaired once
        // the app's frames go quiet, and no splitter moves.
        isDown = false
        let slot = CGRect(x: 0, y: 400, width: 500, height: 400)
        armBaseline(1, .topLeft, frame: slot)
        // The window's top stays and its bottom grows down, as Terminal's
        // tab bar does.
        let grown = CGRect(x: 0, y: 380, width: 500, height: 420)

        tracker.handleChange(id: 1, frame: grown)

        XCTAssertEqual(decisions, [], "the repair waits for the frames to go quiet")
        XCTAssertEqual(grid(), GridLayout(), "a handless resize never moves a splitter")
        XCTAssertEqual(dragEndFires.count, 1, "the quiet frame schedules the repair")

        dragEndFires.last?()
        XCTAssertEqual(decisions, [.selfResize(1)], "the slot is re-held, not reasserted")
        XCTAssertEqual(grid(), GridLayout(), "and the grid still has not moved")
    }

    func testSelfResizeAnswerIsAccepted() {
        // The app's answer to the repair is the size it can reach: a
        // character-cell grid, or a minimum size. Accepting it is what
        // stops an insistent app from being written to on every frame.
        isDown = false
        let slot = CGRect(x: 0, y: 400, width: 500, height: 400)
        armBaseline(1, .topLeft, frame: slot)
        var shrunk = slot
        shrunk.size.height -= 20
        tracker.handleChange(id: 1, frame: shrunk)
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.selfResize(1)])

        tracker.handleChange(id: 1, frame: shrunk) // the app answers

        XCTAssertEqual(dragEndFires.count, 1, "an answered repair schedules nothing")
        XCTAssertEqual(decisions, [.selfResize(1)], "and issues nothing")
    }

    func testSelfResizeUnderTheNoiseBoundIsRounding() {
        // A few points of movement is the app absorbing its own write, not
        // a resize: writing the slot rect again would draw it back.
        isDown = false
        let slot = CGRect(x: 0, y: 400, width: 500, height: 400)
        armBaseline(1, .topLeft, frame: slot)
        var rounded = slot
        rounded.size.width -= 4

        tracker.handleChange(id: 1, frame: rounded)

        XCTAssertTrue(dragEndFires.isEmpty, "rounding under the noise bound repairs nothing")
    }

    func testSelfResizeRepairIsDroppedUnderAHand() {
        // A button pressed before the beat ends owns the frame: writing a
        // slot rect under the user's drag would fight it, and the drag's
        // own reassert settles the slot afterwards.
        isDown = false
        let slot = CGRect(x: 0, y: 400, width: 500, height: 400)
        armBaseline(1, .topLeft, frame: slot)
        var shrunk = slot
        shrunk.size.height -= 20
        tracker.handleChange(id: 1, frame: shrunk)

        isDown = true
        dragEndFires.last?()

        XCTAssertEqual(decisions, [], "a hand on the window drops the repair")
    }

    func testSettledWriteStopsExplainingASizeChange() {
        // The echo radius is 32pt because apps round to their own grid, and
        // a one-line Terminal shrink sits inside it. Past the settle window
        // the write no longer explains the frame, so the app's new size must
        // reach the repair path instead of being swallowed as our own tail.
        let slot = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: slot)
        tracker.handleChange(id: 1, frame: slot) // the write converges
        now = now.addingTimeInterval(5) // the user closes a tab later
        isDown = false
        var shrunk = slot
        shrunk.size.height -= 18

        tracker.handleChange(id: 1, frame: shrunk)

        XCTAssertEqual(dragEndFires.count, 1, "a settled size change is the app's geometry")
        dragEndFires.last?()
        XCTAssertEqual(decisions, [.selfResize(1)])
    }

    func testSettledWriteStillExplainsARepeatedFrame() {
        // The other half of that rule: the app re-reporting the frame the
        // write produced is a tail, not a resize.
        let slot = CGRect(x: 0, y: 400, width: 500, height: 400)
        tile(1, .topLeft, frame: slot)
        tracker.handleChange(id: 1, frame: slot)
        now = now.addingTimeInterval(5)

        tracker.handleChange(id: 1, frame: slot)

        XCTAssertTrue(dragEndFires.isEmpty, "the written frame stays an echo")
    }
}
