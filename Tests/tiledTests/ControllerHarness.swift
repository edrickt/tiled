import CoreGraphics
import Foundation
@testable import tiled

/// One `TilingController` under test: the injected display literal(s), the
/// fake gateway, the controller built over them, and the canvas actions
/// resolve. A suite keeps its own scenario and assertions; this seam only
/// removes the repeated fixture that had started to drift (one suite tiled
/// against `NSScreen.screens` while declaring an injected display it never
/// passed).
///
/// The screen list lives in a reference box so a suite can plug or unplug a
/// display mid-test without rebuilding the controller, and the drag-end,
/// convergence, and prune schedulers capture their closures instead of
/// touching the runloop. Every default is the deterministic test choice:
/// no prune timer, immediate death confirmation, and schedulers that only
/// record what they were asked to fire.
final class ControllerHarness {
    /// The provider's backing store: mutating `screens` is visible to the
    /// controller's next read, matching `NSScreen.screens`'s live answer.
    private final class ScreenValues {
        var values: [ScreenInfo]

        init(_ values: [ScreenInfo]) {
            self.values = values
        }
    }

    /// One scheduler's captured work. A reference type so the scheduler
    /// closure can append after `init` while suites read the same list.
    private final class FireLog {
        var fires: [() -> Void] = []
        var cancels = 0
    }

    /// The same capture for handlers that carry an argument.
    private final class FireLogOf<T> {
        var fires: [(T) -> Void] = []
    }

    private let screenValues: ScreenValues
    private let dragEndLog = FireLog()
    private let verifyLog = FireLog()
    private let serverPollLog = FireLog()
    private let pruneLog = FireLog()
    /// Cursor-move handlers captured from the injectable registrar, in
    /// registration order. A suite fires one through `fireCursorMove(to:)`.
    private let cursorLog = FireLogOf<CGPoint>()

    let gateway: FakeWindowGateway
    let controller: TilingController

    /// The displays actions resolve against. A suite may replace the list
    /// to simulate a display change; the controller sees the new value on
    /// its next action.
    var screens: [ScreenInfo] {
        get { screenValues.values }
        set { screenValues.values = newValue }
    }

    /// Drag-end fires captured from the injectable scheduler, in order.
    var dragEndFires: [() -> Void] {
        get { dragEndLog.fires }
        set { dragEndLog.fires = newValue }
    }

    /// Convergence-check fires captured from the injectable scheduler.
    var verifyFires: [() -> Void] {
        get { verifyLog.fires }
        set { verifyLog.fires = newValue }
    }

    /// How many scheduled verifications were cancelled (superseded).
    var verifyCancels: Int { verifyLog.cancels }

    /// Server-list re-checks captured from the injectable scheduler, in
    /// order. The destroy path schedules these when the window server
    /// still names the window at the report; a suite fires them to elapse
    /// the re-check window deterministically.
    var serverPollFires: [() -> Void] {
        get { serverPollLog.fires }
        set { serverPollLog.fires = newValue }
    }

    /// Lets the server-list re-check window elapse: fires every captured
    /// poll, including the ones later polls schedule, until the chain
    /// exhausts. A window the server keeps listing ends up at its
    /// confirmation check; a window the list drops mid-chain releases at
    /// the ask that first reads the absence.
    func fireAllServerPolls() {
        while !serverPollLog.fires.isEmpty {
            let fires = serverPollLog.fires
            serverPollLog.fires.removeAll()
            fires.forEach { $0() }
        }
    }

    /// Prune ticks captured from the injectable scheduler. A suite fires
    /// one instead of waiting out the production interval.
    var pruneFires: [() -> Void] {
        get { pruneLog.fires }
        set { pruneLog.fires = newValue }
    }

    /// The canvas the focused display tiles onto: reads go through the
    /// same accessor actions do.
    var canvas: TilingSpace {
        controller.canvas(for: controller.focusedTilingSpace)
    }

    init(
        screens: [ScreenInfo],
        gateway: FakeWindowGateway = FakeWindowGateway(),
        activeSpaces: [CGDirectDisplayID: SpaceID]? = nil,
        pruneInterval: TimeInterval? = nil,
        scheduleDragEnd: DragTracker.DragEndScheduler? = nil,
        scheduleReleaseDecision: DragTracker.DragEndScheduler? = nil,
        scheduleVerify: DragTracker.DragEndScheduler? = nil,
        scheduleServerPoll: TilingController.ServerPollScheduler? = nil,
        schedulePrune: TilingController.PruneScheduler? = nil,
        deathConfirmation: TimeInterval = 0,
        now: @escaping () -> Date = Date.init,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        features: FeaturePolicy = FeaturePolicy(),
        isMouseDown: @escaping () -> Bool = { false }
    ) {
        let values = ScreenValues(screens)
        let dragEnd = dragEndLog
        let verify = verifyLog
        let serverPoll = serverPollLog
        let prune = pruneLog
        let cursor = cursorLog
        screenValues = values
        self.gateway = gateway
        if let activeSpaces {
            gateway.activeSpaces = activeSpaces
        }
        controller = TilingController(
            gateway: gateway,
            features: features,
            pruneInterval: pruneInterval,
            scheduleDragEnd: scheduleDragEnd ?? { fire in
                dragEnd.fires.append(fire)
                return {}
            },
            scheduleReleaseDecision: scheduleReleaseDecision ?? { fire in
                dragEnd.fires.append(fire)
                return {}
            },
            scheduleVerify: scheduleVerify ?? { fire in
                verify.fires.append(fire)
                return { verify.cancels += 1 }
            },
            scheduleServerPoll: scheduleServerPoll ?? { _, fire in
                serverPoll.fires.append(fire)
                return { serverPoll.cancels += 1 }
            },
            schedulePrune: schedulePrune ?? { _, fire in
                prune.fires.append(fire)
                return {}
            },
            screens: { values.values },
            deathConfirmation: deathConfirmation,
            now: now,
            uptime: uptime,
            observeCursorMove: { fire in cursor.fires.append(fire) },
            isMouseDown: isMouseDown)
    }

    /// Delivers one cursor-move event to the controller through the
    /// captured registrar, exactly as the production monitors would.
    func fireCursorMove(to point: CGPoint) {
        cursorLog.fires.forEach { $0(point) }
    }

    /// Hands a fresh window to the gateway and focuses it, the setup every
    /// controller suite repeats before an action.
    @discardableResult
    func addFocusedWindow(
        frame: CGRect = CGRect(x: 0, y: 0, width: 800, height: 600),
        appName: String? = "TestApp"
    ) -> WindowHandle {
        let handle = gateway.addWindow(frame: frame, appName: appName)
        gateway.focused = handle
        return handle
    }
}

extension TilingController {
    /// Test spelling for a slot request under the shared-key model: when
    /// the requested `Slot` belongs to the canvas's other layout, switch
    /// first (the explicit user step), then press the physical key. Suites
    /// that pin the new contract call `handle(slotKey:)` and
    /// `handleSwitchLayout(to:)` directly instead.
    @discardableResult
    func handle(slot: Slot) -> ActionReceipt {
        let space = focusedTilingSpace
        if canvas(for: space).state.layout != slot.layout {
            let switched = handleSwitchLayout(to: slot.layout)
            guard canvas(for: space).state.layout == slot.layout else { return switched }
        }
        return handle(slotKey: slot.key)
    }
}
