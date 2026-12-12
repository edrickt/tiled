import CoreGraphics
import Foundation
import XCTest

@testable import tiled

/// The directory's own rules: which canvases are visible, and which canvas
/// a display action falls back to while the window server withholds a
/// Space id.
final class CanvasDirectoryTests: XCTestCase {
    private static let displayID: CGDirectDisplayID = 42
    private static let otherDisplayID: CGDirectDisplayID = 43
    private static let screen = ScreenInfo(
        id: ScreenID(rawValue: 1),
        frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        name: "Display 1",
        displayID: displayID)
    private static let otherScreen = ScreenInfo(
        id: ScreenID(rawValue: 2),
        frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080),
        name: "Display 2",
        displayID: otherDisplayID)
    private static let space = SpaceID(rawValue: 101)
    private static let firstUUID = UUID(
        uuidString: "7A3C1B20-0D8E-4F52-9C61-2B4A5D6E7F80")!
    private static let secondUUID = UUID(
        uuidString: "9F8E7D6C-5B4A-4392-8170-6F5E4D3C2B1A")!

    /// A live display whose identity is `uuid`; `displayID` is only the
    /// window server's live number, so it can change across a renumber.
    private static func uuidScreen(
        displayID: CGDirectDisplayID, uuid: UUID
    ) -> ScreenInfo {
        ScreenInfo(
            id: ScreenID(displayID: displayID, fallbackIndex: 0, uuid: uuid),
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            name: "Display \(displayID)",
            displayID: displayID)
    }

    private var activeSpaces: [CGDirectDisplayID: SpaceID] = [:]
    private var screens: [ScreenInfo] = []
    private var clock = Date(timeIntervalSinceReferenceDate: 1_000)
    private var directory: CanvasDirectory!

    override func setUp() {
        super.setUp()
        screens = [Self.screen, Self.otherScreen]
        activeSpaces = [Self.displayID: Self.space]
        directory = CanvasDirectory(
            screens: { [weak self] in self?.screens ?? [] },
            activeSpace: { [weak self] in self?.activeSpaces[$0] },
            focusedWindow: { nil },
            frameOf: { _ in nil },
            preTileFrameOf: { _ in nil },
            now: { [weak self] in self?.clock ?? Date() })
    }

    private var identified: TilingSpaceKey {
        TilingSpaceKey(screen: Self.screen.id, space: Self.space)
    }
    private var withheld: TilingSpaceKey {
        TilingSpaceKey(screen: Self.screen.id, space: nil)
    }
    private var otherIdentified: TilingSpaceKey {
        TilingSpaceKey(screen: Self.otherScreen.id, space: nil)
    }

    /// A chapter is enough for the withheld fallback: it is a canvas that
    /// still owes the user work, even with no occupant.
    private func holdAChapter(_ key: TilingSpaceKey) {
        directory.withCanvas(key) {
            $0.undoStack = [(snapshot: [], requester: nil)]
        }
    }

    func testVisibleKeysListsEveryDisplayWithItsWithheldCanvasWhenItHoldsWork() {
        XCTAssertEqual(
            directory.visibleKeys(), [identified, otherIdentified],
            "a fresh display still enumerates its identified canvas")

        holdAChapter(withheld)

        XCTAssertEqual(
            directory.visibleKeys(), [identified, otherIdentified, withheld],
            "named canvases keep screen order, then the withheld fallbacks")
    }

    func testBothDisplaysWithheldFallbacksFollowEveryNamedCanvas() {
        activeSpaces[Self.otherDisplayID] = Self.space
        let otherIdentified = TilingSpaceKey(
            screen: Self.otherScreen.id, space: Self.space)
        let otherWithheld = TilingSpaceKey(
            screen: Self.otherScreen.id, space: nil)
        holdAChapter(withheld)
        holdAChapter(otherWithheld)

        XCTAssertEqual(
            directory.visibleKeys(),
            [identified, otherIdentified, withheld, otherWithheld],
            "the manage list reads named canvases first, then withheld fallbacks")
    }

    func testAWithheldCanvasWithNothingLeftIsNotEnumerated() {
        // A canvas can exist with neither an occupant nor a chapter (all
        // its windows restored): it is not this display's second surface.
        directory.withCanvas(withheld) { $0.notice = "Untiled." }

        XCTAssertEqual(directory.visibleKeys(), [identified, otherIdentified])
    }

    func testActionKeyFallsBackToTheWithheldCanvasOnlyWhileTheNamedOneIsEmpty() {
        XCTAssertEqual(
            directory.actionKey(for: Self.screen.id), identified,
            "an empty named canvas is still the display's key")

        holdAChapter(withheld)
        XCTAssertEqual(
            directory.actionKey(for: Self.screen.id), withheld,
            "a display action reaches the withheld canvas while the named one is empty")

        holdAChapter(identified)
        XCTAssertEqual(
            directory.actionKey(for: Self.screen.id), identified,
            "the named canvas wins once it holds anything")
    }

    func testNoDisplaysEnumeratesRememberedCanvasesInDisplayThenSpaceOrder() {
        screens = []
        directory.withCanvas(
            TilingSpaceKey(screen: Self.otherScreen.id, space: nil)) { _ in }
        directory.withCanvas(
            TilingSpaceKey(screen: Self.screen.id, space: SpaceID(rawValue: 102))) { _ in }
        directory.withCanvas(identified) { _ in }

        XCTAssertEqual(
            directory.visibleKeys(),
            [
                identified,
                TilingSpaceKey(screen: Self.screen.id, space: SpaceID(rawValue: 102)),
                TilingSpaceKey(screen: Self.otherScreen.id, space: nil),
            ],
            "headless falls back to every remembered canvas, display then Space")
    }

    func testFocusTrackingReportsOnlyWhenTheCanvasMoves() {
        XCTAssertTrue(directory.noteFocusedKey(identified), "the first answer reports")
        XCTAssertFalse(directory.noteFocusedKey(identified), "a move within one canvas is silent")
        XCTAssertTrue(directory.noteFocusedKey(withheld))
        XCTAssertFalse(directory.noteFocusedKey(withheld))
    }

    // MARK: Cursor tracking

    private func moveCursorToFirstDisplay() {
        XCTAssertTrue(directory.noteCursor(at: CGPoint(x: 500, y: 500)))
    }

    private func moveCursorToSecondDisplay() {
        XCTAssertTrue(directory.noteCursor(at: CGPoint(x: 2500, y: 500)))
    }

    func testCursorTrackingReportsTheFirstResolutionAndEveryDisplayChange() {
        moveCursorToFirstDisplay()
        XCTAssertFalse(
            directory.noteCursor(at: CGPoint(x: 900, y: 900)),
            "a move within one display is silent")
        moveCursorToSecondDisplay()
        XCTAssertFalse(
            directory.noteCursor(at: CGPoint(x: 3000, y: 900)),
            "the second event on the same display is silent too")
    }

    func testCursorOverNoDisplayIsIgnoredAndNeverStored() {
        moveCursorToFirstDisplay()
        XCTAssertFalse(
            directory.noteCursor(at: CGPoint(x: 5000, y: 5000)),
            "a nil resolution never reports")
        XCTAssertFalse(directory.noteCursor(at: CGPoint(x: 5000, y: 5000)))
        XCTAssertEqual(
            directory.cursorKey().screen, Self.screen.id,
            "the last depiction holds while the cursor is over no display")
    }

    func testCursorKeyWithoutAStoredResolutionNamesTheMainDisplay() {
        XCTAssertEqual(
            directory.cursorKey(), identified,
            "no cursor seen yet falls back to the main display, like actions")
    }

    func testCursorKeyRoutesThroughTheWithheldFallbackExactlyLikeActions() {
        moveCursorToFirstDisplay()
        XCTAssertEqual(directory.cursorKey(), identified)

        holdAChapter(withheld)
        XCTAssertEqual(
            directory.cursorKey(), withheld,
            "the glyph reaches the withheld canvas while the named one is empty")

        holdAChapter(identified)
        XCTAssertEqual(directory.cursorKey(), identified)
    }

    func testCursorKeyClampsADetachedStoredDisplayToTheAttachedSet() {
        moveCursorToSecondDisplay()
        XCTAssertEqual(directory.cursorKey(), otherIdentified)

        screens = [Self.screen]
        XCTAssertEqual(
            directory.cursorKey(), identified,
            "a detached display resolves to the main one at read time")

        moveCursorToFirstDisplay()
        screens = [Self.screen, Self.otherScreen]
        XCTAssertEqual(
            directory.cursorKey(), identified,
            "the new resolution is stored, not the clamped fallback")
    }

    func testVisibilityTreatsAWithheldCanvasAsVisibleOnlyWhileTheSpaceIsUnknown() {
        // The audited rule (A7): a withheld-Space canvas is visible only
        // while the display's active Space is unknown. Once the display
        // names a Space, the old fallback stays enumerated for the manage
        // list but writes defer like any hidden canvas, even when it is
        // populated.
        holdAChapter(withheld)
        XCTAssertTrue(directory.isVisible(identified))
        XCTAssertFalse(
            directory.isVisible(withheld),
            "a named active Space makes the withheld fallback hidden, even when it holds work")
        XCTAssertTrue(
            directory.visibleKeys().contains(withheld),
            "the manage list still enumerates the withheld fallback")

        activeSpaces[Self.displayID] = SpaceID(rawValue: 999)
        XCTAssertFalse(directory.isVisible(identified), "another Space is hidden")
        XCTAssertFalse(directory.isVisible(withheld))

        activeSpaces = [:]
        XCTAssertFalse(
            directory.isVisible(identified),
            "an unnameable read cannot confirm a canvas the last answer does not name")
        XCTAssertTrue(
            directory.isVisible(withheld),
            "with no named Space the withheld fallback is the display the user sees")

        screens = [Self.otherScreen]
        XCTAssertFalse(
            directory.isVisible(withheld),
            "an absent display is never visible, withheld or not")
    }

    // MARK: Display memo freshness at canvas mutation

    /// A canvas mutation drops the production display memo before it
    /// reads the screen list: a Dock or menu-bar change may post no
    /// notification, and the action must still size against the new
    /// visible frame. The hook runs before the first read.
    func testCanvasMutationRefreshesScreensBeforeResolvingTheFrame() {
        let refreshedFrame = CGRect(x: 0, y: 40, width: 1920, height: 1000)
        let refreshed = ScreenInfo(
            id: Self.screen.id,
            frame: Self.screen.frame,
            visibleFrame: refreshedFrame,
            name: Self.screen.name,
            displayID: Self.displayID)
        var current = [Self.screen]
        var reads = 0
        var refreshes = 0
        var readsWhenRefreshed: [Int] = []
        let directory = CanvasDirectory(
            screens: {
                reads += 1
                return current
            },
            activeSpace: { _ in Self.space },
            focusedWindow: { nil },
            frameOf: { _ in nil },
            preTileFrameOf: { _ in nil },
            refreshScreens: {
                refreshes += 1
                readsWhenRefreshed.append(reads)
                current = [refreshed]
            })

        directory.withCanvas(identified) { _ in }

        XCTAssertEqual(
            directory.canvas(for: identified).visibleFrame, refreshedFrame,
            "the mutation sees the frame the refresh hook installed")
        XCTAssertEqual(
            readsWhenRefreshed, [0],
            "the hook runs before the first screen read, not after it")
        XCTAssertEqual(refreshes, 1)

        _ = directory.visibleKeys()
        _ = directory.canvas(for: identified)
        XCTAssertEqual(
            refreshes, 1, "read-only surfaces do not drop the memo")
    }

    /// An injected provider is the test's own seam: it is never memoized,
    /// so a canvas mutation sees a display change with no refresh hook at
    /// all. The production hook is the only caller that needs to exist.
    func testAnInjectedProviderStaysLiveWithoutARefreshHook() {
        let refreshedFrame = CGRect(x: 0, y: 40, width: 1920, height: 1000)
        let refreshed = ScreenInfo(
            id: Self.screen.id,
            frame: Self.screen.frame,
            visibleFrame: refreshedFrame,
            name: Self.screen.name,
            displayID: Self.displayID)
        directory.withCanvas(identified) { _ in }
        XCTAssertEqual(directory.canvas(for: identified).visibleFrame, Self.screen.visibleFrame)

        screens = [refreshed]
        directory.withCanvas(identified) { _ in }

        XCTAssertEqual(
            directory.canvas(for: identified).visibleFrame, refreshedFrame,
            "an uncached provider is read fresh on the next mutation")
    }

    // MARK: Display renumbering

    /// The canvas table keys on the persistent display UUID: the same
    /// canvas answering under a new display number must be one entry, not
    /// a second canvas for the same physical display.
    func testRenumberedDisplayFindsTheSameCanvasByUUID() {
        let before = Self.uuidScreen(displayID: 101, uuid: Self.firstUUID)
        let after = Self.uuidScreen(displayID: 501, uuid: Self.firstUUID)
        screens = [before]
        activeSpaces = [101: Self.space]
        let key = TilingSpaceKey(screen: before.id, space: Self.space)
        directory.withCanvas(key) { $0.notice = "kept" }

        screens = [after]
        activeSpaces = [501: Self.space]

        XCTAssertEqual(
            directory.canvas(for: directory.key(for: after.id)).notice, "kept",
            "the renumbered display resolves the same canvas")
        XCTAssertEqual(
            directory.allKeys.count, 1,
            "the renumber adds no second entry to the canvas table")
    }

    func testRememberedUUIDCanvasesStillOrderByDisplayNumber() {
        screens = []
        let high = TilingSpaceKey(
            screen: Self.uuidScreen(displayID: 501, uuid: Self.firstUUID).id,
            space: Self.space)
        let low = TilingSpaceKey(
            screen: Self.uuidScreen(displayID: 101, uuid: Self.secondUUID).id,
            space: Self.space)
        directory.withCanvas(high) { _ in }
        directory.withCanvas(low) { _ in }

        XCTAssertEqual(
            directory.visibleKeys(), [low, high],
            "display order comes from the display number, not insertion order")
    }

    func testCursorKeepsItsCanvasAcrossARenumber() {
        let before = Self.uuidScreen(displayID: 101, uuid: Self.firstUUID)
        let after = Self.uuidScreen(displayID: 501, uuid: Self.firstUUID)
        screens = [before]
        activeSpaces = [101: Self.space]
        XCTAssertTrue(directory.noteCursor(at: CGPoint(x: 500, y: 500)))
        let key = TilingSpaceKey(screen: before.id, space: Self.space)
        XCTAssertEqual(directory.cursorKey(), key)

        screens = [after]
        activeSpaces = [501: Self.space]

        XCTAssertFalse(
            directory.noteCursor(at: CGPoint(x: 500, y: 500)),
            "the same physical display renumbered, so the cursor did not move")
        XCTAssertEqual(
            directory.cursorKey(), key,
            "the glyph still depicts the kept canvas under the new number")
    }

    func testVanishedCanvasesFindARenumberedDisplayByUUID() {
        let before = Self.uuidScreen(displayID: 101, uuid: Self.firstUUID)
        let after = Self.uuidScreen(displayID: 501, uuid: Self.firstUUID)
        let old = TilingSpaceKey(screen: before.id, space: Self.space)
        screens = [after]
        directory.withCanvas(old) { _ in }

        XCTAssertEqual(
            directory.vanishedCanvases(known: [501: [Self.space]]), [],
            "the same Space id survived the renumber, so nothing vanished")
        XCTAssertEqual(
            directory.vanishedCanvases(known: [501: [SpaceID(rawValue: 999)]]),
            [old],
            "a recreated Space retires the renumbered display's old canvas")
    }

    func testAReusedDisplayNumberWithANewUUIDIsNotTheOldDisplay() {
        let before = Self.uuidScreen(displayID: 101, uuid: Self.firstUUID)
        let replacement = Self.uuidScreen(
            displayID: 101, uuid: Self.secondUUID)
        let old = TilingSpaceKey(screen: before.id, space: Self.space)
        screens = [replacement]
        directory.withCanvas(old) { _ in }

        XCTAssertEqual(
            directory.vanishedCanvases(known: [101: [SpaceID(rawValue: 999)]]),
            [],
            "the replacement's Space table says nothing about the old display's canvas")
    }

    /// The birth path needs "no display owns this frame" as a distinct
    /// answer from the main-screen policy: only then can its cursor
    /// fallback be reached instead of silently picking display one.
    func testOwningScreenInfoRefusesTheMainPolicyFallbackForAnUnownedFrame() {
        let off = CGRect(x: 4000, y: 3000, width: 400, height: 300)

        XCTAssertNil(
            directory.owningScreenInfo(for: off),
            "no display owns an off-screen frame")
        XCTAssertEqual(
            directory.screenInfo(for: off)?.id, Self.screen.id,
            "the policy lookup still falls back to the main display")
        XCTAssertEqual(
            directory.owningScreenInfo(
                for: CGRect(x: 2000, y: 100, width: 800, height: 600))?.id,
            Self.otherScreen.id,
            "an on-display frame keeps its own display")
    }

    /// A withheld-Space canvas is the display's sole entry. A renumber
    /// that keeps the Space unknown must not add a second entry, and once
    /// the renumbered display names a Space the fallback keeps A7's rule:
    /// enumerated, hidden, and deferred.
    func testWithheldCanvasOfARenumberedDisplayStaysOneEntry() {
        let before = Self.uuidScreen(displayID: 101, uuid: Self.firstUUID)
        let after = Self.uuidScreen(displayID: 501, uuid: Self.firstUUID)
        screens = [before]
        activeSpaces = [:]
        let withheld = TilingSpaceKey(screen: before.id, space: nil)
        holdAChapter(withheld)

        XCTAssertEqual(
            directory.visibleKeys(), [withheld],
            "the display's sole canvas is its withheld fallback")

        screens = [after]
        XCTAssertEqual(
            directory.visibleKeys(), [withheld],
            "the renumbered display's withheld canvas stays one entry")
        XCTAssertTrue(
            directory.isVisible(withheld),
            "no named Space means the withheld fallback is visible (A7)")

        activeSpaces = [501: Self.space]
        let identified = TilingSpaceKey(screen: after.id, space: Self.space)
        XCTAssertEqual(
            directory.visibleKeys(), [identified, withheld],
            "the named canvas comes first, then the still-enumerated fallback")
        XCTAssertTrue(directory.isVisible(identified))
        XCTAssertFalse(
            directory.isVisible(withheld),
            "once the renumbered display names a Space the fallback defers (A7)")
    }

    /// A transient unreadable Space read keeps the last known canvas
    /// visible: the display did not change, only its answer hiccuped.
    func testAReadHiccupKeepsTheLastKnownCanvasVisible() {
        XCTAssertTrue(directory.isVisible(identified), "the first read names the Space")

        activeSpaces = [:]
        clock = clock.addingTimeInterval(0.5)

        XCTAssertTrue(
            directory.isVisible(identified),
            "the aged last-known Space rides out the hiccup")
    }

    /// Past the aging window an unreadable answer cannot confirm an
    /// identified canvas: only the withheld fallback is safe to write.
    func testAnExpiredUnknownSpaceReadCannotConfirmAnIdentifiedCanvas() {
        XCTAssertTrue(directory.isVisible(identified), "the first read names the Space")

        activeSpaces = [:]
        clock = clock.addingTimeInterval(
            CanvasDirectory.lastKnownSpaceLifetime + 1)

        XCTAssertFalse(
            directory.isVisible(identified),
            "an identified canvas is not written blind after the answer expired")
        XCTAssertTrue(
            directory.isVisible(withheld),
            "the withheld fallback is the canvas an unknown-Space action owns")
    }

    /// Ephemeral content on the named canvas is not a user choice: a
    /// notice or error there must not block the withheld fallback's heal.
    func testANamedCanvassNoticeDoesNotBlockTheWithheldHeal() {
        directory.withCanvas(withheld) { $0.notice = "Switched to Sixths." }
        directory.withCanvas(identified) {
            $0.notice = "Nothing to untile."
            $0.error = "That app refused to resize."
        }

        let healed = directory.keyForRequester(
            owned: withheld, frame: nil, preTileFrame: nil)

        XCTAssertEqual(healed, identified, "the fallback re-keys onto the named Space")
        XCTAssertNil(directory.storedCanvas(for: withheld))
        XCTAssertEqual(
            directory.storedCanvas(for: identified)?.notice,
            "Switched to Sixths.",
            "the fallback's real content travels with it")
    }

    /// An explicit layout choice is content: the heal must not replace a
    /// named canvas the user switched, even when its board is empty.
    func testAChosenLayoutStillBlocksTheWithheldHeal() {
        directory.withCanvas(withheld) { $0.notice = "Switched to Sixths." }
        directory.withCanvas(identified) { $0.adoptLayout(.sixths) }

        let healed = directory.keyForRequester(
            owned: withheld, frame: nil, preTileFrame: nil)

        XCTAssertEqual(healed, withheld, "the user's layout choice wins")
        XCTAssertNotNil(directory.storedCanvas(for: withheld))
    }

    /// The Features default seeds a canvas the first time it is established
    /// and keeps affecting keys established later; a canvas already in the
    /// table keeps the layout it adopted.
    func testTheConfiguredDefaultLayoutSeedsNewCanvasesOnly() {
        var configured: LayoutKind = .quarters
        let directory = CanvasDirectory(
            screens: { [Self.screen, Self.otherScreen] },
            activeSpace: { [Self.displayID: Self.space][$0] },
            focusedWindow: { nil },
            frameOf: { _ in nil },
            preTileFrameOf: { _ in nil },
            defaultLayout: { configured })

        XCTAssertEqual(
            directory.canvas(for: identified).state.layout, .quarters,
            "an unestablished read reflects the current default")
        _ = directory.withCanvas(identified) { $0.state.layout }
        XCTAssertEqual(
            directory.storedCanvas(for: identified)?.state.layout, .quarters)

        configured = .sixths

        XCTAssertEqual(
            directory.canvas(for: identified).state.layout, .quarters,
            "an established canvas keeps its stored layout")
        XCTAssertEqual(
            directory.canvas(for: withheld).state.layout, .sixths,
            "a canvas established after the change adopts the new default")
        XCTAssertEqual(
            directory.withCanvas(withheld) { $0.state.layout }, .sixths)
    }
}
