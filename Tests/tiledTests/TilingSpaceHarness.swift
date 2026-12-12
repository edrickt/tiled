import CoreGraphics
@testable import tiled

/// One `TilingSpace` under test: fake gateway, injected bounds, and a
/// drag tracker wired to the same canvas. `TilingSpaceTests` and the
/// matrix replay drive the canvas through this seam instead of copying
/// the placement pipeline into the test.
///
/// No controller, no AX, no live screen: every frame write lands in the
/// fake gateway, every rect derives from `bounds`, and every action is
/// observed through the canvas's own state, notices, and outcomes.
final class TilingSpaceHarness {
    let gateway = FakeWindowGateway()
    var space = TilingSpace()
    var handles: [WindowID: WindowHandle] = [:]
    var nextID: WindowID = 1
    /// Whether the injected visibility policy sees the canvas. Hidden
    /// canvas tests flip this; everyone else writes as on a visible one.
    var canvasVisible = true
    /// Injected bounds: the canvas's one stored visible frame. Every
    /// placement, reflow, and expand derives its target from this rect,
    /// never a live `NSScreen`.
    var bounds = CGRect(x: 0, y: 0, width: 1600, height: 1200)
    /// The Features reflow switch this harness's contexts carry. Tests
    /// flip it before an action; the default is the shipped behavior.
    var reflowEnabled = true
    /// Which flank wins when both could grow.
    var reflowDirection: ReflowDirection = .rightmost
    /// Ids the write policy armed an echo expectation for, in order: lets
    /// a test pin that a restore participates in echo handling (and that
    /// a deferred or no-op one arms nothing).
    private(set) var expectedWrites: [WindowID] = []
    /// Checks the shared write policy asked to schedule. The harness owns
    /// no controller timer, so it records the request instead of running
    /// it; a suite that needs the late verdict drives the controller's
    /// `verifyFires` or `FrameWriterTests`' injected closure.
    private(set) var scheduledChecks: [(id: WindowID, space: TilingSpaceKey)] = []
    /// The drag-end decisions this harness's tracker emitted, in order:
    /// lets a canvas test drive the same drag loop the controller wires
    /// and pin what a skipped write's baseline makes detectable.
    private(set) var decisions: [DragTracker.DragDecision] = []
    /// Drag-end and release-decision fires captured from the injected
    /// schedulers, in order: a test fires one instead of waiting on the
    /// runloop.
    private(set) var dragEndFires: [() -> Void] = []
    private(set) var tracker: DragTracker!
    private(set) var writer: FrameWriter!

    init() {
        space.visibleFrame = bounds
        tracker = DragTracker(
            context: DragTracker.Context(
                slotOf: { [weak self] in self?.space.state.slot(of: $0) },
                occupants: { [weak self] in self?.space.state.occupants ?? [:] }),
            gridProvider: DragTracker.GridProvider(
                grid: { [weak self] _ in self?.space.grid ?? GridLayout() },
                setGrid: { [weak self] updated, _ in self?.space.grid = updated },
                visibleFrame: { [weak self] _ in self?.space.visibleFrame ?? .zero },
                windowGap: { [weak self] _ in self?.space.windowGap ?? 0 }),
            onDragEnd: { [weak self] in self?.decisions.append($0) },
            scheduleDragEnd: { [weak self] fire in
                self?.dragEndFires.append(fire)
                return {}
            })
        writer = FrameWriter(
            gateway: gateway,
            isVisible: { [weak self] _ in self?.canvasVisible ?? true },
            markStale: { _ in },
            markExpected: { [weak self] id, target in
                self?.expectedWrites.append(id)
                self?.tracker.markExpected(id, target)
            },
            cancelExpected: { [weak self] id in
                self?.tracker.cancelExpected(id)
            },
            seedBaseline: { [weak self] id, target in
                self?.tracker.seedBaseline(id, target)
            },
            scheduleCheck: { [weak self] id, space in
                self?.scheduledChecks.append((id, space))
            },
            log: { _ in })
    }

    /// The collaborators one canvas action needs. A fresh context is
    /// built per action, like the coordinator does.
    func context() -> TilingSpace.Context {
        TilingSpace.Context(
            gateway: gateway,
            frameWriter: writer,
            tracker: tracker,
            reflowEnabled: reflowEnabled,
            reflowDirection: reflowDirection,
            space: .displayless,
            allocateID: { [weak self] _ in
                guard let self else { return 0 }
                let id = self.nextID
                self.nextID += 1
                return id
            },
            discardDeferredRestores: { _ in },
            log: { _ in })
    }

    /// Hands a fresh window to the canvas and returns its id.
    @discardableResult
    func addWindow(frame: CGRect = CGRect(x: 0, y: 0, width: 800, height: 600)) -> WindowID {
        let id: WindowID = nextID
        nextID += 1
        let handle = gateway.addWindow(frame: frame)
        handles[id] = handle
        space.attach(id, handle: handle)
        return id
    }

    func handle(of id: WindowID) -> WindowHandle? { handles[id] }

    /// Clears the echo-arming log: a test asserts about writes from here on.
    func clearExpectedWrites() {
        expectedWrites.removeAll()
    }

    func frame(of id: WindowID) -> CGRect? {
        handles[id].flatMap { gateway.frame(of: $0) }
    }

    /// The rect the canvas would write for `slot` under its own grid, its
    /// own tile gap, and the injected bounds.
    func rect(_ slot: Slot, in bounds: CGRect? = nil) -> CGRect {
        guard let bounds else { return space.rect(for: slot) }
        return space.grid.rect(for: slot, in: bounds, gap: space.windowGap)
    }

    /// The coordinator's handover: resolve the requester's record before
    /// an action. A window released by an eviction re-attaches with a
    /// fresh record, exactly as `requesterAndCanvas` hands it over.
    func attachRequester(_ id: WindowID) {
        if let handle = handles[id] {
            space.attach(id, handle: handle)
        }
    }

    /// Runs one already-decided plan through the canvas's execute seam.
    @discardableResult
    func run(_ decision: TilePlan, requester: WindowID, slot: Slot) -> TilingSpace.Outcome {
        adoptLayoutIfNeeded(for: slot)
        attachRequester(requester)
        return space.execute(
            decision: decision, requester: requester, slot: slot, context: context())
    }

    /// Runs one placement request through the canvas (plan included).
    @discardableResult
    func apply(slot: Slot, requester: WindowID) -> TilingSpace.Outcome {
        adoptLayoutIfNeeded(for: slot)
        attachRequester(requester)
        return space.apply(slot: slot, requester: requester, context: context())
    }

    /// Test spelling of the old one-step cross-layout request: when the
    /// slot belongs to the canvas's other layout, switch first (the
    /// explicit user step in the shipped model), then place. Suites that
    /// pin the new switch contract drive `space.switchLayout` directly.
    private func adoptLayoutIfNeeded(for slot: Slot) {
        guard space.state.layout != slot.layout else { return }
        if space.state.occupants.isEmpty {
            space.adoptLayout(slot.layout)
        } else {
            _ = space.switchLayout(to: slot.layout, context: context())
        }
    }

    /// One chapter group through the primitive the controller drives:
    /// the canvas restores and reports, narration stays controller-side.
    func restoreEvictees(_ group: [EvictedWindow]) -> TilingSpace.ChapterRestore {
        space.restoreEvictees(group, context: context())
    }
}
