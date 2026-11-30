import AppKit
import CoreGraphics
import XCTest

@testable import tiled

/// Characterization of the surfaces that read the visible canvases before
/// `CanvasDirectory` owns them. A display can hold two canvases at once:
/// the identified Space and the per-display fallback it tiled on while
/// the window server withheld the Space id. These tests pin which canvas
/// each surface names, including the deliberate disagreement between the
/// manage list (both canvases) and a display-scoped action (the identified
/// one once it holds anything).
final class CanvasSurfaceTests: XCTestCase {
    private static let displayID: CGDirectDisplayID = 42
    private static let screen = ScreenInfo(
        id: ScreenID(rawValue: 1),
        frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        name: "Display 1",
        displayID: displayID)
    private static let otherDisplayID: CGDirectDisplayID = 43
    private static let otherScreen = ScreenInfo(
        id: ScreenID(rawValue: 2),
        frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
        name: "Display 2",
        displayID: otherDisplayID)
    private static let namedSpace = SpaceID(rawValue: 101)

    private var gateway: FakeWindowGateway!
    private var controller: TilingController!
    private var withheld: TilingSpaceKey { TilingSpaceKey(screen: Self.screen.id, space: nil) }
    private var named: TilingSpaceKey {
        TilingSpaceKey(screen: Self.screen.id, space: Self.namedSpace)
    }

    override func setUp() {
        super.setUp()
        gateway = FakeWindowGateway()
        controller = TilingController(
            gateway: gateway, pruneInterval: nil,
            screens: { [Self.screen] }, deathConfirmation: 0)
    }

    @discardableResult
    private func addFocusedWindow(
        frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600)
    ) -> WindowHandle {
        let handle = gateway.addWindow(frame: frame)
        gateway.focused = handle
        return handle
    }

    /// The window tiles onto the display's withheld canvas while the
    /// Space table answers nothing; naming the Space afterwards must not
    /// strand it.
    func testWithheldFallbackResolvesTheDisplayCanvasUntilTheNamedSpaceHoldsAnything() {
        let a = addFocusedWindow()
        controller.handle(slot: .topLeft)
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topLeft), a.id,
            "the window tiled onto the display's withheld canvas")

        gateway.activeSpaces = [Self.displayID: Self.namedSpace]

        XCTAssertEqual(
            controller.canvas(for: Self.screen.id).state.occupant(of: .topLeft), a.id,
            "a display action resolves the withheld canvas while the named one is empty")
        XCTAssertEqual(
            controller.focusedTilingSpace, withheld,
            "focus resolves the owning canvas, never a same-display neighbour")
        XCTAssertEqual(
            controller.allTiledWindowsInfo().map(\.id), [a.id],
            "the manage list still reaches the withheld canvas")

        controller.untileAll()
        XCTAssertNil(
            controller.canvas(for: withheld).state.occupant(of: .topLeft),
            "Untile All reaches the withheld canvas")
    }

    /// Once the named canvas holds anything, a display-scoped action
    /// resolves it, while the manage list keeps listing both canvases.
    /// That disagreement is deliberate for now: the menu dedupes rows by
    /// window, so it must see the withheld canvas even when a bulk action
    /// would not touch it.
    func testManageListListsBothCanvasesWhileDisplayActionsUseTheNamedOne() {
        let withheldWindow = addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        let namedWindow = addFocusedWindow()
        controller.handle(slotKey: .topLeft)

        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topLeft), withheldWindow.id)
        XCTAssertEqual(
            controller.canvas(for: named).state.occupant(of: .topLeft), namedWindow.id,
            "the fresh window resolves the named canvas, whose fresh layout is quarters")
        XCTAssertEqual(
            controller.canvas(for: Self.screen.id).state.occupant(of: .topLeft),
            namedWindow.id,
            "the display action resolves the named canvas once it holds anything")
        XCTAssertEqual(
            controller.allTiledWindowsInfo().map(\.id),
            [namedWindow.id, withheldWindow.id],
            "the manage list sources the named canvas first, then the withheld fallback")

        controller.untileAll()
        XCTAssertNil(
            controller.canvas(for: named).state.occupant(of: .topLeft),
            "Untile All dissolves the canvas it resolved")
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topLeft), withheldWindow.id,
            "the withheld canvas survives a display action it did not name")
        XCTAssertEqual(
            controller.allTiledWindowsInfo().map(\.id), [withheldWindow.id],
            "the withheld canvas still reaches the manage list")
    }

    /// The focus-scoped canvas is the display's action key, not the
    /// focused window's owning canvas: once the named canvas holds
    /// anything, the glyph and menu follow it even while the focused
    /// window lives on the withheld canvas. A request from that window
    /// still resolves its own canvas. This is the disagreement the
    /// directory must preserve, not unify.
    func testFocusScopedCanvasUsesTheDisplayActionKeyNotTheWindowsOwnCanvas() {
        let withheldWindow = addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        let namedWindow = addFocusedWindow()
        controller.handle(slotKey: .topLeft)

        gateway.focused = namedWindow
        XCTAssertEqual(controller.focusedTilingSpace, named)

        gateway.focused = withheldWindow
        XCTAssertEqual(
            controller.focusedTilingSpace, named,
            "the glyph follows the display action key, not the window's canvas")
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topLeft), withheldWindow.id,
            "the window still owns its record on the withheld canvas")

        controller.handle(slotKey: .topRight)
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topRight), withheldWindow.id,
            "a request from the window resolves the canvas that owns it")
        XCTAssertEqual(
            controller.canvas(for: named).state.occupant(of: .topLeft), namedWindow.id,
            "the named canvas is untouched by the window's own request")
    }

    /// TO-09: a window tiled while the Space was withheld lives on the
    /// fallback canvas. Once the display names its Space that canvas can
    /// never be written again, so every slot request from the window
    /// committed state and deferred forever while the receipt claimed the
    /// Space the user was looking at was not visible yet.
    func testAWithheldWindowsSlotRequestMigratesToTheNamedCanvas() {
        let window = addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: window)!
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topLeft), id,
            "the window tiled onto the withheld canvas")
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        gateway.clearWrites()

        let receipt = controller.handle(slotKey: .topRight)

        XCTAssertTrue(receipt.performed)
        XCTAssertNil(
            controller.canvas(for: withheld).state.slot(of: id),
            "the stale canvas gave the window up")
        XCTAssertEqual(
            controller.canvas(for: named).state.occupant(of: .topRight), id,
            "the window moved onto the Space the display names")
        XCTAssertFalse(
            gateway.writes.isEmpty,
            "the write landed instead of deferring off the Space in view")
    }

    /// Re-keying never replaces a named canvas that holds anything: a
    /// splitter backup, retained deferred work, or a notice would be lost
    /// with no way to tell the user.
    func testAReKeyNeverDropsTheNamedCanvassSplitterBackup() {
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        let namedWindow = addFocusedWindow()
        controller.handle(slot: .topLeft)
        controller.resetOrRestoreSplitters()
        XCTAssertTrue(
            controller.canvas(for: named).hasSplitterBackup,
            "the named canvas parks a splitter backup")
        controller.untile(window: controller.registeredID(for: namedWindow)!)

        // The display now withholds the Space for a second window, which
        // tiles onto the fallback; naming the Space again must not re-key
        // over the backup.
        gateway.activeSpaces = [:]
        let withheldWindow = addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]

        controller.handle(slot: .topRight)

        XCTAssertTrue(
            controller.canvas(for: named).hasSplitterBackup,
            "the named canvas's backup survives the re-key attempt")
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topRight),
            controller.registeredID(for: withheldWindow),
            "the withheld window keeps the canvas it was on")
    }

    /// The audited hazard (A7): once the display names a Space, a
    /// populated withheld canvas is no longer the display the user sees.
    /// It stays in the manage list, but a display change's reassert must
    /// defer instead of writing those windows against the visible frame
    /// of a Space they are not on.
    func testDisplayChangeDefersAWithheldCanvasOnceTheDisplayNamesASpace() {
        let window = addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        // Off the grid, so the reassert has a write to issue if the
        // canvas is (wrongly) treated as visible.
        gateway.simulateSilentChange(
            window, to: CGRect(x: 60, y: 60, width: 500, height: 400))
        gateway.clearWrites()

        postDisplayChange()

        XCTAssertTrue(
            gateway.writes.isEmpty,
            "applyAll must not write a withheld canvas once the display names a Space")
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topLeft), window.id,
            "the deferred reassert leaves the window tiled on its canvas")
        XCTAssertEqual(
            controller.allTiledWindowsInfo().map(\.id), [window.id],
            "the manage list still reaches the withheld canvas's window")
    }

    /// Untile All resolves the display's withheld canvas while the named
    /// one is empty, but its restore must defer there too; the record is
    /// released and the sized frame lands when the canvas is visible.
    func testUntileAllDefersAWithheldCanvasRestoreOnceTheDisplayNamesASpace() {
        let window = addFocusedWindow()
        controller.handle(slot: .topLeft)
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        gateway.clearWrites()

        let receipt = controller.untileAll()

        XCTAssertTrue(receipt.performed, "a deferral stands, never a refusal")
        XCTAssertTrue(
            gateway.writes.isEmpty,
            "Untile All must not write a withheld canvas once the display names a Space")
        XCTAssertNil(
            controller.canvas(for: withheld).state.occupant(of: .topLeft),
            "the slot is released even though the restore deferred")
        XCTAssertTrue(
            controller.canvas(for: withheld).state.tiledWindows.isEmpty,
            "the deferred untile leaves no tiled window")
        XCTAssertTrue(
            controller.isMarkedStale(withheld),
            "the deferred restore waits for the canvas to become visible")
    }

    /// The Tile Here row's own focus resolution heals the withheld canvas:
    /// the key captured before `focusedTarget()` no longer exists, but the
    /// row's window is still tiled on the Space the display now names. The
    /// action must follow the window instead of answering "no longer
    /// tiled" about a window that never moved.
    func testTileHereFollowsTheRowWindowWhenItsOwnHealMovesTheCanvas() {
        let window = addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: window)!
        XCTAssertEqual(
            controller.canvas(for: withheld).state.slot(of: id), .topLeft,
            "the row's window is tiled on the withheld fallback")
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]

        let receipt = controller.handleTileHere(window: id)

        XCTAssertEqual(receipt.canvas, named)
        XCTAssertEqual(
            receipt.announcement, MenuText.alreadyTiledAnnouncement(slot: .topLeft),
            "the slot request landed on the re-keyed canvas, not the no-longer-tiled answer")
        XCTAssertNotEqual(
            receipt.announcement, MenuText.tileHereNoLongerTiledAnnouncement())
        XCTAssertEqual(
            controller.canvas(for: named).state.slot(of: id), .topLeft,
            "the window kept its tile on the canvas the heal moved it to")
        XCTAssertTrue(
            controller.canvas(for: withheld).state.tiledWindows.isEmpty,
            "no stale fallback canvas keeps a copy of the window")
    }

    /// A no-longer-tiled row must put its sentence on the answering
    /// canvas: a same-canvas receipt is presented through the canvas
    /// notice, so a receipt alone leaves the menu silent. The row lives on
    /// a background display here; the focused canvas owns the answer.
    func testANoLongerTiledRowOnABackgroundCanvasWritesTheFocusedNotice() {
        gateway = FakeWindowGateway()
        controller = TilingController(
            gateway: gateway, pruneInterval: nil,
            screens: { [Self.screen, Self.otherScreen] }, deathConfirmation: 0)
        let leftWindow = addFocusedWindow(
            frame: CGRect(x: 100, y: 100, width: 500, height: 400))
        controller.handle(slot: .topLeft)
        let rightWindow = gateway.addWindow(
            frame: CGRect(x: 2000, y: 100, width: 500, height: 400))
        gateway.focused = rightWindow
        controller.handle(slot: .topLeft)
        let rightID = controller.registeredID(for: rightWindow)!
        let leftWithheld = TilingSpaceKey(screen: Self.screen.id, space: nil)
        let rightWithheld = TilingSpaceKey(screen: Self.otherScreen.id, space: nil)
        XCTAssertEqual(
            controller.canvas(for: rightWithheld).state.slot(of: rightID), .topLeft)
        gateway.focused = leftWindow
        gateway.kill(rightWindow)

        let receipt = controller.handleTileHere(window: rightID)

        XCTAssertFalse(receipt.performed)
        XCTAssertEqual(
            receipt.announcement, MenuText.tileHereNoLongerTiledAnnouncement())
        XCTAssertEqual(
            receipt.canvas, leftWithheld,
            "the focused canvas owns the answer, not the dead row's background canvas")
        XCTAssertEqual(
            controller.canvas(for: leftWithheld).notice, receipt.announcement,
            "the focused canvas's menu notice carries the sentence")
        XCTAssertNil(
            controller.canvas(for: rightWithheld).notice,
            "the dead row's old canvas does not receive the focused answer")
    }

    /// A named canvas's stored layout is content like a splitter backup:
    /// re-keying must not replace an empty Sixths canvas, or the user's
    /// explicit layout choice silently disappears and the fallback's
    /// quarter occupancy lands under it. The fallback stays and its
    /// requests keep deferring.
    func testAReKeyNeverReplacesANamedCanvassLayoutChoice() {
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        controller.handleSwitchLayout(to: .sixths)
        controller.untileAll()
        XCTAssertEqual(controller.canvas(for: named).state.layout, .sixths)
        XCTAssertTrue(controller.canvas(for: named).state.occupants.isEmpty)

        gateway.activeSpaces = [:]
        let window = addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: window)!
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]

        let receipt = controller.handle(slotKey: .topRight)

        XCTAssertEqual(
            controller.canvas(for: named).state.layout, .sixths,
            "the named canvas keeps the layout the user chose")
        XCTAssertTrue(
            controller.canvas(for: named).state.occupants.isEmpty,
            "the fallback's window did not overwrite the named canvas")
        XCTAssertEqual(
            controller.canvas(for: withheld).state.slot(of: id), .topRight,
            "the withheld fallback keeps its window")
        XCTAssertEqual(
            receipt.announcement, MenuText.deferredOffSpaceAnnouncement(),
            "the fallback's request defers rather than merging into the named canvas")
    }

    /// The same content rule for dragged splitter fractions: an empty
    /// named canvas whose grid moved is not replaced by the withheld
    /// fallback, and the fractions survive re-keying.
    func testAReKeyNeverReplacesANamedCanvassSplitterPositions() {
        gateway = FakeWindowGateway()
        var mouseDown = true
        controller = TilingController(
            gateway: gateway, pruneInterval: nil,
            scheduleDragEnd: { _ in {} }, scheduleVerify: { _ in {} },
            screens: { [Self.screen] }, deathConfirmation: 0,
            isMouseDown: { mouseDown })
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        let window = addFocusedWindow()
        controller.handle(slot: .topLeft)
        let id = controller.registeredID(for: window)!
        var echo = gateway.frame(of: window)!
        echo.size.width -= 10
        gateway.simulateChange(window, to: echo)
        var dragged = gateway.frame(of: window)!
        dragged.size.width -= 60
        gateway.simulateChange(window, to: dragged)
        let draggedGrid = controller.canvas(for: named).grid
        XCTAssertNotEqual(
            draggedGrid.columnSplit, 0.5, accuracy: 0.001,
            "the drag moved the named canvas's splitter")
        mouseDown = false
        controller.untile(window: id)
        XCTAssertTrue(controller.canvas(for: named).state.occupants.isEmpty)
        XCTAssertTrue(
            controller.canvas(for: named).undoStack.isEmpty,
            "the canvas holds only its grid, so the content rule is what protects it")

        gateway.activeSpaces = [:]
        let withheldWindow = addFocusedWindow()
        controller.handle(slot: .topLeft)
        let withheldID = controller.registeredID(for: withheldWindow)!
        gateway.activeSpaces = [Self.displayID: Self.namedSpace]

        let receipt = controller.handle(slotKey: .topRight)

        XCTAssertEqual(
            controller.canvas(for: named).grid, draggedGrid,
            "the named canvas's splitter positions survive")
        XCTAssertTrue(
            controller.canvas(for: named).state.occupants.isEmpty,
            "the fallback's window did not overwrite the named canvas")
        XCTAssertEqual(
            controller.canvas(for: withheld).state.slot(of: withheldID), .topRight,
            "the withheld fallback keeps its window")
        XCTAssertEqual(
            receipt.announcement, MenuText.deferredOffSpaceAnnouncement())
    }

    /// A chapter pushed while the Space was withheld is tagged with the
    /// fallback key. Heal moves the chapter to the named canvas; if the
    /// tags stayed behind, undo would re-create the withheld canvas,
    /// defer its writes forever, and still claim the evicted window
    /// returned.
    func testAHealRetagsUndoChaptersSoUndoLandsOnTheNamedCanvas() {
        let evicted = addFocusedWindow(
            frame: CGRect(x: 100, y: 100, width: 500, height: 400))
        controller.handle(slot: .topLeft)
        let requester = addFocusedWindow(
            frame: CGRect(x: 900, y: 100, width: 500, height: 400))
        controller.handle(slot: .topLeft)
        let requesterID = controller.registeredID(for: requester)!
        XCTAssertEqual(
            controller.canvas(for: withheld).state.occupant(of: .topLeft), requesterID)
        XCTAssertEqual(
            controller.canvas(for: withheld).undoStack.count, 1,
            "the eviction pushed a chapter tagged with the withheld canvas")

        gateway.activeSpaces = [Self.displayID: Self.namedSpace]
        controller.handle(slotKey: .topRight)

        XCTAssertEqual(
            controller.canvas(for: named).state.slot(of: requesterID), .topRight,
            "the heal moved the requester and its chapter to the named canvas")
        XCTAssertEqual(controller.canvas(for: named).undoStack.count, 1)

        let receipt = controller.undoAction()

        let evictedID = controller.registeredID(for: evicted)
        XCTAssertNotNil(evictedID, "undo re-observed the evicted window")
        XCTAssertEqual(
            controller.canvas(for: named).state.occupant(of: .topLeft), evictedID,
            "the evicted window returned on the named canvas")
        XCTAssertEqual(
            gateway.frame(of: evicted),
            GridLayout().rect(for: .topLeft, in: Self.screen.visibleFrame),
            "the restore write landed on screen instead of deferring")
        XCTAssertTrue(
            controller.canvas(for: withheld).state.tiledWindows.isEmpty,
            "undo did not re-create the withheld canvas")
        XCTAssertEqual(receipt.canvas, named)
        XCTAssertEqual(
            receipt.announcement, MenuText.undoAnnouncement(),
            "the receipt's restore claim matches the landed write")
        XCTAssertEqual(
            receipt.notice, controller.canvas(for: named).notice,
            "the undo notice is written on the canvas that performed it")
    }

    /// Fires the controller's display-change observer and waits for it,
    /// the same way the bulk-operation tests drive the notification.
    private func postDisplayChange() {
        let reasserted = expectation(description: "display change reassert")
        let token = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in reasserted.fulfill() }
        defer { NotificationCenter.default.removeObserver(token) }
        NotificationCenter.default.post(
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        wait(for: [reasserted], timeout: 1.0)
    }
}
