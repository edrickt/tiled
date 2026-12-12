import AppKit
import XCTest
@testable import tiled

/// Controller-level bulk operations and bookkeeping: untile / untileAll /
/// resetDividers / undoLastDisplacement driven through `TilingController` with
/// the fake gateway. Pins the side effects the pure-state tests can't see:
/// restored frames, the one-step undo lifecycle, feedback callbacks, and
/// notice clearing.
final class ControllerBulkOperationTests: XCTestCase {
    /// Deterministic display: written rects are checked against this
    /// rect, never the host Mac's screen.
    private static let screen = ScreenInfo(
        id: ScreenID(rawValue: 1),
        frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        name: "Display 1")

    private var harness: ControllerHarness!
    private var gateway: FakeWindowGateway { harness.gateway }
    private var controller: TilingController { harness.controller }
    private var changeCount = 0
    /// Block-based observers returned by addObserver(forName:) must be
    /// removed explicitly or they leak for the process lifetime.
    private var observers: [NSObjectProtocol] = []

    /// The canvas the test's single display tiles onto: reads go through
    /// the same accessor actions do.
    private var canvas: TilingSpace { harness.canvas }

    override func setUp() {
        super.setUp()
        harness = ControllerHarness(screens: [Self.screen], deathConfirmation: 0)
        controller.onChange = { [weak self] in self?.changeCount += 1 }
    }

    override func tearDown() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers = []
        super.tearDown()
    }

    /// The rect the controller would write for `slot` right now: the live
    /// grid evaluated in the injected screen's visible frame.
    private func expectedRect(_ slot: Slot, for handle: WindowHandle) -> CGRect {
        controller.canvas(for: Self.screen.id).grid.rect(
            for: slot, in: Self.screen.visibleFrame)
    }

    // MARK: Untile restores frames

    func testUntileRestoresSizedFrame() {
        let handle = harness.addFocusedWindow(frame: CGRect(x: 12, y: 34, width: 500, height: 400))
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)

        controller.untile(window: 1)

        XCTAssertTrue(canvas.state.occupants.isEmpty)
        XCTAssertEqual(
            gateway.frame(of: handle), CGRect(x: 12, y: 0, width: 800, height: 500),
            "untile writes the quarter footprint hung from the pre-tile top edge")
    }

    func testUntileUnknownWindowIsSafe() {
        controller.untile(window: 99)
        XCTAssertTrue(canvas.state.occupants.isEmpty)
    }

    func testUntileAllRestoresEveryWindow() {
        let a = harness.addFocusedWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 500, y: 100, width: 700, height: 500))
        gateway.focused = b
        controller.handle(slot: .topRight)
        XCTAssertEqual(canvas.state.tiledWindows.count, 2)

        controller.untileAll()

        XCTAssertTrue(canvas.state.occupants.isEmpty)
        XCTAssertEqual(
            gateway.frame(of: a), CGRect(x: 0, y: 0, width: 800, height: 500))
        XCTAssertEqual(
            gateway.frame(of: b), CGRect(x: 500, y: 100, width: 800, height: 500),
            "untile-all leaves every window at the quarter footprint")
    }

    /// Untile-all re-observes every restored window for its undo chapter.
    /// Those fresh floating records must not silence the restore's late
    /// check: a silent ignore is still narrated, and the check never
    /// rolls the board back (the restore is the recovery).
    func testUntileAllSilentIgnoreIsNarratedAndLeavesTheBoardEmpty() {
        let a = harness.addFocusedWindow(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 500, y: 100, width: 700, height: 500))
        gateway.focused = b
        controller.handle(slot: .topRight)
        XCTAssertEqual(canvas.state.tiledWindows.count, 2)
        gateway.silentIgnore.insert(a)
        let before = harness.verifyFires.count

        controller.untileAll()

        XCTAssertTrue(canvas.state.occupants.isEmpty, "untile-all releases every slot")
        XCTAssertEqual(
            harness.verifyFires.count, before + 2,
            "every restore write schedules its late check")
        for fire in Array(harness.verifyFires[before...]) { fire() }

        XCTAssertEqual(
            canvas.error,
            MenuText.restoreFailureMessage(["TestApp"]),
            "the menu names the window that ignored its restore")
        XCTAssertTrue(
            canvas.state.occupants.isEmpty,
            "the restore check narrates; it never rolls the board back")
    }

    // MARK: Layout-switch undo lifecycle

    func testUndoLayoutSwitchReturnsEvictedWindowsAndTheLayout() {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)

        // Explicit switch: both quarters windows are untiled into one
        // chapter, then b is re-tiled into a sixths slot.
        gateway.focused = b
        controller.handleSwitchLayout(to: .sixths)
        XCTAssertEqual(canvas.undoStack.count, 1)
        XCTAssertEqual(canvas.displacedCount, 2)
        XCTAssertNotNil(canvas.notice)
        XCTAssertTrue(canvas.state.occupants.isEmpty)
        XCTAssertEqual(gateway.frame(of: a)?.origin, CGPoint(x: 0, y: 100))
        XCTAssertEqual(gateway.frame(of: a)?.height, 500)
        XCTAssertEqual(
            gateway.frame(of: a)!.width, 800,
            "the switch always floats at the quarter footprint")
        controller.handle(slotKey: .leftColumn)
        XCTAssertNotNil(canvas.state.occupant(of: .sixthLeft))

        controller.undoLastDisplacement()

        // The chapter's layout returns and both windows re-tile into it;
        // the sixths placement is untiled on the way.
        XCTAssertEqual(canvas.state.layout, .quarters)
        XCTAssertEqual(canvas.state.tiledWindows.count, 2)
        XCTAssertNotNil(canvas.state.occupant(of: .topLeft))
        XCTAssertNotNil(canvas.state.occupant(of: .topRight))
        XCTAssertEqual(
            gateway.frame(of: a), expectedRect(.topLeft, for: a),
            "undo re-tiles the evicted window into its old slot")
        XCTAssertEqual(
            gateway.frame(of: b), expectedRect(.topRight, for: b),
            "undo re-tiles the requester into the slot it left")
        XCTAssertTrue(canvas.undoStack.isEmpty)
        XCTAssertEqual(canvas.displacedCount, 0)
    }

    func testUndoIsSingleStep() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)

        // Switch (one chapter covering both windows), then re-tile b.
        controller.handleSwitchLayout(to: .sixths)
        controller.handle(slotKey: .leftColumn)
        XCTAssertFalse(canvas.undoStack.isEmpty)

        controller.undoLastDisplacement()
        XCTAssertTrue(canvas.undoStack.isEmpty)
        XCTAssertEqual(canvas.state.tiledWindows.count, 2)

        controller.undoLastDisplacement()
        XCTAssertEqual(canvas.state.tiledWindows.count, 2, "second undo is a no-op")
    }

    func testNewSwitchPushesHistoryInsteadOfReplacingIt() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)

        // Switch #1: both quarters windows are untiled into one chapter.
        controller.handleSwitchLayout(to: .sixths)
        XCTAssertEqual(canvas.undoStack.count, 1)
        XCTAssertEqual(canvas.displacedCount, 2)

        // b re-tiles in sixths; then switch #2 back to quarters untiles it
        // into its own chapter. The old undo is NOT gone; history stacks,
        // newest last.
        controller.handle(slotKey: .leftColumn)
        // c is tiled into Quarters bottomRight after switch #2; undo #2
        // restores Sixths and untiles it.
        let c = gateway.addWindow(frame: CGRect(x: 100, y: 100, width: 400, height: 300))
        gateway.focused = c
        controller.handleSwitchLayout(to: .quarters)
        XCTAssertEqual(canvas.undoStack.count, 2)
        XCTAssertEqual(canvas.displacedCount, 1)
        XCTAssertEqual(
            canvas.notice,
            "Switched to Quarters · 1 window untiled. Undo from the Tiled menu.")
        controller.handle(slotKey: .bottomRight)

        controller.undoLastDisplacement()
        XCTAssertEqual(canvas.state.layout, .sixths)
        XCTAssertNotNil(canvas.state.occupant(of: .sixthLeft),
            "undo #2 returns b to its slot")
        XCTAssertNil(canvas.state.slot(of: 3), "the later window is untiled by undo")
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)

        // Walking back again returns the quarters pair: depth, not amnesia.
        controller.undoLastDisplacement()
        XCTAssertEqual(canvas.state.layout, .quarters)
        XCTAssertNotNil(canvas.state.occupant(of: .topLeft))
        XCTAssertNotNil(canvas.state.occupant(of: .topRight))
        XCTAssertTrue(canvas.undoStack.isEmpty, "history exhausted")
    }

    func testUndoHistoryIsBoundedByDepthNotAmnesia() {
        // Seven explicit switches after the first placement; depth 5 drops
        // the oldest two, so exactly five chapters survive. Walking back
        // five times consumes all of them; the sixth undo answers instead
        // of reaching further, and a stack that kept a sixth chapter would
        // answer it instead of a no-op receipt.
        for i in 0..<7 {
            let handle = gateway.addWindow(
                frame: CGRect(x: i * 10, y: i * 10, width: 500, height: 400))
            gateway.focused = handle
            controller.handleSwitchLayout(to: i.isMultiple(of: 2) ? .quarters : .sixths)
            controller.handle(slotKey: .topLeft)
        }
        XCTAssertFalse(canvas.undoStack.isEmpty)
        // The two oldest chapters are gone, so each of these five undos
        // must consume a real chapter. Asserting only the end state (stack
        // empty) also passed with a depth-2 stack, where three of these
        // five calls were silent no-ops.
        for index in 1...5 {
            let receipt = controller.undoAction()
            XCTAssertTrue(
                receipt.performed,
                "undo #\(index) answered a no-op: the depth-5 history lost a chapter")
        }
        XCTAssertFalse(
            !canvas.undoStack.isEmpty,
            "five undos exhaust the depth-5 history")
        let sixth = controller.undoAction()
        XCTAssertFalse(sixth.performed, "the sixth undo answers, not silence")
        XCTAssertEqual(sixth.announcement, "Nothing to undo: a later change replaced it.")
    }

    func testEmptyUndoStackAnswersInsteadOfSilence() {
        harness.addFocusedWindow()
        XCTAssertTrue(canvas.undoStack.isEmpty)
        let receipt = controller.undoAction()
        XCTAssertFalse(receipt.performed, "an empty undo still answers")
        XCTAssertEqual(receipt.announcement, "Nothing to undo: a later change replaced it.")
    }

    func testSwitchWithNoWindowsOffersNoUndo() {
        let receipt = controller.handleSwitchLayout()

        XCTAssertEqual(canvas.state.layout, .sixths)
        XCTAssertEqual(canvas.notice, "Switched to Sixths.")
        XCTAssertEqual(receipt.announcement, "Switched to Sixths.")
        XCTAssertTrue(canvas.undoStack.isEmpty)
        XCTAssertEqual(canvas.displacedCount, 0)
    }

    func testUndoAfterRequesterDied() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)
        controller.handleSwitchLayout(to: .sixths)
        controller.handle(slotKey: .leftColumn)

        // The user closes the switched window before undoing.
        gateway.kill(b)
        controller.undoLastDisplacement()

        XCTAssertEqual(canvas.state.layout, .quarters, "the chapter's layout returns")
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)
        XCTAssertNotNil(canvas.state.occupant(of: .topLeft),
            "the live chapter member returns to its slot")
        XCTAssertNil(canvas.state.slot(of: 2))
        XCTAssertNil(canvas.state.occupant(of: .sixthLeft))
        XCTAssertEqual(
            canvas.notice,
            "Undid displacement · back to Quarters · 1 window restored.")
    }

    func testUndoAfterEvicteeDied() {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)
        controller.handleSwitchLayout(to: .sixths)
        controller.handle(slotKey: .leftColumn)

        gateway.kill(a)
        controller.undoLastDisplacement()

        XCTAssertNil(canvas.error, "a layout restore with one dead member is still performed")
        XCTAssertEqual(canvas.state.layout, .quarters)
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)
        XCTAssertNotNil(canvas.state.occupant(of: .topRight),
            "the live chapter member returns; the dead one is skipped")
        XCTAssertTrue(canvas.undoStack.isEmpty)
    }

    func testSizedTopEdgeSurvivesLayoutSwitches() {
        let handle = harness.addFocusedWindow(frame: CGRect(x: 21, y: 43, width: 510, height: 320))
        controller.handleSwitchLayout(to: .quarters)
        controller.handle(slotKey: .topLeft)

        // Each explicit switch leaves the sized footprint hung from the
        // pre-tile top edge, and the next placement records that frame as
        // the new pre-tile: untiling still returns the window to its
        // original top edge, never a tile rect from another layout.
        controller.handleSwitchLayout(to: .sixths)
        controller.handle(slotKey: .leftColumn)
        controller.handleSwitchLayout(to: .quarters)
        controller.handle(slotKey: .rightColumn)
        let id = controller.registeredID(for: handle)!
        XCTAssertEqual(canvas.state.slot(of: id), .rightHalf)

        controller.untile(window: id)
        XCTAssertEqual(
            gateway.frame(of: handle), CGRect(x: 21, y: 0, width: 800, height: 500),
            "untile keeps the original top edge at the layout's footprint")
    }

    func testUntileAllStartsItsOwnUndoChapter() {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)

        // Untile-all starts its own undo chapter: the bulk dissolve is
        // itself undoable (the notice + ⌃⌥⇧⌘Z carry it). Both windows are
        // tiled, so the chapter covers both.
        controller.untileAll()
        XCTAssertFalse(canvas.undoStack.isEmpty, "untile-all is itself undoable")
        XCTAssertEqual(canvas.displacedCount, 2)
        XCTAssertEqual(canvas.notice, "Untiled 2 windows. Undo from the Tiled menu.")
        controller.undoLastDisplacement()
        // Undo re-tiles each dissolved window into its slot (under fresh
        // ids, since untile-all cleared the records, so the canvas
        // reissues them, exactly as it does for pruned undo handles). The
        // arrangement returns, and the chapter is consumed.
        XCTAssertNotNil(
            canvas.state.occupant(of: .topLeft),
            "undo re-tiles the dissolved window into its slot")
        XCTAssertNotNil(
            canvas.state.occupant(of: .topRight),
            "both dissolved windows return under fresh ids")
        XCTAssertTrue(canvas.undoStack.isEmpty, "the chapter is consumed")
    }

    // MARK: Slot receipts

    func testSlotNoFocusedWindowReturnsAReceipt() {
        gateway.focused = nil

        let receipt = controller.handle(slot: .topLeft)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement, "No focused window: click a window first.")
    }

    func testSlotAlreadyTiledReturnsAReceiptThatNamesTheSlot() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)

        let receipt = controller.handle(slot: .topLeft)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(receipt.announcement, "Top Left: already there.")
    }

    func testSlotRefusedReturnsAReceiptThatNamesTheWindow() {
        let handle = harness.addFocusedWindow()
        gateway.refuseNextWrites(handle)

        let receipt = controller.handle(slot: .topLeft)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement,
            "TestApp couldn't be tiled: the app refused to resize it.")
    }

    func testUntileWithRefusedRestoreReportsTheWindow() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.refuseNextWrites(handle)

        controller.untile(window: 1)

        XCTAssertEqual(
            canvas.error,
            "Couldn't restore \u{201C}TestApp\u{201D}: it may still be sitting in its old tile.")
        XCTAssertEqual(
            canvas.state.slot(of: 1), .topLeft,
            "the refused window keeps the slot it visibly holds")
    }

    func testUntileAllWithRefusedRestoresReportsPlural() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)
        gateway.refuseNextWrites(gateway.issued[0])
        gateway.refuseNextWrites(gateway.issued[1])

        controller.untileAll()

        XCTAssertEqual(
            canvas.error,
            "Couldn't restore 2 windows: they may still be sitting in their old tiles.")
        XCTAssertTrue(canvas.state.occupants.isEmpty)
    }

    func testNoopHotkeyPreservesNotices() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)
        controller.handleSwitchLayout(to: .sixths)
        controller.handle(slotKey: .leftColumn)
        // A splitter restore is a live receipt: it leaves a notice behind.
        controller.resetOrRestoreSplitters()
        XCTAssertTrue(controller.resetOrRestoreSplitters().performed)
        XCTAssertNotNil(canvas.notice)

        // Strict no-op: no state, error, or menu side effects; the receipt
        // answers once, but the notice survives untouched.
        let receipt = controller.handle(slotKey: .leftColumn)

        XCTAssertNotNil(canvas.notice, "no-op must not clear the notice")
        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(receipt.announcement, "Left Third: already there.")
    }

    func testFocusBringsWindowForwardAndIgnoresUnknownIDs() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)
        gateway.focused = nil

        controller.focus(window: 2)
        XCTAssertEqual(gateway.focused, b)

        controller.focus(window: 99)
        XCTAssertEqual(gateway.focused, b, "unknown id changes nothing")
    }

    func testSilentlyIgnoringAppTilesStatefully() {
        let handle = harness.addFocusedWindow()
        let original = gateway.frame(of: handle)!
        gateway.silentIgnore.insert(handle)

        controller.handle(slot: .topLeft)

        XCTAssertEqual(canvas.state.slot(of: 1), .topLeft,
            "the gateway reported success, so occupancy commits")
        XCTAssertNil(canvas.error, "no refusal: the write 'succeeded'")
        XCTAssertEqual(gateway.frame(of: handle), original,
            "the app ignored the resize; screen and state disagree until the next assertion")
    }

    /// The untile's pre-tile restore is written through the shared policy
    /// with no convergence check, and the record is gone by the time a
    /// late check could judge it: an app that reports success and never
    /// moves left a floating window in the tile a neighbour then grew
    /// over, with no error anywhere. The restore now schedules its own
    /// check, and the check narrates the ignore as the refusal it is.
    func testUntileOfASilentlyIgnoringAppIsVerifiedAndNarrated() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        let tiledFrame = gateway.frame(of: handle)!
        gateway.silentIgnore.insert(handle)
        let before = harness.verifyFires.count

        controller.untile(window: id)

        XCTAssertEqual(
            harness.verifyFires.count, before + 1,
            "the restore write needs a late check")
        XCTAssertNil(canvas.state.slot(of: id), "the untile released the slot")

        harness.verifyFires.last?()

        XCTAssertEqual(
            gateway.frame(of: handle), tiledFrame,
            "the app never moved the window out of its old tile")
        XCTAssertNotNil(
            canvas.error,
            "the menu must say the restore did not land, not claim a clean board")
    }

    /// A slot key pressed on a window whose frame will not read answers
    /// honestly: tiling it would record no pre-tile frame, so the untile
    /// could never send it home and a neighbour would grow over it.
    func testSlotKeyWithAnUnreadableFrameIsRefusedNotTiled() {
        let handle = harness.addFocusedWindow()
        gateway.hideFrames.insert(handle)

        let receipt = controller.handle(slotKey: .topLeft)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement, "Couldn't read that window's frame, so it wasn't tiled.")
        XCTAssertTrue(canvas.state.occupants.isEmpty, "nothing was tiled")
    }

    /// The menu renders the canvas's notice, not the one-shot receipt:
    /// a no-frame refusal has to land there and clear an older error, or
    /// the board keeps describing a different action.
    func testSlotNoFrameSentenceLandsInTheCanvasNoticeAndMenu() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let refused = harness.addFocusedWindow(
            frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.refuseNextWrites(refused)
        controller.handle(slot: .topRight)
        XCTAssertNotNil(canvas.error, "the older refusal is the prior error")
        let zero = gateway.addWindow(frame: .zero)
        gateway.focused = zero

        let receipt = controller.handle(slotKey: .bottomLeft)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(canvas.notice, MenuText.tileNoFrameAnnouncement())
        XCTAssertNil(canvas.error, "the no-frame refusal supersedes the older error")
        XCTAssertEqual(
            menuNotice(), MenuText.tileNoFrameAnnouncement(),
            "the menu snapshot carries the same sentence")
    }

    /// The expand toggle's no-frame refusal is the same story: the notice
    /// survives on the canvas, the older error goes, and the menu shows
    /// the sentence the user heard.
    func testExpandNoFrameSentenceLandsInTheCanvasNoticeAndMenu() {
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let refused = harness.addFocusedWindow(
            frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.refuseNextWrites(refused)
        controller.handle(slot: .topRight)
        XCTAssertNotNil(canvas.error, "the older refusal is the prior error")
        let zero = gateway.addWindow(frame: .zero)
        gateway.focused = zero

        let receipt = controller.handleExpandToggle()

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(receipt.announcement, MenuText.expandNoFrameAnnouncement())
        XCTAssertEqual(canvas.notice, MenuText.expandNoFrameAnnouncement())
        XCTAssertNil(canvas.error, "the no-frame refusal supersedes the older error")
        XCTAssertEqual(
            menuNotice(), MenuText.expandNoFrameAnnouncement(),
            "the menu snapshot carries the same sentence")
    }

    /// The menu pass a real presenter builds: the canvas notice is the
    /// overlay input, so a test reads exactly what the menu row would.
    private func menuNotice() -> String? {
        let reads = MenuReads(
            space: controller.focusedTilingSpace, controller: controller,
            isTrusted: true, failedActions: [],
            binding: { $0.defaultBinding })
        return MenuModel.Snapshot(reads: reads, notice: canvas.notice).notice
    }

    func testTiledWindowsInfoIsSortedBySlot() {
        // Tile in reverse slot order; presentation must sort by rawValue.
        harness.addFocusedWindow()
        controller.handle(slot: .topRight)
        let b = gateway.addWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        gateway.focused = b
        controller.handle(slot: .topLeft)

        XCTAssertEqual(
            controller.tiledWindowsInfo.map(\.slot),
            [.topLeft, .topRight])
    }

    // MARK: Reset dividers

    func testResetDividersRestoresDefaultsAndRetiles() {
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 0, isMouseDown: { true })
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        // Drag TL's right edge (echo tick, then escape) to move columnSplit.
        var echo = gateway.frame(of: a)!
        echo.size.width -= 10
        gateway.simulateChange(a, to: echo)
        var dragged = gateway.frame(of: a)!
        dragged.size.width -= 60
        gateway.simulateChange(a, to: dragged)
        XCTAssertNotEqual(canvas.grid.columnSplit, 0.5, "drag moved the splitter")

        controller.resetOrRestoreSplitters()

        XCTAssertEqual(canvas.grid, GridLayout())
        XCTAssertEqual(
            gateway.frame(of: a), expectedRect(.topLeft, for: a),
            "reset re-tiles occupants at the default grid")
        XCTAssertNil(canvas.error)
        // One destructive action, one receipt: the reset parks the
        // displaced fractions for a one-step restore.
        XCTAssertTrue(canvas.hasSplitterBackup, "reset keeps receipts")
        XCTAssertTrue(
            controller.resetOrRestoreSplitters().performed, "the backup restores")
        XCTAssertNotEqual(
            canvas.grid.columnSplit, 0.5, accuracy: 0.001,
            "restore returns the dragged splitter")
        XCTAssertFalse(
            canvas.hasSplitterBackup, "restoring consumes the backup")
        XCTAssertTrue(
            controller.resetOrRestoreSplitters().performed,
            "with no backup the same press resets again")
        XCTAssertTrue(canvas.hasSplitterBackup, "that reset parked a new backup")
    }

    func testResetOrRestoreSplittersReturnsOneReceiptAndKeepsTheBackup() {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        var echo = gateway.frame(of: a)!
        echo.size.width -= 10
        gateway.simulateChange(a, to: echo)
        var dragged = gateway.frame(of: a)!
        dragged.size.width -= 60
        gateway.simulateChange(a, to: dragged)
        let draggedGrid = canvas.grid

        let reset = controller.resetOrRestoreSplitters()

        XCTAssertTrue(reset.performed)
        XCTAssertEqual(reset.announcement, "Splitters reset to even splits.")
        XCTAssertTrue(canvas.hasSplitterBackup)

        let restore = controller.resetOrRestoreSplitters()

        XCTAssertTrue(restore.performed)
        XCTAssertEqual(
            restore.announcement, "Splitters restored to their pre-reset positions.")
        XCTAssertEqual(canvas.grid, draggedGrid)
        XCTAssertFalse(canvas.hasSplitterBackup, "the restore consumes the backup")
    }

    /// Reset Splitters was the one action that did not prune first, so a
    /// window whose destroy report had not arrived yet was still written by
    /// the reassert and the receipt blamed its app for a refusal about a
    /// window that no longer exists.
    func testResetSplittersPrunesADeadWindowInsteadOfBlamingItsApp() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let survivor = harness.addFocusedWindow(
            frame: CGRect(x: 900, y: 0, width: 700, height: 500))
        controller.handle(slot: .topRight)
        gateway.kill(handle)

        let receipt = controller.resetOrRestoreSplitters()

        XCTAssertEqual(
            canvas.state.occupants.count, 1,
            "the dead window released its slot; the live window remains")
        XCTAssertNil(
            canvas.error,
            "no app was falsely accused, got: \(String(describing: canvas.error))")
        XCTAssertTrue(receipt.performed, "a live occupant still has splitters to reset")
        XCTAssertEqual(
            canvas.state.occupant(of: .topRight),
            controller.registeredID(for: survivor))
    }

    func testResetOrRestoreSplittersReportsARefusalAsNotPerformed() {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        var echo = gateway.frame(of: a)!
        echo.size.width -= 10
        gateway.simulateChange(a, to: echo)
        var dragged = gateway.frame(of: a)!
        dragged.size.width -= 60
        gateway.simulateChange(a, to: dragged)
        gateway.refuseNextWrites(a)

        let receipt = controller.resetOrRestoreSplitters()

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement,
            "Couldn't move that window: the app refused to resize it.")
    }

    func testResetDividersReportsRefusals() {
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 0, isMouseDown: { true })
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 700, height: 500))
        gateway.focused = b
        controller.handle(slot: .topRight)
        // Move the splitter so reset has real writes to perform.
        var echo = gateway.frame(of: a)!
        echo.size.width -= 10
        gateway.simulateChange(a, to: echo)
        var dragged = gateway.frame(of: a)!
        dragged.size.width -= 60
        gateway.simulateChange(a, to: dragged)
        XCTAssertNotEqual(canvas.grid.columnSplit, 0.5)

        gateway.refuseNextWrites(a)
        controller.resetOrRestoreSplitters()

        XCTAssertEqual(
            canvas.error,
            "Couldn't move that window: the app refused to resize it.",
            "the re-assertion refusal surfaces, never silence")
    }

    func testResetDividersReportsRefusalsInPlural() {
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 0, isMouseDown: { true })
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 700, height: 500))
        gateway.focused = b
        controller.handle(slot: .topRight)
        // Move the splitter so reset has real writes to perform.
        var echo = gateway.frame(of: a)!
        echo.size.width -= 10
        gateway.simulateChange(a, to: echo)
        var dragged = gateway.frame(of: a)!
        dragged.size.width -= 60
        gateway.simulateChange(a, to: dragged)
        XCTAssertNotEqual(canvas.grid.columnSplit, 0.5)

        // Two apps refuse at once: the refusal names the count instead of
        // reusing the singular sentence. Both windows must actually be
        // written — a window already on its tile rect is skipped as a
        // no-op — so park them far from any tile first.
        let farAway = CGRect(x: -9_999, y: -9_999, width: 1, height: 1)
        gateway.simulateSilentChange(a, to: farAway)
        gateway.simulateSilentChange(b, to: farAway)
        gateway.refuseNextWrites(a)
        gateway.refuseNextWrites(b)
        controller.resetOrRestoreSplitters()

        XCTAssertEqual(
            canvas.error,
            "Couldn't move 2 windows: an app refused to resize.")
    }

    // MARK: Ghost cleanup & screen changes

    func testPruneDropsDeadWindows() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)

        gateway.kill(handle)
        controller.pruneDeadWindows()

        XCTAssertTrue(canvas.state.occupants.isEmpty)
    }

    func testPruneOfUntiledBirthRaisesNothing() {
        // The floating-window reorder bug: with tiled windows holding the
        // layout, opening floating apps (births) and closing one must not
        // raise the tiled occupants over the floating window in use.
        // A birth release has no restored window to put below, so no raise.
        harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let floatingInUse = gateway.simulateWindowCreated(
            frame: CGRect(x: 200, y: 200, width: 600, height: 400))
        let floatingClosing = gateway.simulateWindowCreated(
            frame: CGRect(x: 300, y: 300, width: 500, height: 350))
        gateway.focused = floatingInUse
        gateway.clearRaiseCalls()
        XCTAssertEqual(gateway.zOrder.last, floatingClosing, "newest floating starts on top")

        gateway.kill(floatingClosing)
        // Untiled records are the prune timer's sweep: an action probes
        // only records that hold a slot, since only those can keep one.
        controller.pruneDeadWindows(allRecords: true)

        XCTAssertTrue(gateway.raiseCalls.isEmpty, "releasing an untiled birth raises nothing")
        XCTAssertEqual(
            gateway.zOrder.last, floatingInUse,
            "the floating window in use stays on top of the tiled layout")
    }

    func testPruneOfDeadTiledWindowRaisesNothing() {
        // A tiled window that died is gone: its survivors grow, but no
        // restored window stays behind to put below, so raising would only
        // bury an unrelated floating window the user is using.
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = harness.addFocusedWindow()
        controller.handle(slot: .bottomLeft)
        let floating = gateway.simulateWindowCreated(
            frame: CGRect(x: 200, y: 200, width: 600, height: 400))
        gateway.focused = floating
        gateway.clearRaiseCalls()

        gateway.kill(a)
        controller.pruneDeadWindows()

        XCTAssertTrue(gateway.raiseCalls.isEmpty, "releasing a dead window raises nothing")
        XCTAssertEqual(gateway.zOrder.last, floating, "the floating window stays on top")
        _ = b
    }

    // MARK: Destroyed notifications

    func testDestroyedNotificationReleasesTheSlotAtOnce() {
        // The reported latency bug: a window closed by its app (Firefox
        // merging a dragged tab out of it) left the tile occupied until
        // the 5s prune tick plus the 3s death confirmation completed.
        // The OS's AXUIElementDestroyed notification is the window's own
        // report: run the death check now, and when it agrees, release
        // without waiting for either.
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 700, height: 500))
        gateway.focused = b
        controller.handle(slot: .topRight)
        XCTAssertEqual(canvas.state.tiledWindows.count, 2)
        changeCount = 0

        gateway.kill(a)
        gateway.simulateDestroyed(a)

        XCTAssertEqual(canvas.state.tiledWindows.count, 1, "the dead window released its slot")
        XCTAssertGreaterThan(changeCount, 0, "the release announced itself for a menu/icon refresh")
    }

    func testDestroyedNotificationForALiveElementKeepsTheSlot() {
        // Element churn: an app can destroy and recreate its window
        // elements while the window lives (display changes are the
        // known live case). The notification only accelerates the check;
        // a live verdict must not untile anything.
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)

        gateway.simulateDestroyed(handle)

        XCTAssertEqual(canvas.state.tiledWindows.count, 1)
    }

    func testDestroyedNotificationWithUnknownLivenessKeepsTheSlot() {
        // The lid-cycle transient: probes fail for live windows
        // mid-teardown and the death standard answers unknown. A
        // destroyed report must not force a prune the standard still
        // calls a maybe.
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.busy.insert(handle)

        gateway.simulateDestroyed(handle)

        XCTAssertEqual(canvas.state.tiledWindows.count, 1, "a maybe never untiles")
    }

    func testWindowServerConfirmedCloseReleasesTheSlotOnTheReport() {
        // A close is the one death reading the window server settles on
        // the spot: the window leaves the server's list at once, so the
        // freed cells reflow to the survivor with no confirmation wait.
        // `kill` marks the window gone from both oracles, the reading a
        // real close produces.
        var awake: TimeInterval = 100
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 3, uptime: { awake })
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        // Tiling the window armed its own convergence check; only a
        // schedule made after this point could be the death confirmation.
        let firesBefore = harness.verifyFires.count

        gateway.kill(handle)
        gateway.simulateDestroyed(handle)

        XCTAssertTrue(
            canvas.state.occupants.isEmpty,
            "a corroborated close releases the slot without waiting")
        XCTAssertNil(controller.registeredID(for: handle), "the record was released")
        XCTAssertFalse(controller.hasPendingDeath(id), "nothing was left pending")
        XCTAssertEqual(
            harness.verifyFires.count, firesBefore,
            "the release schedules no death confirmation")
    }

    func testServerListRemovalTrailingTheReportReleasesOnTheRecheck() {
        // The close's removal from the window server's list can trail the
        // destroyed report by a beat: live traces showed Terminal and
        // TextEdit windows still listed on the first ask and gone a beat
        // later, and reading that as "not corroborated" paid the full
        // confirmation window on an ordinary close. The re-check chain
        // must release the slot the moment the list drops the window.
        var awake: TimeInterval = 100
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 3, uptime: { awake })
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        // Model the trailing removal: the element reads dead at the
        // report (element churn) while the window server still names the
        // window; the list only drops it afterwards.
        gateway.probeDead.insert(handle)
        gateway.simulateDestroyed(handle)

        XCTAssertEqual(
            canvas.state.tiledWindows.count, 1,
            "a window the list still names is not released on the report")
        XCTAssertTrue(controller.hasPendingDeath(id), "the report started the clock")

        // The window server finishes the removal: the list drops it.
        gateway.kill(handle)
        harness.fireAllServerPolls()

        XCTAssertTrue(
            canvas.state.occupants.isEmpty,
            "the re-check released the slot on the first absence it read")
        XCTAssertNil(controller.registeredID(for: handle), "the record was released")
        XCTAssertFalse(controller.hasPendingDeath(id))
    }

    func testDisplayTeardownReportStillWaitsForTheConfirmationWindow() {
        // The report that is not a close: a display teardown churns a live
        // window's element, so Accessibility reads dead while the window
        // server still lists the window. The slot must survive until the
        // confirmation probe reads dead too.
        var awake: TimeInterval = 100
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 3, uptime: { awake })
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        gateway.probeDead.insert(handle)

        gateway.simulateDestroyed(handle)

        XCTAssertEqual(
            canvas.state.tiledWindows.count, 1,
            "a report the window server does not corroborate keeps the slot")
        XCTAssertTrue(controller.hasPendingDeath(id), "the report started the clock")

        // The report's re-checks run first: a teardown lists the window
        // the whole time, so every ask still names it and the chain
        // exhausts into the confirmation check.
        harness.fireAllServerPolls()

        awake += 3
        harness.verifyFires.last?()

        XCTAssertTrue(
            canvas.state.occupants.isEmpty,
            "a window still dead at confirmation releases its slot")
    }

    func testReportWithoutAWindowServerIdentityWaitsForTheConfirmation() {
        // An app that does not answer the window-number attribute gives
        // Tiled no window-server identity for the window. Nil is no
        // answer, never absence, so the confirmation window decides.
        var awake: TimeInterval = 100
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 3, uptime: { awake })
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        gateway.kill(handle)
        gateway.windowServerUnknown.insert(handle)

        gateway.simulateDestroyed(handle)

        XCTAssertEqual(
            canvas.state.tiledWindows.count, 1,
            "an unanswerable window-server read is not an absence")
        XCTAssertTrue(controller.hasPendingDeath(id))

        // Nil answers never release; the re-check chain exhausts into the
        // confirmation check.
        harness.fireAllServerPolls()

        awake += 3
        harness.verifyFires.last?()

        XCTAssertTrue(canvas.state.occupants.isEmpty, "the confirmation releases it")
    }

    func testAppTerminationReleasesTheSlotsOnTheNotification() {
        // An app that quits (a single-window app's Cmd+W among them)
        // takes its windows with it. The termination notification is the
        // one death reading that needs no window-server corroboration:
        // the slots free on the spot, not at the next prune sweep — the
        // lag a quitting app's close otherwise showed.
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 700, height: 500))
        gateway.focused = b
        controller.handle(slot: .topRight)
        XCTAssertEqual(canvas.state.tiledWindows.count, 2)

        gateway.simulateAppTerminated(pid: 4242, killing: [a, b])

        XCTAssertTrue(
            canvas.state.occupants.isEmpty,
            "a terminated app's slots free on the notification")
        XCTAssertNil(canvas.state.slot(of: 1))
        XCTAssertNil(canvas.state.slot(of: 2))
    }

    func testAppTerminationReleasesTheWholeAppInOneReflowAndChapter() {
        // Three tiled windows of one app: the two left-column sixths and
        // the middle third. Releasing the two left windows one at a time
        // never lets the middle third merge into a whole slot; releasing
        // the set frees the column together, so the middle third grows
        // into the left two-thirds and one chapter covers it.
        let a = harness.addFocusedWindow()
        controller.handle(slot: .sixthTopLeft)
        let b = harness.addFocusedWindow(frame: CGRect(x: 0, y: 300, width: 400, height: 300))
        controller.handle(slot: .sixthBottomLeft)
        let c = harness.addFocusedWindow(frame: CGRect(x: 500, y: 0, width: 400, height: 600))
        controller.handle(slot: .sixthMiddle)

        // Only the two left windows die: the middle third survives and
        // grows into the freed column.
        harness.gateway.simulateAppTerminated(
            pid: 4242, killing: [a, b])

        XCTAssertNil(canvas.state.slot(of: 1))
        XCTAssertNil(canvas.state.slot(of: 2))
        XCTAssertEqual(
            canvas.state.slot(of: 3), .sixthsLeftTwoThirds,
            "the survivor absorbs the whole freed column once")
        XCTAssertEqual(
            canvas.undoStack.count, 1,
            "one termination is one reflow chapter")
        XCTAssertEqual(
            harness.gateway.frame(of: c), expectedRect(.sixthsLeftTwoThirds, for: c),
            "the survivor takes the grown slot's frame")
    }

    func testAppTerminationLeavesUntiledBirthsAlone() {
        // Untiled windows have no slot to free: the termination pass
        // releases records only, and a birth the user never tiled just
        // stops existing with its app.
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let untiled = gateway.addWindow(frame: CGRect(x: 0, y: 600, width: 400, height: 300))

        gateway.simulateAppTerminated(pid: 4242, killing: [handle, untiled])

        XCTAssertTrue(canvas.state.occupants.isEmpty, "the tiled slot freed")
        XCTAssertEqual(
            gateway.releaseCalls, [handle],
            "the tiled handle is handed back; the untiled birth is not touched")
    }

    func testPruneReleasesAClosedWindowOnItsFirstDeadReading() {
        // The prune path reads the same oracle: a window the window server
        // no longer lists does not need a second tick to confirm it.
        var awake: TimeInterval = 100
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 3, uptime: { awake })
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)

        gateway.kill(handle)
        controller.pruneDeadWindows()

        XCTAssertTrue(
            canvas.state.occupants.isEmpty,
            "a corroborated absence releases the slot on the first tick")
    }

    func testDestroyedReportKeepsTheSlotWhenTheWindowAnswersAtConfirmation() {
        // The same churn, but the window is still there: the confirmation
        // probe finds it alive, so the report must not untile it after all.
        var awake: TimeInterval = 100
        harness = ControllerHarness(
            screens: [Self.screen], deathConfirmation: 3, uptime: { awake })
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        gateway.probeDead.insert(handle)

        gateway.simulateDestroyed(handle)

        XCTAssertEqual(canvas.state.tiledWindows.count, 1)
        XCTAssertTrue(controller.hasPendingDeath(id))

        // The re-checks never release a listed window; they hand back to
        // the confirmation probe, which finds the window alive.
        harness.fireAllServerPolls()

        awake += 3
        gateway.probeDead.remove(handle)
        harness.verifyFires.last?()

        XCTAssertEqual(
            canvas.state.tiledWindows.count, 1,
            "the window answered at confirmation: its slot stays")
        XCTAssertFalse(controller.hasPendingDeath(id), "the recovered probe clears the clock")
    }

    // MARK: Review follow-ups on the restore check (TE-02)

    /// A restore's late check must go quiet once the window is managed
    /// again: re-tiling it into the same slot within the check's delay puts
    /// its live frame back where the tile was, which the check would
    /// otherwise read as a silent ignore.
    func testTheRestoreCheckIsSilentOnceTheWindowIsTiledAgain() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        gateway.silentIgnore.insert(handle)
        controller.untile(window: id)
        guard harness.verifyFires.count >= 2 else {
            return XCTFail("the restore should schedule its check")
        }
        let restoreCheck = harness.verifyFires[1]

        gateway.silentIgnore.remove(handle)
        controller.handle(slot: .topLeft)
        XCTAssertEqual(
            canvas.state.slot(of: controller.registeredID(for: handle)!), .topLeft,
            "the window is tiled again, under a fresh id")

        restoreCheck()

        XCTAssertNil(
            canvas.error,
            "a re-tiled window is not a window that ignored its restore")
    }

    /// A restore's late check captures the canvas key at schedule time.
    /// The display names its Space and the withheld canvas is healed
    /// before the check fires; the silent-ignore failure must follow the
    /// window to the named canvas instead of vanishing into a key that no
    /// longer exists.
    func testTheRestoreCheckFollowsAHealedCanvasInsteadOfDroppingItsFailure() {
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: handle)!
        gateway.silentIgnore.insert(handle)
        controller.untile(window: id)
        guard let restoreCheck = harness.verifyFires.last else {
            return XCTFail("the restore should schedule its check")
        }

        // A second window tiles on the withheld fallback, then the display
        // names its Space: the next focus resolution re-keys the canvas.
        let other = harness.addFocusedWindow(
            frame: CGRect(x: 900, y: 100, width: 500, height: 400))
        controller.handle(slot: .topLeft)
        let space = SpaceID(rawValue: 201)
        gateway.activeSpaces = [Self.screen.displayID: space]
        controller.handle(slotKey: .topRight)
        let named = TilingSpaceKey(screen: Self.screen.id, space: space)
        XCTAssertEqual(
            controller.canvas(for: named).state.slot(of: controller.registeredID(for: other)!),
            .topRight,
            "the heal moved the second window onto the named canvas")

        restoreCheck()

        XCTAssertEqual(
            controller.canvas(for: named).error,
            MenuText.restoreFailureMessage(["TestApp"]),
            "the silent-ignore error lands on the named canvas the window moved to")
    }

    func testTileHereAfterTheRowsWindowDiedAnswersInsteadOfTilingTheSlot() {
        let rowWindow = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let rowID = controller.registeredID(for: rowWindow)!
        let other = harness.addFocusedWindow(
            frame: CGRect(x: 900, y: 100, width: 500, height: 400))
        gateway.kill(rowWindow)

        let receipt = controller.handleTileHere(window: rowID)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement, MenuText.tileHereNoLongerTiledAnnouncement())
        XCTAssertEqual(
            receipt.notice, receipt.announcement,
            "the receipt carries the sentence it says")
        XCTAssertEqual(
            canvas.notice, receipt.announcement,
            "the focused canvas notice carries it too, so the menu is not silent")
        XCTAssertNil(
            canvas.state.slot(of: controller.registeredID(for: other) ?? 0),
            "the focused window was not tiled into the dead row's slot")
    }

    func testPruneTimerFiresAndReleasesSlots() {
        // The repeating timer, shrunk: the wiring (schedule → fire → prune
        // → onChange when the count changed) is what the nil-interval tests
        // bypass by driving pruneDeadWindows directly. The harness captures
        // the tick instead of the test waiting out a wall-clock interval.
        harness = ControllerHarness(
            screens: [Self.screen], pruneInterval: 0.05, deathConfirmation: 0)
        var changes = 0
        controller.onChange = { changes += 1 }
        let handle = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        XCTAssertEqual(canvas.state.tiledWindows.count, 1)

        gateway.kill(handle)
        XCTAssertEqual(
            harness.pruneFires.count, 1,
            "the controller scheduled one repeating prune tick")
        harness.pruneFires.last?()

        XCTAssertTrue(
            canvas.state.occupants.isEmpty,
            "the timer pruned the ghost")
        XCTAssertGreaterThan(changes, 1, "prune announced the change for a menu refresh")
    }

    func testScreenChangeReassertsLayout() {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 0, width: 700, height: 500))
        gateway.focused = b
        controller.handle(slot: .topRight)

        let reasserted = XCTestExpectation(description: "screen change reassert")
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in
            reasserted.fulfill()
        }
        observers.append(token)
        NotificationCenter.default.post(
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        wait(for: [reasserted], timeout: 1.0)

        XCTAssertEqual(
            gateway.frame(of: a), expectedRect(.topLeft, for: a),
            "windows stay on-grid after a display change")
        XCTAssertEqual(
            gateway.frame(of: b), expectedRect(.topRight, for: b))
    }
}
