import CoreGraphics
import XCTest
@testable import tiled

/// The window gap: a configurable margin drawn *around* the splitters, so
/// two neighbouring tiles sit one gap apart and the outermost tiles keep
/// half a gap from the visible frame.
///
/// The geometry is pinned as values first (half a gap per side, one gap
/// between neighbours, a flush canvas unchanged) and then against the two
/// things a gap can silently break: the live splitter commit and the
/// reassert's achieved-edge reconcile. Both read a *window's* edge and need
/// the splitter *line* behind it, half a gap further out; reading the edge
/// as the line drifts every splitter by half a gap per gesture.
final class WindowGapTests: XCTestCase {
    private let bounds = CGRect(x: 0, y: 0, width: 1600, height: 1200)

    // MARK: Rect derivation

    /// A gap of 10 insets every edge by 5: the quads of a 1600x1200 frame
    /// are 790x590 each, 5pt in from the frame and 10pt from each other.
    func testAGapInsetsEveryEdgeByHalfSoNeighboursSitOneGapApart() {
        let grid = GridLayout()

        let topLeft = grid.rect(for: .topLeft, in: bounds, gap: 10)
        let topRight = grid.rect(for: .topRight, in: bounds, gap: 10)
        let bottomLeft = grid.rect(for: .bottomLeft, in: bounds, gap: 10)
        let bottomRight = grid.rect(for: .bottomRight, in: bounds, gap: 10)

        XCTAssertEqual(
            topLeft, CGRect(x: 5, y: 605, width: 790, height: 590),
            "the top-left quad keeps half a gap on both of its inner sides")
        XCTAssertEqual(topRight, CGRect(x: 805, y: 605, width: 790, height: 590))
        XCTAssertEqual(bottomLeft, CGRect(x: 5, y: 5, width: 790, height: 590))
        XCTAssertEqual(bottomRight, CGRect(x: 805, y: 5, width: 790, height: 590))

        XCTAssertEqual(
            topRight.minX - topLeft.maxX, 10,
            "two neighbours sit one full gap apart, half from each")
        XCTAssertEqual(
            topLeft.minY - bottomLeft.maxY, 10,
            "the row splitter carries the same one-gap separation")
    }

    /// The screen edges take half a gap, matching the half each tile keeps
    /// on the inner side: the outermost margin and the inter-window gap
    /// read as one consistent spacing.
    func testTheOutermostTilesKeepHalfAGapFromTheVisibleFrame() {
        let grid = GridLayout()
        let gap: CGFloat = 16

        let topLeft = grid.rect(for: .topLeft, in: bounds, gap: gap)
        let topRight = grid.rect(for: .topRight, in: bounds, gap: gap)
        let bottomLeft = grid.rect(for: .bottomLeft, in: bounds, gap: gap)

        XCTAssertEqual(topLeft.minX, bounds.minX + gap / 2)
        XCTAssertEqual(topLeft.maxY, bounds.maxY - gap / 2)
        XCTAssertEqual(topRight.maxX, bounds.maxX - gap / 2)
        XCTAssertEqual(bottomLeft.minY, bounds.minY + gap / 2)
    }

    /// Zero is the shipped geometry: every rect of both layouts is exactly
    /// what it was before the setting existed.
    func testAZeroGapReproducesTheFlushRects() {
        let grid = GridLayout()
        for slot in Slot.allCases {
            XCTAssertEqual(
                grid.rect(for: slot, in: bounds, gap: 0),
                grid.rect(for: slot, in: bounds),
                "\(slot.rawValue) is flush")
        }
    }

    /// A corrupt or impossible gap derives no inset rather than a NaN or a
    /// mirrored rect: the canvas must never map a frame it cannot write.
    func testANegativeOrNonFiniteGapIsNoGap() {
        let grid = GridLayout()
        for gap in [-8, CGFloat.nan, .infinity, -.infinity] {
            for slot in Slot.allCases {
                XCTAssertEqual(
                    grid.rect(for: slot, in: bounds, gap: gap),
                    grid.rect(for: slot, in: bounds),
                    "\(slot.rawValue) ignores the impossible gap \(gap)")
            }
        }
    }

    /// A gap wider than the tile empties it instead of inverting it: a
    /// rect with a negative width is not a frame any app can apply.
    func testAGapWiderThanTheTileCollapsesToNoExtent() {
        let tiny = CGRect(x: 0, y: 0, width: 100, height: 100)

        let quad = GridLayout().rect(for: .topLeft, in: tiny, gap: 60)

        XCTAssertEqual(quad.width, 0, "a 50pt tile cannot hold 30pt of inset per side")
        XCTAssertEqual(quad.height, 0)
        XCTAssertTrue(quad.minX.isFinite && quad.minY.isFinite)
    }

    // MARK: The inset is invertible

    /// Every movable edge of every slot maps back to the splitter it rides:
    /// committing the fraction this slot's own gapped edge implies changes
    /// nothing. This is the property the drag loop and the reassert rely
    /// on, checked over both layouts rather than one slot at a time.
    func testAGappedEdgeMapsBackToTheSplitterItRides() {
        let gap: CGFloat = 20 // half a gap is 10pt: 0.00625 of this frame
        for slot in Slot.allCases {
            let rect = GridLayout().rect(for: slot, in: bounds, gap: gap)
            for edge in TileEdge.allCases {
                var grid = GridLayout()
                grid.update(
                    edge: edge, of: slot, toPosition: edge.position(in: rect),
                    in: bounds, occupants: [slot], gap: gap)

                XCTAssertEqual(
                    grid, GridLayout(),
                    "\(slot.rawValue).\(edge) round-trips to the splitter it rides")
            }
        }
    }

    /// The one direction that is easy to get backwards: a left or bottom
    /// edge sits *past* its line, so the line is the edge minus half a
    /// gap, not plus.
    func testTheSplitterSitsOutwardOfTheEdgeOnEverySide() {
        var grid = GridLayout()
        // The left third's left edge faces no splitter (screen edge), so
        // move its right edge out to 400 and read the stored line back.
        grid.update(
            edge: .right, of: .sixthLeft, toPosition: 400, in: bounds,
            occupants: [.sixthLeft], gap: 20)
        XCTAssertEqual(
            grid.sixthsLeftSplit, 410 / bounds.width, accuracy: 0.001,
            "the right edge's line is 410: half a gap beyond the window")

        var gapped = GridLayout()
        // The middle sixth's left edge rides the 1/3 splitter. Landing it
        // at 400 means the line is at 390.
        gapped.update(
            edge: .left, of: .sixthTopMiddle, toPosition: 400, in: bounds,
            occupants: [.sixthTopMiddle], gap: 20)
        XCTAssertEqual(
            gapped.sixthsLeftSplit, 390 / bounds.width, accuracy: 0.001,
            "the left edge's line is 390: half a gap before the window")

        var quad = GridLayout()
        // The top-left quad sits above the row splitter, so landing its
        // bottom edge at 500 means the line is at 490.
        quad.update(
            edge: .bottom, of: .topLeft, toPosition: 500, in: bounds,
            occupants: [.topLeft], gap: 20)
        XCTAssertEqual(
            quad.leftRowSplit, 490 / bounds.height, accuracy: 0.001,
            "the bottom edge's line is 490")
    }

    // MARK: The canvas

    /// The gap reaches the screen: a reassert writes every tiled window's
    /// gapped rect, half a gap in from the frame and one gap from its
    /// neighbour.
    func testReassertWritesTheGappedRectsForEveryTiledWindow() {
        let harness = TilingSpaceHarness()
        harness.space.windowGap = 12
        let a = harness.addWindow()
        let b = harness.addWindow()
        harness.apply(slot: .topLeft, requester: a)
        harness.apply(slot: .bottomRight, requester: b)

        harness.space.reassert(.grid, context: harness.context())

        XCTAssertEqual(harness.frame(of: a), harness.rect(.topLeft))
        XCTAssertEqual(harness.frame(of: b), harness.rect(.bottomRight))
        XCTAssertEqual(
            harness.rect(.topLeft).minX, harness.bounds.minX + 6,
            "the tile keeps half the gap from the visible frame")
        XCTAssertEqual(
            harness.rect(.topRight).minX - harness.rect(.topLeft).maxX, 12,
            "the two columns sit one full gap apart")
    }

    /// An app that applied a gapped write exactly reports the tile itself
    /// as its achieved frame. The reconcile reads that edge back, so it
    /// must undo the inset: treating the window edge as the splitter would
    /// pull the splitter half a gap towards the tile on every reassert.
    func testAnAchievedFrameAtTheGappedTargetLeavesTheSplittersAlone() {
        let harness = TilingSpaceHarness()
        harness.space.windowGap = 16
        let a = harness.addWindow()
        let b = harness.addWindow()
        harness.apply(slot: .topLeft, requester: a)
        harness.apply(slot: .topRight, requester: b)
        let stored = harness.space.grid

        let plan = harness.space.reassertPlan(
            .resize(dragged: a, achieved: harness.rect(.topLeft)))

        XCTAssertEqual(plan.grid, stored, "the achieved tile moves no splitter")
        XCTAssertEqual(plan.rects[b], harness.rect(.topRight))
    }

    /// A real edge drag on a gapped canvas: the splitter lands on the
    /// window's achieved edge plus its half gap, and the neighbour keeps a
    /// whole gap from the dragged window — never the splitter.
    func testResizeLeavesOneGapBetweenTheDraggedWindowAndItsNeighbour() {
        let harness = TilingSpaceHarness()
        harness.space.windowGap = 20
        let left = harness.addWindow()
        let middle = harness.addWindow()
        harness.apply(slot: .sixthLeft, requester: left)
        harness.apply(slot: .sixthMiddle, requester: middle)
        // The app landed the left third's right edge 100pt further right.
        var achieved = harness.rect(.sixthLeft)
        achieved.size.width += 100

        let plan = harness.space.reassertPlan(
            .resize(dragged: left, achieved: achieved))

        let splitter = 1600.0 / 3.0 + 100
        XCTAssertEqual(
            plan.grid.sixthsLeftSplit, splitter / 1600.0, accuracy: 0.001,
            "the splitter follows the achieved edge, half a gap beyond it")
        XCTAssertEqual(
            plan.rects[middle]!.minX - achieved.maxX, 20, accuracy: 0.5,
            "the neighbour sits one whole gap from the dragged window")
    }

    /// A gap change reaches the tiles already on screen: the Features push
    /// re-derives every canvas, and an unchanged gap costs no write.
    func testChangingTheGapReDerivesTheTilesAlreadyOnScreen() {
        var gap: CGFloat = 0
        let harness = ControllerHarness(
            screens: [Self.screen],
            features: FeaturePolicy(windowGap: { gap }))
        let handle = harness.addFocusedWindow()
        harness.controller.handle(slot: .topLeft)
        XCTAssertEqual(
            harness.canvas.rect(for: .topLeft),
            CGRect(x: 0, y: 500, width: 800, height: 500),
            "a flush canvas tiles edge to edge")

        gap = 12
        harness.controller.applyFeatures()

        XCTAssertEqual(
            harness.canvas.rect(for: .topLeft),
            CGRect(x: 6, y: 506, width: 788, height: 488),
            "the canvas holds the new gap")
        XCTAssertEqual(
            harness.gateway.frame(of: handle),
            harness.canvas.rect(for: .topLeft),
            "the tiled window took the new gap immediately")

        let writes = harness.gateway.writes.count
        harness.controller.applyFeatures()
        XCTAssertEqual(
            harness.gateway.writes.count, writes,
            "an unchanged gap re-derives to the same rects: no write")
    }

    private static let screen = ScreenInfo(
        id: ScreenID(rawValue: 1),
        frame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        visibleFrame: CGRect(x: 0, y: 0, width: 1600, height: 1000),
        name: "Display 1")
}
