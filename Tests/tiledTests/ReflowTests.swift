import XCTest
@testable import tiled

/// Reflow: when a tiled window leaves the layout (eviction, untile,
/// drag-out, close) or moves, its freed cells merge with exactly one
/// adjacent survivor into a whole slot, and that survivor grows into it.
/// Freed cells no survivor can absorb stay empty. Pure `TilingState`
/// rules here; controller wiring in the second half of the file.
final class ReflowTests: XCTestCase {
    private let a = 1
    private let b = 2
    private let c = 3
    private let d = 4

    /// Deterministic display: controller wiring checks written rects
    /// against this rect, never the host Mac's screen.
    private static let screen = ScreenInfo(
        id: ScreenID(rawValue: 1),
        frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        name: "Display 1")

    private var harness: ControllerHarness!
    private var gateway: FakeWindowGateway { harness.gateway }
    private var controller: TilingController { harness.controller }

    /// The canvas the test's single display tiles onto: reads go through
    /// the same accessor actions do.
    private var canvas: TilingSpace { harness.canvas }

    override func setUp() {
        super.setUp()
        harness = ControllerHarness(screens: [Self.screen], deathConfirmation: 0)
    }

    // MARK: Pure reflow rules (TilingState)

    func testEvictBottomLeftGrowsTopLeftDown() {
        // The report's example: two left corner sixths; the bottom one
        // leaves, the top one expands down into the left third.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopLeft)
        state.commit(window: b, into: .sixthBottomLeft)
        state.remove(window: b)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthBottomLeft.cells, excluding: [b]),
            [a: .sixthLeft])
    }

    func testEvictMiddleThirdGrowsRightThirdLeftwards() {
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopLeft)
        state.commit(window: b, into: .sixthBottomLeft)
        state.commit(window: c, into: .sixthMiddle)
        state.commit(window: d, into: .sixthRight)
        state.remove(window: c)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthMiddle.cells, excluding: [c]),
            [d: .sixthsRightTwoThirds])
    }

    func testRightFlankPreferredWhenBothThirdsCouldGrow() {
        // Left, middle, and right thirds; the middle leaves. Both flanks
        // could become two-thirds, and they overlap each other: right
        // preferred, so the right third wins the freed cells.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthLeft)
        state.commit(window: b, into: .sixthMiddle)
        state.commit(window: c, into: .sixthRight)
        state.remove(window: b)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthMiddle.cells, excluding: [b]),
            [c: .sixthsRightTwoThirds])
    }

    func testLeftFlankPreferredWhenTheFeatureChoosesLeftmost() {
        // The same board as the right-flank case, with the Features
        // preference flipped: the left third wins the freed middle.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthLeft)
        state.commit(window: b, into: .sixthMiddle)
        state.commit(window: c, into: .sixthRight)
        state.remove(window: b)
        XCTAssertEqual(
            state.reflow(
                freed: Slot.sixthMiddle.cells, excluding: [b],
                direction: .leftmost),
            [a: .sixthsLeftTwoThirds])
    }

    func testMoveFreesVacatedCellsToTheRightNeighbor() {
        // Middle and right thirds; the middle third window moves to the
        // free bottom-left sixth. Its vacated cells flow right: the right
        // third becomes the right two-thirds.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopLeft)
        state.commit(window: b, into: .sixthMiddle)
        state.commit(window: c, into: .sixthRight)
        // The move already committed: b sits at its target, its old slot
        // is the freed region.
        state.commit(window: b, into: .sixthBottomLeft)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthMiddle.cells, excluding: [b]),
            [c: .sixthsRightTwoThirds])
    }

    func testRequesterNeverAbsorbsItsOwnFreedCells() {
        // Left half moving to top left frees the bottom-left quarter, and
        // the left half is the only slot covering both: the requester must
        // be excluded or it would undo the move it just made.
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .topLeft)
        XCTAssertEqual(
            state.reflow(freed: Slot.bottomLeft.cells, excluding: [a]),
            [:])
    }

    func testEvictTopLeftGrowsBottomLeftUp() {
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopLeft)
        state.commit(window: b, into: .sixthBottomLeft)
        state.remove(window: a)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthTopLeft.cells, excluding: [a]),
            [b: .sixthLeft])
    }

    func testEvictTopMiddleGrowsBottomMiddleUp() {
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopMiddle)
        state.commit(window: b, into: .sixthBottomMiddle)
        state.remove(window: a)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthTopMiddle.cells, excluding: [a]),
            [b: .sixthMiddle])
    }

    func testQuartersColumnMateGrowsIntoHalf() {
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .topLeft)
        state.commit(window: b, into: .bottomLeft)
        state.remove(window: b)
        XCTAssertEqual(
            state.reflow(freed: Slot.bottomLeft.cells, excluding: [b]),
            [a: .leftHalf])
    }

    func testQuartersEvictTopRightGrowsBottomRightUp() {
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .topLeft)
        state.commit(window: b, into: .topRight)
        state.commit(window: c, into: .bottomRight)
        state.remove(window: b)
        XCTAssertEqual(
            state.reflow(freed: Slot.topRight.cells, excluding: [b]),
            [c: .rightHalf])
    }

    func testNoMergeableSurvivorLeavesTheHole() {
        // Left corner sixth and right third: freeing the top-left cell
        // leaves a hole — the right third cannot reach it, and a
        // two-thirds would have to swallow the middle the requester now
        // occupies... nothing merges, nothing moves.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopLeft)
        state.commit(window: c, into: .sixthRight)
        state.remove(window: a)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthTopLeft.cells, excluding: [a]),
            [:])
    }

    func testPreExistingEmptySpaceIsNeverAbsorbed() {
        // The freed-only rule: with only the top-left and bottom-right
        // quads tiled, evicting the top-left frees its quarter — and the
        // bottom-right cannot merge with it without covering the
        // top-right quarter nobody vacated. Nothing grows.
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .topLeft)
        state.commit(window: c, into: .bottomRight)
        state.remove(window: a)
        XCTAssertEqual(
            state.reflow(freed: Slot.topLeft.cells),
            [:])
    }

    func testLeaversCellsStayFreedAfterRemoval() {
        // Callers remove the leaver before reflowing; its cells arrive
        // as the freed region and no longer block as occupied.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopLeft)
        state.commit(window: b, into: .sixthBottomLeft)
        state.remove(window: b)
        XCTAssertEqual(
            state.reflow(freed: Slot.sixthBottomLeft.cells),
            [a: .sixthLeft])
    }

    // The expanded/exclusion rule moved out of this pure suite: the
    // canvas unions expanded occupants into the skip set itself
    // (`TilingSpace.reflow`), pinned end-to-end by
    // `testExpandedSurvivorNeverGrows` below.
    // MARK: Re-house (an eviction keeps its victim tiled when one slot fits)

    func testEvicteeReHousesIntoTheOneFreeSlot() {
        // Bottom-left sixth, middle third, right third; the right
        // two-thirds request evicts the middle third — and the cells
        // left free are exactly the top-left sixth, so the victim
        // re-tiles there instead of untangling.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthBottomLeft)
        state.commit(window: b, into: .sixthMiddle)
        state.commit(window: c, into: .sixthRight)
        XCTAssertEqual(
            state.rehousingHome(evicting: b, for: .sixthsRightTwoThirds),
            .sixthTopLeft)
    }

    func testNoFreeSlotLeavesTheEvictionAlone() {
        // The right two-thirds request over top-left, middle, right,
        // bottom-left, bottom-right (evicting the right third) covers
        // the whole board: nothing is left free, so the victim untiles
        // to its pre-tile frame.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopLeft)
        state.commit(window: b, into: .sixthMiddle)
        state.commit(window: c, into: .sixthRight)
        state.commit(window: d, into: .sixthBottomLeft)
        state.commit(window: 5, into: .sixthBottomRight)
        XCTAssertEqual(
            state.rehousingHome(evicting: c, for: .sixthsRightTwoThirds),
            nil)
    }

    func testEvicteeReHousesWhenTheRequesterAbsorbsItsOtherCells() {
        // The middle third -> right two-thirds evicts the right third;
        // the requester absorbs the middle's cells, and the free region
        // is exactly the top-left sixth — the victim re-tiles there.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthBottomLeft)
        state.commit(window: b, into: .sixthMiddle)
        state.commit(window: c, into: .sixthRight)
        XCTAssertEqual(
            state.rehousingHome(evicting: c, for: .sixthsRightTwoThirds),
            .sixthTopLeft)
    }

    func testTwoFreeSlotsLeaveTheEvictionAlone() {
        // Evicting the bottom-right quad for a top-left requester leaves
        // BOTH the top-right and bottom-left quads free — not one whole
        // slot, so there is no unambiguous home and no re-house.
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .bottomRight)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .topLeft),
            nil)
    }

    func testEvicteeThatDoesNotOverlapTheTargetNeverReHouses() {
        // The guard is defensive: plan execution only offers blockers,
        // which overlap the target by construction. The pure rule still
        // refuses to guess for a disjoint evictee, even when the cells
        // left free happen to form exactly one whole slot (here the
        // bottom-right quad the evictee itself holds): re-housing it
        // would move a window that never stood in the requester's way.
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .bottomRight)
        state.commit(window: b, into: .topRight)
        state.commit(window: c, into: .bottomLeft)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .topLeft),
            nil)
    }

    func testFreeRegionThatIsNotAWholeSlotNeverReHouses() {
        // The target's guard passes (the evictee overlaps the target),
        // but the cells left free — the left sixth's two cells plus one
        // cell of the middle sixth — are three cells, not one whole slot:
        // nothing to re-house into.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthTopRight)
        state.commit(window: b, into: .sixthTopMiddle)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .sixthRight),
            nil)
    }

    func testBlockerContainingTheTargetReHousesIntoItsOwnLeftover() {
        // A left third blocking a top-left sixth request contains it:
        // its leftover (its slot minus the target) is exactly the
        // bottom-left sixth, so the blocker steps down into that slot
        // instead of untangling.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthLeft)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .sixthTopLeft),
            .sixthBottomLeft)
    }

    func testBlockerStepsUpWhenTheRequestTakesItsBottom() {
        // The same containment rule runs both ways: a left third
        // blocking a bottom-left sixth request steps up into the
        // top-left sixth.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthLeft)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .sixthBottomLeft),
            .sixthTopLeft)
    }

    func testHalfBlockerReHousesIntoTheOppositeQuad() {
        // Quarters: a left half blocking a top-left quad request steps
        // down into the bottom-left quad.
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .leftHalf)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .topLeft),
            .bottomLeft)
    }

    func testTwoThirdsBlockerReHousesWhenItsLeftoverIsClean() {
        // A left two-thirds blocking a left-third request contains it
        // with a clean leftover — the middle third — so it shrinks into
        // that slot. Its corner-sixth siblings leave L-shaped leftovers
        // and re-house nowhere (see the L test below).
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthsLeftTwoThirds)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .sixthLeft),
            .sixthMiddle)
    }

    func testOccupiedLeftoverNeverReHousesEvenOnAnOvercommittedBoard() {
        // Defensive: a valid board never holds a slot inside the
        // evictee's leftover (it would double-book the evictee's cells),
        // so containment's occupancy check cannot fire in production.
        // The pure rule still refuses to guess on an overcommitted
        // board — and the free-region rule then offers the whole board
        // minus the target and the intruder, exactly the right
        // two-thirds, so the blocker re-tiles there rather than
        // untangling. Only when no rule finds a whole slot does the
        // window untile.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthLeft)
        state.commit(window: c, into: .sixthBottomLeft)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .sixthTopLeft),
            .sixthsRightTwoThirds)
    }

    func testTwoThirdsBlockingACornerSixthNeverReHouses() {
        // The left two-thirds minus the top-left sixth is an L-shape,
        // not a slot: the blocker untangles instead of being squeezed
        // into a region nobody can name.
        var state = TilingState(layout: .sixths)
        state.commit(window: a, into: .sixthsLeftTwoThirds)
        XCTAssertEqual(
            state.rehousingHome(evicting: a, for: .sixthTopLeft),
            nil)
    }

    func testQuartersEvicteeReHousesAcrossTheBoard() {
        // The left half request over top-left, top-right, bottom-left
        // evicts the bottom-left quad; the cells left free are exactly
        // the bottom-right quad, so the victim re-tiles there.
        var state = TilingState(layout: .quarters)
        state.commit(window: a, into: .topLeft)
        state.commit(window: b, into: .topRight)
        state.commit(window: c, into: .bottomLeft)
        XCTAssertEqual(
            state.rehousingHome(evicting: c, for: .leftHalf),
            .bottomRight)
    }
}

// MARK: Controller wiring (through the fake gateway)

extension ReflowTests {
    /// Sixths session: a at top-left sixth, b at bottom-left sixth,
    /// c at right third (ids 1, 2, 3 in tiling order).
    private func tileLeftColumnAndRightThird() -> (a: WindowHandle, b: WindowHandle, c: WindowHandle) {
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .sixthTopLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .sixthBottomLeft)
        let c = gateway.addWindow(frame: CGRect(x: 1200, y: 100, width: 500, height: 400))
        gateway.focused = c
        controller.handle(slot: .sixthRight)
        return (a, b, c)
    }

    private func expectedRect(_ slot: Slot, for handle: WindowHandle) -> CGRect {
        controller.canvas(for: Self.screen.id).grid.rect(
            for: slot, in: Self.screen.visibleFrame)
    }

    func testEvictHotkeyGrowsColumnSurvivorUp() {
        let (a, b, _) = tileLeftColumnAndRightThird()

        gateway.focused = a
        controller.handleEvict()

        XCTAssertEqual(canvas.state.slot(of: 2), .sixthLeft, "the survivor expands up")
        XCTAssertEqual(gateway.frame(of: b), expectedRect(.sixthLeft, for: b))
        XCTAssertTrue(canvas.state.slot(of: 1) == nil, "the evicted window is untiled")
        XCTAssertEqual(gateway.frame(of: a)?.origin, CGPoint(x: 0, y: 100))
        XCTAssertEqual(gateway.frame(of: a)?.height, 500)
        XCTAssertEqual(
            gateway.frame(of: a)!.width, 800,
            "the evicted window floats at the quarter footprint")
    }

    func testRefusedEvictRestoreKeepsTheTileAndDoesNotGrowTheColumn() {
        let (a, b, _) = tileLeftColumnAndRightThird()

        gateway.refuseNextWrites(a)
        gateway.focused = a
        controller.handleEvict()

        XCTAssertNotNil(canvas.error, "the refusal is narrated")
        XCTAssertEqual(
            canvas.state.slot(of: 1), .sixthTopLeft,
            "the refused window keeps the tile it visibly holds")
        XCTAssertEqual(
            canvas.state.slot(of: 2), .sixthBottomLeft,
            "the survivor does not grow into occupied cells")
        XCTAssertEqual(
            gateway.frame(of: a), expectedRect(.sixthTopLeft, for: a),
            "the refused window stays on its tile frame")
        XCTAssertEqual(
            gateway.frame(of: b), expectedRect(.sixthBottomLeft, for: b),
            "the survivor stays on its own frame")
    }

    func testRefusedReflowWriteRollsTheSurvivorBack() {
        // A refused grow write must not leave state and screen
        // disagreeing about who holds the freed cells: the survivor keeps
        // the slot it held, stays on its old frame, and no undo chapter is
        // written for a reflow that never happened.
        let (a, b, _) = tileLeftColumnAndRightThird()
        let survivorFrame = gateway.frame(of: b)!

        gateway.refuseNextWrites(b)
        gateway.focused = a
        controller.handleEvict()

        XCTAssertEqual(
            canvas.state.slot(of: 2), .sixthBottomLeft,
            "the survivor keeps its slot when its grow write is refused")
        XCTAssertEqual(
            gateway.frame(of: b), survivorFrame,
            "the refused write left the survivor on its old frame")
        XCTAssertNotNil(
            canvas.error,
            "the refusal surfaces in the menu instead of passing silently")
        XCTAssertFalse(
            !canvas.undoStack.isEmpty,
            "a reflow that did not happen writes no undo chapter")
    }

    func testRefusedReflowGrowAndRecoveryRewriteKeepTheSurvivorOnItsOldFrame() {
        // The grow write is refused after moving the app's origin, so the
        // canvas rolls the survivor back and re-writes its old rect.
        // Refusing that recovery write too must not leave state and screen
        // disagreeing silently: the survivor keeps its old slot and frame,
        // and the canvas still reports a refusal.
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .sixthTopLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .sixthBottomLeft)
        let c = gateway.addWindow(frame: CGRect(x: 1200, y: 100, width: 500, height: 400))
        gateway.focused = c
        controller.handle(slot: .sixthMiddle)
        let d = gateway.addWindow(frame: CGRect(x: 1300, y: 150, width: 450, height: 350))
        gateway.focused = d
        controller.handle(slot: .sixthRight)
        let survivorFrame = gateway.frame(of: d)!
        var dWrites = 0
        gateway.willWrite = { handle in
            guard handle == d else { return }
            dWrites += 1
        }
        // The app moves the origin but refuses the size, the partial-write
        // shape the live adapter models.
        gateway.refuseSizeWrites.insert(d)

        gateway.focused = c
        controller.handleEvict()

        XCTAssertEqual(dWrites, 2, "the recovery rewrite is attempted")
        XCTAssertEqual(canvas.state.slot(of: 4), .sixthRight)
        XCTAssertEqual(gateway.frame(of: d), survivorFrame)
        XCTAssertEqual(
            canvas.error,
            "Couldn't move that window: the app refused to resize it. "
                + "Couldn't restore \u{201C}TestApp\u{201D}: it may still be sitting in its old tile.",
            "the grow refusal and the refused recovery rewrite are both named")
        XCTAssertTrue(canvas.undoStack.isEmpty, "a reflow that did not happen has no chapter")
    }

    func testEvictHotkeyPrefersRightFlank() {
        // Left, middle, right thirds tiled in order.
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .sixthLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .sixthMiddle)
        let c = gateway.addWindow(frame: CGRect(x: 1200, y: 100, width: 500, height: 400))
        gateway.focused = c
        controller.handle(slot: .sixthRight)

        // The middle third leaves: both flanks could become two-thirds,
        // and right wins.
        gateway.focused = b
        controller.handleEvict()

        XCTAssertEqual(
            canvas.state.slot(of: 3), .sixthsRightTwoThirds,
            "right flank preferred over growing the left third")
        XCTAssertEqual(gateway.frame(of: c), expectedRect(.sixthsRightTwoThirds, for: c))
    }

    func testEvictWithReflowPushesUndoChapter() {
        let (a, b, _) = tileLeftColumnAndRightThird()

        gateway.focused = a
        controller.handleEvict()
        XCTAssertFalse(canvas.undoStack.isEmpty, "the reflow is its own chapter")

        controller.undoLastDisplacement()

        XCTAssertEqual(
            canvas.state.slot(of: 2), .sixthBottomLeft,
            "the survivor returns to the slot it held before the reflow")
        XCTAssertEqual(gateway.frame(of: b), expectedRect(.sixthBottomLeft, for: b))
        XCTAssertTrue(canvas.state.slot(of: 1) == nil, "the evicted window stays untiled")
        XCTAssertEqual(gateway.frame(of: a)?.origin, CGPoint(x: 0, y: 100))
        XCTAssertEqual(gateway.frame(of: a)?.height, 500)
        XCTAssertEqual(
            gateway.frame(of: a)!.width, 800,
            "undo leaves the evicted window at its sized frame")
    }

    func testReflowSurvivorSilentIgnoreRollsBackTheOccupancyWithoutForgettingIt() {
        // Two left sixths; the bottom leaves, the top grows into the left
        // third. The app ignores the grow write, so the late check must
        // return the occupancy to the sixth the window visibly holds:
        // discarding the record (the placement rollback) would untile a
        // window that is still on screen.
        let survivor = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 700, height: 500))
        gateway.focused = survivor
        controller.handle(slot: .sixthTopLeft)
        let survivorID = controller.registeredID(for: survivor)!
        let leaver = gateway.addWindow(frame: CGRect(x: 100, y: 500, width: 700, height: 400))
        gateway.focused = leaver
        controller.handle(slot: .sixthBottomLeft)
        let leaverID = controller.registeredID(for: leaver)!
        gateway.silentIgnore.insert(survivor)
        let before = harness.verifyFires.count
        var lateReceipts: [ActionReceipt] = []
        controller.onLateReceipt = { lateReceipts.append($0) }

        gateway.focused = leaver
        controller.handleEvict()

        XCTAssertEqual(
            canvas.state.slot(of: survivorID), .sixthLeft,
            "the survivor grew in state")
        XCTAssertEqual(
            harness.verifyFires.count, before + 2,
            "the leaver's restore and the survivor's growth each need a late check")
        for fire in Array(harness.verifyFires[before...]) { fire() }

        XCTAssertEqual(
            canvas.state.slot(of: survivorID), .sixthTopLeft,
            "the ignored growth rolls the occupancy back to the visible sixth")
        XCTAssertNil(
            canvas.state.slot(of: leaverID),
            "the freed bottom-left sixth stays empty")
        XCTAssertNotNil(
            canvas.records[survivorID],
            "the survivor keeps its record: it never left the screen")
        XCTAssertEqual(
            canvas.error,
            MenuText.growthIgnoredAnnouncement(windowName: "TestApp"),
            "the ignore is narrated instead of claiming the survivor grew")
        XCTAssertFalse(
            canvas.undoStack.isEmpty,
            "the event's undo chapter survives the late rollback")
        XCTAssertEqual(
            lateReceipts.last?.announcement,
            MenuText.growthIgnoredAnnouncement(windowName: "TestApp"),
            "the late receipt speaks the same sentence the menu carries")
    }

    /// A re-housed window that then grew is in both the placement's and
    /// the growth's verification lists. The growth check has to be the one
    /// that survives scheduling: the placement rollback would release the
    /// record of a window still tiled on screen.
    func testARehousedWindowThatGrewIsJudgedByItsGrowthCheck() {
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .sixthsLeftTwoThirds)
        let aID = controller.registeredID(for: a)!
        let b = gateway.addWindow(frame: CGRect(x: 1200, y: 100, width: 500, height: 400))
        gateway.focused = b
        controller.handle(slot: .sixthRight)
        gateway.silentIgnore.insert(a)
        let before = harness.verifyFires.count

        gateway.focused = b
        controller.handle(slot: .sixthLeft)

        XCTAssertEqual(
            canvas.state.slot(of: aID), .sixthsRightTwoThirds,
            "the re-housed window grew into the requester's vacated third")
        XCTAssertGreaterThan(harness.verifyFires.count, before)
        // The growth check is scheduled last, so this is the one the
        // register would keep and the one the test can judge.
        harness.verifyFires.last?()

        XCTAssertEqual(
            canvas.state.slot(of: aID), .sixthMiddle,
            "the ignored growth rolls back one step, to the re-house slot")
        XCTAssertNotNil(
            canvas.records[aID],
            "the window is still tiled on screen, so its record and slot stay")
        XCTAssertEqual(
            canvas.error,
            MenuText.growthIgnoredAnnouncement(windowName: "TestApp"))
        XCTAssertFalse(
            canvas.undoStack.isEmpty,
            "the re-house event's undo chapter survives")
    }

    func testMoveToFreeSlotReflowsVacatedCells() {
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .sixthTopLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .sixthMiddle)
        let c = gateway.addWindow(frame: CGRect(x: 1200, y: 100, width: 500, height: 400))
        gateway.focused = c
        controller.handle(slot: .sixthRight)

        // The middle third window tiles into the free bottom-left sixth:
        // its vacated cells flow right, tiling the right third as the
        // right two-thirds.
        gateway.focused = b
        controller.handle(slot: .sixthBottomLeft)

        XCTAssertEqual(canvas.state.slot(of: 2), .sixthBottomLeft)
        XCTAssertEqual(canvas.state.slot(of: 3), .sixthsRightTwoThirds)
        XCTAssertEqual(gateway.frame(of: c), expectedRect(.sixthsRightTwoThirds, for: c))
    }

    func testMoveReflowUndoReturnsTheRequesterToItsVacatedSlot() {
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .sixthTopLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .sixthMiddle)
        let c = gateway.addWindow(frame: CGRect(x: 1200, y: 100, width: 500, height: 400))
        gateway.focused = c
        controller.handle(slot: .sixthRight)
        gateway.focused = b
        controller.handle(slot: .sixthBottomLeft)

        controller.undoLastDisplacement()

        XCTAssertEqual(
            canvas.state.slot(of: 3), .sixthRight,
            "the survivor returns to the slot it held before the reflow")
        XCTAssertEqual(gateway.frame(of: c), expectedRect(.sixthRight, for: c))
        let requesterID = controller.registeredID(for: b)
        XCTAssertNotNil(requesterID, "the mover is re-observed by the undo")
        if let requesterID {
            XCTAssertEqual(
                canvas.state.slot(of: requesterID), .sixthMiddle,
                "one undo returns the mover to the slot it vacated")
            XCTAssertEqual(gateway.frame(of: b), expectedRect(.sixthMiddle, for: b))
        }
    }

    func testUntileReflows() {
        let (a, _, _) = tileLeftColumnAndRightThird()

        controller.untile(window: 2)

        XCTAssertEqual(canvas.state.slot(of: 1), .sixthLeft)
        XCTAssertEqual(gateway.frame(of: a), expectedRect(.sixthLeft, for: a))
    }

    func testDragOutReflows() {
        let (a, _, _) = tileLeftColumnAndRightThird()

        controller.untileFromDrag(2)

        XCTAssertEqual(canvas.state.slot(of: 1), .sixthLeft)
        XCTAssertEqual(gateway.frame(of: a), expectedRect(.sixthLeft, for: a))
    }

    func testClosedWindowReflows() {
        let (_, b, _) = tileLeftColumnAndRightThird()

        gateway.kill(b)
        controller.pruneDeadWindows()

        XCTAssertEqual(canvas.state.slot(of: 1), .sixthLeft)
    }

    // MARK: Re-house through the controller (the report's scenarios)

    /// Bottom-left sixth (b), middle third (m), right third (r), tiled
    /// in that order; each window starts from a distinct floating frame.
    private func tileBottomLeftMiddleRight()
        -> (b: WindowHandle, m: WindowHandle, r: WindowHandle)
    {
        let b = gateway.addWindow(frame: CGRect(x: 50, y: 500, width: 700, height: 400))
        gateway.focused = b
        controller.handle(slot: .sixthBottomLeft)
        let m = gateway.addWindow(frame: CGRect(x: 600, y: 200, width: 600, height: 500))
        gateway.focused = m
        controller.handle(slot: .sixthMiddle)
        let r = gateway.addWindow(frame: CGRect(x: 100, y: 100, width: 500, height: 400))
        gateway.focused = r
        controller.handle(slot: .sixthRight)
        return (b, m, r)
    }

    func testMiddleThirdToRightTwoThirdsReHousesRightThird() {
        // The middle third window takes the right two-thirds: the right
        // third is evicted, and the one slot left free is the top-left
        // sixth, so it re-tiles there instead of untangling.
        let (_, m, r) = tileBottomLeftMiddleRight()

        gateway.focused = m
        controller.handle(slot: .sixthsRightTwoThirds)

        XCTAssertEqual(canvas.state.slot(of: 2), .sixthsRightTwoThirds)
        XCTAssertEqual(
            canvas.state.slot(of: 3), .sixthTopLeft,
            "the evicted right third re-tiles into the free top-left sixth")
        XCTAssertEqual(canvas.state.slot(of: 1), .sixthBottomLeft)
        XCTAssertEqual(gateway.frame(of: r), expectedRect(.sixthTopLeft, for: r))
        XCTAssertTrue(canvas.notice?.contains("moved to") ?? false)
    }

    func testRightThirdToRightTwoThirdsReHousesMiddleThird() {
        // The right third window takes the right two-thirds: the middle
        // third is evicted, and the one slot left free is the top-left
        // sixth, so it re-tiles there instead of floating under the
        // requester's new tile.
        let (b, m, r) = tileBottomLeftMiddleRight()

        gateway.focused = r
        controller.handle(slot: .sixthsRightTwoThirds)

        XCTAssertEqual(canvas.state.slot(of: 3), .sixthsRightTwoThirds)
        XCTAssertEqual(
            canvas.state.slot(of: 2), .sixthTopLeft,
            "the evicted middle third re-tiles into the free top-left sixth")
        XCTAssertEqual(canvas.state.slot(of: 1), .sixthBottomLeft)
        XCTAssertEqual(gateway.frame(of: m), expectedRect(.sixthTopLeft, for: m))
        XCTAssertEqual(gateway.frame(of: b), expectedRect(.sixthBottomLeft, for: b))
    }

    func testLeftTwoThirdsBlockerReHousesThenGrowsIntoVacatedRightThird() {
        // Left two-thirds (a) and right third (b); the right third
        // window tiles into the left third. The left two-thirds blocker
        // re-houses into its leftover (the middle third), and the right
        // third the requester vacated then reflows into it: the result
        // is left third + right two-thirds with no empty third.
        let a = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        gateway.focused = a
        controller.handle(slot: .sixthsLeftTwoThirds)
        let b = gateway.addWindow(frame: CGRect(x: 1200, y: 100, width: 500, height: 400))
        gateway.focused = b
        controller.handle(slot: .sixthRight)

        gateway.focused = b
        controller.handle(slot: .sixthLeft)

        XCTAssertEqual(canvas.state.slot(of: 2), .sixthLeft)
        XCTAssertEqual(
            canvas.state.slot(of: 1), .sixthsRightTwoThirds,
            "the re-housed window absorbs the requester's vacated right third")
        XCTAssertEqual(gateway.frame(of: a), expectedRect(.sixthsRightTwoThirds, for: a))
        XCTAssertEqual(gateway.frame(of: b), expectedRect(.sixthLeft, for: b))
        // The notice names where the victim finally landed after reflow,
        // not the intermediate re-house slot it passed through.
        XCTAssertEqual(
            canvas.notice,
            "TestApp moved to Right Two-Thirds to make room. Undo from the Tiled menu.")
    }

    func testReHouseUndoRestoresTheVictimsOwnSlot() {
        let (b, m, r) = tileBottomLeftMiddleRight()
        gateway.focused = r
        controller.handle(slot: .sixthsRightTwoThirds)

        controller.undoLastDisplacement()

        XCTAssertEqual(
            canvas.state.slot(of: 2), .sixthMiddle,
            "the re-housed window returns to the slot it was evicted from")
        XCTAssertEqual(gateway.frame(of: m), expectedRect(.sixthMiddle, for: m))
        XCTAssertTrue(canvas.state.slot(of: 3) == nil, "the requester's id was reissued by the shared undo machinery")
        XCTAssertEqual(
            gateway.frame(of: r), expectedRect(.sixthRight, for: r),
            "the tiled requester returns to the slot it vacated, not its pre-tile frame")
        XCTAssertEqual(canvas.state.slot(of: 1), .sixthBottomLeft)
    }

    func testExpandedSurvivorNeverGrows() {
        let (a, b, _) = tileLeftColumnAndRightThird()
        gateway.focused = b
        controller.handleExpandToggle()
        let expandedFrame = gateway.frame(of: b)

        gateway.focused = a
        controller.handleEvict()

        XCTAssertEqual(
            canvas.state.slot(of: 2), .sixthBottomLeft,
            "the expanded survivor keeps its slot")
        XCTAssertEqual(
            gateway.frame(of: b), expandedFrame,
            "the expanded survivor keeps covering the layout")
        XCTAssertTrue(canvas.state.slot(of: 1) == nil)
    }

    /// Reflow off stops only neighbour growth: a tiled window moving to a
    /// free tile still vacates its old cells, but the survivor stays in its
    /// slot and the vacated cells remain empty.
    func testReflowOffLeavesVacatedCellsEmptyAndTheSurvivorInItsSlot() {
        let off = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 0,
            features: FeaturePolicy(reflowEnabled: { false }))
        let topLeft = off.gateway.addWindow(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        off.gateway.focused = topLeft
        off.controller.handle(slot: .sixthTopLeft)
        let bottomLeft = off.gateway.addWindow(
            frame: CGRect(x: 0, y: 600, width: 800, height: 600))
        off.gateway.focused = bottomLeft
        off.controller.handle(slot: .sixthBottomLeft)

        // The top-left window moves to the free top-right sixth: the
        // top-left cells become a hole, and the bottom-left survivor could
        // grow up into it when reflow is on.
        off.gateway.focused = topLeft
        off.controller.handle(slot: .sixthTopRight)

        XCTAssertEqual(
            off.canvas.state.slot(of: 1), .sixthTopRight,
            "the mover landed on the free sixth")
        XCTAssertNil(
            off.canvas.state.occupant(of: .sixthTopLeft),
            "and vacated the top-left sixth")
        XCTAssertEqual(
            off.canvas.state.slot(of: 2), .sixthBottomLeft,
            "the survivor does not grow into the vacated cells")
        XCTAssertEqual(
            off.gateway.frame(of: bottomLeft),
            GridLayout().rect(for: .sixthBottomLeft, in: Self.screen.visibleFrame),
            "and its frame stayed on the bottom-left tile")
    }
}
