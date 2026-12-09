import XCTest
@testable import tiled

/// Untile All keeps each dissolved window's handle resolvable through the
/// window register: the undo chapter re-observes the handle under an id the
/// register names, so a later Undo, slot press, or drag still finds it.
final class UntileAllIdentityTests: XCTestCase {
    private static let screen = ScreenInfo(
        id: ScreenID(rawValue: 1),
        frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        name: "Display 1")

    private var harness: ControllerHarness!
    private var gateway: FakeWindowGateway { harness.gateway }
    private var controller: TilingController { harness.controller }
    private var canvas: TilingSpace { harness.canvas }

    override func setUp() {
        super.setUp()
        harness = ControllerHarness(screens: [Self.screen], deathConfirmation: 0)
        controller.onChange = {}
    }

    func testUndoAfterUntileAllLeavesEachWindowRegisteredUnderItsTiledID() throws {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)

        controller.untileAll()
        controller.undoLastDisplacement()

        for (handle, slot) in [(a, Slot.topLeft), (b, Slot.topRight)] {
            let id = try XCTUnwrap(
                controller.registeredID(for: handle),
                "the restored window is still resolvable by handle")
            XCTAssertEqual(
                canvas.state.slot(of: id), slot,
                "the registered id is the one holding the restored slot")
        }
        XCTAssertEqual(
            canvas.records.count, 2,
            "one record per window: no orphan left by the dissolve")
    }

    func testSlotPressAfterUntileAllAndUndoKeepsTheRestoredWindowTiledOnce() throws {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)
        let b = gateway.addWindow(frame: CGRect(x: 900, y: 50, width: 600, height: 450))
        gateway.focused = b
        controller.handle(slot: .topRight)

        controller.untileAll()
        controller.undoLastDisplacement()
        gateway.focused = a
        let receipt = controller.handle(slot: .topLeft)

        XCTAssertFalse(receipt.performed, "the window already holds that slot")
        XCTAssertEqual(canvas.state.tiledWindows.count, 2)
        XCTAssertEqual(canvas.records.count, 2)
    }

    func testRetilingAfterUntileAllLeavesNoSecondRecordForTheHandle() throws {
        let a = harness.addFocusedWindow()
        controller.handle(slot: .topLeft)

        controller.untileAll()
        gateway.focused = a
        controller.handle(slot: .bottomRight)

        XCTAssertEqual(
            canvas.records.values.filter { $0.handle == a }.count, 1,
            "the window has one record, not the dissolve's leftover plus a new one")
    }
}
