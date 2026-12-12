import AppKit

/// Glues the pure `TilingState` + `GridLayout` to real windows through a
/// `WindowGateway`, never touching AX types directly. All element
/// identity, coordinate conversion, observation, and activation live
/// behind the seam; the coordinator keeps focus and action routing,
/// `WindowRegister` keeps handle identity, the death clock, and pending
/// convergence checks, and `CanvasDirectory` keeps display + Space
/// resolution, the canvas table, visibility, and stale marks.
///
/// Each canvas's state (occupancy, records, expansion, splitters, undo
/// chapters, notices) lives in `TilingSpace`; this module routes each
/// action to the canvas that owns the window and applies the effects the
/// returned `Outcome` names. The live drag-resize loop lives in
/// `DragTracker` (echo suppression, edge detection, splitter moves, and a
/// drag-end decision); this module feeds it gateway callbacks, routes its
/// decision to the owning canvas, and reads the one effect the pure core
/// cannot: the dragged window's achieved frame.
final class TilingController {
    /// Repeating prune scheduler: schedule one tick, return the cancel.
    /// Injectable so tests fire the tick instead of waiting on the runloop;
    /// the production default keeps the 5-second repeating timer in
    /// `.common` mode so a long-open menu cannot stall cleanup.
    typealias PruneScheduler = (_ interval: TimeInterval, _ fire: @escaping () -> Void) -> () -> Void

    /// One-shot server-list re-check scheduler: schedule one delayed fire,
    /// return the cancel. Injectable so the destroy path's bounded re-poll
    /// (see `pollServerListing`) stays off the test runloop.
    typealias ServerPollScheduler = (_ delay: TimeInterval, _ fire: @escaping () -> Void) -> () -> Void

    /// The production server-poll scheduler: one main-queue timer.
    static let scheduleServerPollOnMain: ServerPollScheduler = { delay, fire in
        let item = DispatchWorkItem(block: fire)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }

    /// The production prune scheduler: a repeating main-runloop timer that
    /// also fires while a menu is tracking.
    static let schedulePruneOnMain: PruneScheduler = { interval, fire in
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            fire()
        }
        RunLoop.main.add(timer, forMode: .common)
        return { timer.invalidate() }
    }

    private let gateway: WindowGateway
    /// The user's optional-behavior switches, read live at each action so
    /// a Settings change applies without rebuilding the controller.
    private let features: FeaturePolicy
    /// The snapshot the last Features push applied. Nil until the first
    /// push, which must arm the title-bar tap regardless of the value.
    private var appliedFeatures: FeatureSettings?
    /// Drag-end debounce scheduler for the tracker's drag-out loop.
    /// Injectable so tests fire drag ends without waiting on the runloop.
    private let scheduleDragEnd: DragTracker.DragEndScheduler
    /// The short beat after a hand release before a short title-bar drag's
    /// drop is judged (see `DragTracker.decideReleasedDrag`).
    private let scheduleReleaseDecision: DragTracker.DragEndScheduler
    /// Convergence-check scheduler for the late silent-ignore verification.
    /// Injectable so tests fire verifications without waiting 3.5s.
    private let scheduleVerify: DragTracker.DragEndScheduler
    private let scheduleServerPoll: ServerPollScheduler
    /// The memoized display list behind the production `screens`
    /// provider; nil when a suite injected its own list.
    private let screenInventory: ScreenInventory?
    /// The one frame-write policy every push path shares: no-op skip,
    /// off-Space deferral, echo marking, and the convergence check each
    /// write declares. Lazy so its closures can capture self.
    private lazy var frameWriter = FrameWriter(
        gateway: gateway,
        isVisible: { [weak self] in self?.directory.isVisible($0) ?? false },
        markStale: { [weak self] space in
            self?.directory.markStale(space)
        },
        markExpected: { [weak self] id, target in
            self?.tracker.markExpected(id, target)
        },
        cancelExpected: { [weak self] id in
            self?.tracker.cancelExpected(id)
        },
        cancelCheck: { [weak self] id in
            self?.register.cancelVerification(id)
        },
        seedBaseline: { [weak self] id, target in
            self?.tracker.seedBaseline(id, target)
        },
        scheduleCheck: { [weak self] id, space in
            self?.scheduleVerification(of: [id], on: space)
        },
        log: { [weak self] in self?.dbg($0) })

    /// The drag-resize loop. Lazy so its context closures can capture
    /// self: the tracker decides (echo, edges, splitters, and a drag-end
    /// decision), this module routes the decision to the owning canvas's
    /// reassert and serves record reads. Grids and visible frames live on
    /// the canvases and travel through `GridProvider`.
    private lazy var tracker: DragTracker = DragTracker(
        context: DragTracker.Context(
            slotOf: { [weak self] in self?.trackedSlot(of: $0) },
            occupants: { [weak self] in self?.trackedOccupants ?? [:] },
            now: { [weak self] in self?.now() ?? Date() },
            spaceOf: { [weak self] in self?.directory.owner(of: $0) },
            occupantsOf: { [weak self] space in self?.trackedOccupants(on: space) ?? [:] },
            liveFrameOf: { [weak self] id in self?.liveFrameForTracker(id) },
            isMouseDown: { [weak self] in self?.isMouseDown() ?? false },
            dragOutEnabled: { [weak self] in self?.features.dragOutEnabled() ?? true },
            edgeResizeEnabled: {
                [weak self] in self?.features.edgeResizeEnabled() ?? true
            },
            isExpanded: { [weak self] id in self?.isExpanded(id) ?? false }),
        gridProvider: DragTracker.GridProvider(
            grid: { [weak self] space in
                guard let self else { return GridLayout() }
                return self.directory.storedCanvas(for: space ?? .displayless)?.grid
                    ?? GridLayout()
            },
            setGrid: { [weak self] updated, space in
                guard let self else { return }
                self.directory.withCanvas(space ?? .displayless) { $0.grid = updated }
            },
            visibleFrame: { [weak self] space in
                guard let self else { return .zero }
                return self.directory.storedCanvas(for: space ?? .displayless)?.visibleFrame
                    ?? .zero
            },
            windowGap: { [weak self] space in
                guard let self else { return 0 }
                return self.directory.storedCanvas(for: space ?? .displayless)?.windowGap
                    ?? 0
            },
            screenFrame: { [weak self] space in
                guard let self else { return .zero }
                return self.directory.screenFrame(for: space ?? .displayless)
            }),
        onDragEnd: { [weak self] decision in self?.handleDragEnd(decision) },
        scheduleDragEnd: scheduleDragEnd,
        scheduleReleaseDecision: scheduleReleaseDecision,
        log: { [weak self] in self?.dbg($0) })

    /// Display set provider. Production is the memoized ScreenInventory;
    /// tests inject a live synthetic list. Every canvas mutation refreshes
    /// the memo through the directory before reading it (a Dock or
    /// menu-bar change may post no notification), so an action always
    /// sizes against current geometry. Called on every tiling action
    /// (never cached between them), so replugs and rearranges take effect
    /// without an observer.
    private let screens: ScreenProvider
    /// The one owner of display + Space identity: the canvas table, stale
    /// marks, last focus, visibility, and the withheld-Space fallback.
    private lazy var directory = CanvasDirectory(
        screens: screens,
        activeSpace: { [weak self] in self?.gateway.activeSpace(on: $0) },
        focusedWindow: { [weak self] in self?.gateway.focusedWindow() },
        frameOf: { [weak self] in self?.gateway.frame(of: $0) },
        preTileFrameOf: { [weak self] in self?.preTileFrame(of: $0) },
        refreshScreens: { [weak self] in self?.screenInventory?.invalidate() },
        defaultLayout: { [weak self] in self?.features.defaultLayout() ?? .fresh },
        windowGap: { [weak self] in self?.features.windowGap() ?? 0 },
        now: now)
    /// The controller-owned identity register: the id each handle wears,
    /// the allocator, the death clock, and pending convergence checks.
    /// Ownership is read through the directory, so the canvas records
    /// remain the only owner of which canvas a window lives on.
    private lazy var register = WindowRegister(
        owner: { [weak self] in self?.directory.owner(of: $0) },
        releaseForeignClaim: { [weak self] id, owner in
            self?.releaseRecordClaimedByAnotherCanvas(id, on: owner)
        },
        schedule: scheduleVerify)

    /// Invalidates the scheduled prune tick, when one exists.
    private var pruneCancel: (() -> Void)?
    private var screenObserver: NSObjectProtocol?

    /// Death must be confirmed across this window before a slot
    /// releases: a liveness probe that reads dead can be a transient,
    /// not a death. During a laptop lid close, AX answers
    /// `.invalidUIElement` for LIVE windows while the display tears
    /// down (observed on live AX: three tiled windows all pruned by
    /// one tick mid-transition) — the same error a genuinely closed
    /// window returns, so the error code alone cannot distinguish
    /// gone from unreachable. Requiring the dead reading to persist
    /// across `deathConfirmation` seconds (two prune ticks) lets a
    /// transient recover — the machine sleeps before a second tick
    /// can run, and on wake the probes answer again — while a really
    /// dead window releases its slot on the next tick.
    private let deathConfirmation: TimeInterval
    /// Wall clock for the pending-death log and the drag tracker's echo
    /// bookkeeping (write timestamps, the settle and stale windows, and
    /// fresh hand evidence). Injectable so tests move it instead of
    /// waiting on real seconds.
    private let now: () -> Date
    /// Monotonic awake clock for the confirmation window: seconds of
    /// uptime that do NOT include machine sleep. A wall clock would let
    /// a lid close add its sleeping hours to a pending death, so a
    /// `deadSince` entry left before sleep would confirm on the first
    /// post-wake tick and untile a live window. Uptime freezes across
    /// the sleep, so the window still needs its full `deathConfirmation`
    /// seconds with the machine awake. Injectable so tests advance it
    /// instead of waiting on real seconds.
    private let uptime: () -> TimeInterval

    /// Called after any state change (for menu refresh).
    var onChange: (() -> Void)?

    /// Live label of the Switch Layout hotkey, used by the inert-key
    /// receipt to teach the real recovery. Nil when the action is
    /// disabled, its registration failed, or hotkeys are not running;
    /// the receipt then names the menu row instead.
    var switchLayoutLabelProvider: (() -> String?)?

    /// Called when keyboard focus moves to a window on another display
    /// or another Mission Control Space without any tiling action. The
    /// glyph follows the cursor, not focus, so this route only
    /// supersedes the sticky receipt; the menu rebuilds from a fresh
    /// snapshot when it opens. A move within one canvas is ignored.
    var onFocusedSpaceChange: (() -> Void)?

    /// The cursor moved to a display other than the last one seen, with
    /// no tiling action. The status icon follows the cursor; the menu
    /// follows focus and never rebuilds for this.
    var onCursorDisplayChange: (() -> Void)?

    /// A late outcome with no action caller to return a receipt to: the
    /// silent-ignore convergence rollback. It hands the delegate the same
    /// receipt shape the actions return, so a late refusal still speaks
    /// once and the menu carries it instead of only logging it.
    var onLateReceipt: ((ActionReceipt) -> Void)?

    /// Whether the mouse button is currently down. The drag tracker reads
    /// it to tell a hand drag from a programmatic move. Injectable so
    /// tests can stage a drag without a real mouse.
    var isMouseDown: () -> Bool

    private static let debugLogging = ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1"

    private func dbg(_ message: @autoclosure () -> String) {
        if Self.debugLogging {
            NSLog("Tiled: %@", message())
        }
    }


    init(
        gateway: WindowGateway = LiveWindowGateway(),
        features: FeaturePolicy = FeaturePolicy(),
        pruneInterval: TimeInterval? = 5.0,
        scheduleDragEnd: @escaping DragTracker.DragEndScheduler = DragTracker.scheduleDragEndOnMain,
        scheduleReleaseDecision: @escaping DragTracker.DragEndScheduler = DragTracker.scheduleReleaseDecisionOnMain,
        scheduleVerify: @escaping DragTracker.DragEndScheduler = DragTracker.scheduleVerifyOnMain,
        scheduleServerPoll: @escaping ServerPollScheduler = TilingController.scheduleServerPollOnMain,
        schedulePrune: @escaping PruneScheduler = TilingController.schedulePruneOnMain,
        screens: ScreenProvider? = nil,
        deathConfirmation: TimeInterval = 3.0,
        now: @escaping () -> Date = Date.init,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        observeMouseUp: (@escaping () -> Void) -> Void = { _ in },
        observeMouseDown: (@escaping (CGPoint) -> Void) -> Void = { _ in },
        observeMouseDragged: (@escaping () -> Void) -> Void = { _ in },
        observeCursorMove: (@escaping (CGPoint) -> Void) -> Void = { _ in },
        isMouseDown: @escaping () -> Bool = { NSEvent.pressedMouseButtons != 0 }
    ) {
        self.gateway = gateway
        self.features = features
        self.scheduleDragEnd = scheduleDragEnd
        self.scheduleReleaseDecision = scheduleReleaseDecision
        self.scheduleVerify = scheduleVerify
        self.scheduleServerPoll = scheduleServerPoll
        self.deathConfirmation = deathConfirmation
        self.now = now
        self.uptime = uptime
        self.isMouseDown = isMouseDown
        // The production list is memoized: every canvas read, cursor move,
        // and menu row asks for it, and each uncached build queries the
        // window server once per display for its persistent UUID. An
        // injected provider is the test's own seam and is handed over as
        // is: a suite replaces it to simulate a display change and expects
        // the next read to see it, with no notification in between.
        if let screens {
            self.screenInventory = nil
            self.screens = screens
        } else {
            let inventory = ScreenInventory {
                NSScreen.screens.enumerated().map {
                    ScreenInfo(appKit: $0.element, index: $0.offset)
                }
            }
            self.screenInventory = inventory
            self.screens = { inventory.current() }
        }
        // Windows closed while tiled otherwise linger as ghosts until the
        // next hotkey; release their slots within seconds instead.
        // `pruneInterval == nil` schedules no tick: tests pass nil so no
        // live timer races a test run, and drive `pruneDeadWindows`
        // directly instead. The scheduler seam lets a test capture the tick
        // and fire it without waiting on wall-clock time.
        if let pruneInterval {
            pruneCancel = schedulePrune(pruneInterval) { [weak self] in
                guard let self else { return }
                let before = self.allTiledWindows.count
                self.pruneDeadWindows(allRecords: true)
                if self.allTiledWindows.count != before {
                    self.onChange?()
                }
            }
        } else {
            pruneCancel = nil
        }
        // Reassert the layout when displays change (unplug, rearrange,
        // resolution): splitter fractions stay valid, pixels don't.
        // Hidden Spaces cannot be corrected now (writing an off-Space
        // window can pull it onto the active Space), so they are marked
        // stale and re-asserted when the user swipes back to them.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.dbg("screens changed; reasserting visible canvases")
            // Drop the memo before anything re-reads: the reassert must
            // size against the new display set, not the one being replaced.
            self.screenInventory?.invalidate()
            self.directory.refreshAllFrames()
            self.directory.markAllStale()
            self.applyAll()
            self.onChange?()
        }
        // A quit is the one death reading that needs no window-server
        // corroboration: a terminated pid owns no windows. The adapter
        // already watches the workspace's termination notification to
        // retire its own bookkeeping; hearing it here frees that app's
        // tiled slots on the notification instead of waiting for the next
        // prune sweep — which is the lag a Cmd+W that quits a single-
        // window app otherwise showed.
        gateway.observeAppTerminations { [weak self] pid, handles in
            self?.appTerminated(pid: pid, handles: handles)
        }
        // Mouse presses/drags supply the hand evidence a move tick cannot
        // carry (see DragTracker.mousePressed/mouseDragged), and mouse-up
        // reasserts the canvas after an edge drag, dragged window
        // included (see DragTracker.mouseLifted). AppDelegate wires the production
        // monitors; the no-op defaults keep tests from installing real
        // event monitors.
        observeMouseDown { [weak self] point in self?.mousePressed(at: point) }
        observeMouseDragged { [weak self] in self?.mouseDragged() }
        observeMouseUp { [weak self] in self?.mouseLifted() }
        // The cursor's display picks the canvas the status glyph depicts;
        // see `cursorMoved(to:)`. The no-op default keeps tests from
        // installing real event monitors; AppDelegate wires the
        // production registrar.
        observeCursorMove { [weak self] point in self?.cursorMoved(to: point) }
        // A double-click on a title bar runs the expand toggle for that
        // window; the gateway owns the tap and consumes the click. Pre-trust
        // the live tap cannot install, so subscribe now when AX is already
        // trusted and let the permission flow call it again once it is.
        if gateway.isTrusted {
            observeTitleBarDoubleClicks()
        }
        // Focus moving to another display or Space changes the status
        // glyph with no tiling action. Subscribe now when AX is already
        // trusted; the permission flow calls `observeFocus()` again
        // once it is. Space changes themselves need no trust: the
        // workspace notification is public.
        if gateway.isTrusted {
            observeFocus()
        }
        gateway.observeSpaceChanges { [weak self] in
            self?.activeSpaceMayHaveChanged()
        }
        observeWindowCreations()
    }

    deinit {
        pruneCancel?()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    /// (Re)subscribes the window-creation hook. Called once from `init`
    /// and again when Accessibility trust arrives (see
    /// `AppDelegate.start`): pre-trust, every per-app observer creation
    /// fails, so a first-run launch would otherwise leave already-running
    /// apps unsubscribed until relaunch. Repeating is safe: the registry
    /// dedupes subscribed pids, and failed attempts retry.
    func observeWindowCreations() {
        // The gateway owns delivery (per-app creation subscriptions
        // live); this route only adopts the newborn, never tiles or
        // resizes it. The delivered frame is the birth's one read: it
        // rides the notification, so the record needs no second look at
        // the window.
        gateway.observeWindowCreations { [weak self] handle, frame in
            self?.handleWindowCreated(handle, at: frame)
        }
    }

    // MARK: Title-bar double-click

    /// Subscribes the title-bar double-click gesture through the gateway,
    /// replacing any previous subscription. Safe to call more than once:
    /// the permission flow calls it again once Accessibility trust arrives,
    /// because the live event tap cannot install before it. The live feature
    /// switch is pushed first, so a launch with the gesture disabled never
    /// arms a tap that would consume a click.
    func observeTitleBarDoubleClicks() {
        applyFeatures()
        gateway.observeTitleBarDoubleClicks { [weak self] handle in
            self?.titleBarDoubleClicked(handle)
        }
    }

    /// Pushes one Features snapshot, or the policy's live value when the
    /// caller has none. The change plan names the work a delta requires:
    /// the title-bar tap the gateway arms, the tile gap every canvas's
    /// rects derive from, and the default layout untouched canvases
    /// follow. Reflow, drag-out, and edge resizing read their switches
    /// live at the next action, so they need no push.
    ///
    /// A nil previous snapshot is the first push: the tap is armed
    /// unconditionally, and a canvas holding a different gap than the
    /// snapshot is re-derived. The snapshot from the Features tab is the
    /// value the tab just persisted, so the engine's live reads agree
    /// with it.
    func applyFeatures(_ next: FeatureSettings? = nil) {
        let settings = next ?? features.snapshot()
        let plan = settings.changePlan(from: appliedFeatures)
        if plan.armsTitleBarGesture {
            gateway.setTitleBarDoubleClicksEnabled(
                settings.titleBarDoubleClickExpand)
        }
        // The gap is canvas geometry like the visible frame: a change must
        // land on the tiles already on screen, not wait for the next one.
        // The stored gap is compared too, so a first push after a canvas
        // was established catches a value that changed before it.
        if plan.rederivesGap || canvasGapDiffers(from: settings.windowGap) {
            windowGapChanged()
        }
        if plan.adoptsDefaultLayout {
            adoptDefaultLayout(settings.defaultLayout)
        }
        appliedFeatures = settings
    }

    /// Whether any established canvas still holds a gap other than `gap`.
    private func canvasGapDiffers(from gap: CGFloat) -> Bool {
        directory.allKeys.contains { key in
            directory.storedCanvas(for: key)?.windowGap != gap
        }
    }

    /// An untouched canvas (empty, no explicit choice) follows a changed
    /// default layout; one the user filled or switched keeps its own.
    /// Nothing is written: the canvas has nothing on screen to move, and
    /// the next tile request derives from the adopted layout.
    private func adoptDefaultLayout(_ layout: LayoutKind) {
        for key in directory.allKeys {
            directory.modifyCanvas(key) { canvas in
                guard !canvas.layoutChosen,
                    canvas.holdsNothing(defaultLayout: layout)
                else { return }
                canvas.state.setLayout(layout)
            }
        }
    }

    /// Accessibility returned after a revoke while the app ran: the gateway
    /// rebuilds the tap, observers, and birth subscriptions the old grant
    /// armed. See `AppDelegate.accessibilityTrustDidChange`.
    func rearmAfterTrustRegained() {
        gateway.rearmAfterTrustRegained()
    }

    /// One title-bar double-click, resolved to its window by the gateway.
    /// The action is the `⌥⇧⏎` toggle for that window rather than whatever
    /// holds keyboard focus. The gesture has no caller to return a receipt
    /// to, so it travels the late-receipt route: a landed expansion stays
    /// silent, and a refusal speaks once and reaches the menu.
    private func titleBarDoubleClicked(_ handle: WindowHandle) {
        let receipt = handleExpandToggle(for: handle)
        onLateReceipt?(receipt)
    }

    // MARK: Focus observation

    /// Subscribes to keyboard-focus moves through the gateway, replacing
    /// any previous subscription. Safe to call more than once: the
    /// permission flow calls it again once Accessibility trust arrives.
    func observeFocus() {
        gateway.observeFocusChanges { [weak self] in
            self?.focusedCanvasMayHaveChanged()
        }
    }

    /// One focus notification: report only when the canvas key moved,
    /// so switching between two windows on the same display and Space
    /// never redraws a glyph whose layout and occupancy are unchanged.
    private func focusedCanvasMayHaveChanged() {
        guard directory.noteFocusedKey(directory.focusedKey()) else { return }
        onFocusedSpaceChange?()
    }

    // MARK: Cursor observation

    /// One cursor-move event: report only when the resolved display
    /// changed, so per-event calls at mouse rate never turn into UI
    /// work while the cursor stays on one display.
    private func cursorMoved(to point: CGPoint) {
        guard directory.noteCursor(at: point) else { return }
        onCursorDisplayChange?()
    }

    /// Records the cursor's display from an injected point, answering
    /// whether it moved. The presenter's seam for tests: the live
    /// registrar path is `cursorMoved(to:)`.
    @discardableResult
    func noteCursor(at point: CGPoint) -> Bool {
        directory.noteCursor(at: point)
    }

    /// The same question from the live mouse location. The presenter
    /// seeds at first draw and at menu open: event delivery during menu
    /// tracking is not guaranteed, so the seed makes the glyph correct
    /// without trusting the monitors (`NSEvent.mouseLocation` needs no
    /// accessibility trust).
    @discardableResult
    func noteCursorFromMouseLocation() -> Bool {
        noteCursor(at: NSEvent.mouseLocation)
    }

    /// One workspace notification: a swipe changed the Space shown on
    /// some display. The newly visible canvas may have missed a display
    /// reassertion while hidden, and the menu aggregates visible
    /// canvases, so both the stale reassert and the menu refresh are
    /// unconditional; only the glyph is scoped to the pointer's display.
    private func activeSpaceMayHaveChanged() {
        directory.refreshFrames(directory.visibleKeys())
        reassertStaleActiveSpaces()
        if directory.noteFocusedKey(directory.focusedKey()) {
            onFocusedSpaceChange?()
        }
        onChange?()
    }

    /// Re-applies every currently visible canvas that a display change
    /// marked stale, and clears the marks. One pass per screen; the
    /// active Space lookup is fresh, so a swipe is enough to know which
    /// canvas just appeared.
    private func reassertStaleActiveSpaces() {
        let stale = directory.visibleKeys().filter { directory.isMarkedStale($0) }
        guard !stale.isEmpty else { return }
        for key in stale {
            dbg("reasserting stale canvas screen=\(key.screen?.rawValue ?? -1)")
            applyAll(on: key)
        }
    }

    // MARK: Hotkey entry point

    /// The requester for a slot hotkey and the canvas the request belongs
    /// to: prunes dead windows first, then resolves the focused window's
    /// handle, its live registry id (nil when not yet claimed), and the
    /// canvas its frame belongs to. Nil when nothing is focused; the
    /// caller's receipt answers that case. Does not claim the id: resolution
    /// against the canvas's layout happens first, and an inert key must
    /// leave the window unclaimed.
    private func focusedTarget()
        -> (handle: WindowHandle, liveID: WindowID?, key: TilingSpaceKey)?
    {
        guard let handle = gateway.focusedWindow() else {
            dbg("no focused window")
            return nil
        }
        // Resolve the canvas the request will act on, then probe only
        // that canvas: the action cannot write another one, and a dead
        // record elsewhere will be swept on its own action or the timer.
        // The frame is read once for both the key and the prune.
        let frame = gateway.frame(of: handle)
        let liveID = register.liveID(for: handle)
        let key = directory.keyForRequester(
            owned: liveID.flatMap { directory.owner(of: $0) },
            frame: frame,
            preTileFrame: liveID.flatMap { record(of: $0)?.preTileFrame })
        pruneDeadWindows(on: [key])
        return (handle, register.liveID(for: handle), key)
    }

    /// The canvas a handle's request belongs to, without pruning: an
    /// owned canvas wins while its display is attached, else the live
    /// frame's display, else the pre-tile frame's, else the focused one.
    private func requestKey(for handle: WindowHandle) -> TilingSpaceKey {
        let liveID = register.liveID(for: handle)
        return directory.keyForRequester(
            owned: liveID.flatMap { directory.owner(of: $0) },
            frame: gateway.frame(of: handle),
            preTileFrame: liveID.flatMap { record(of: $0)?.preTileFrame })
    }

    /// One slot-key request, answered with the one receipt every surface
    /// presents. The key resolves against the requesting canvas's own
    /// layout, never keyboard focus: a key with no slot in that layout is
    /// inert and says where it belongs. A landed placement stays silent
    /// (the canvas's notice carries it); a no-op, refusal, or deferral
    /// names itself once.
    @discardableResult
    func handle(slotKey key: SlotKey) -> ActionReceipt {
        let focusedSpace = directory.focusedKey()
        guard let target = focusedTarget() else {
            let layout = canvas(for: focusedSpace).state.layout
            if key.slot(in: layout) == nil {
                return inertReceipt(key: key, layout: layout, on: focusedSpace)
            }
            return noFocusedWindowReceipt(on: focusedSpace)
        }
        let layout = canvas(for: target.key).state.layout
        guard let slot = key.slot(in: layout) else {
            return inertReceipt(key: key, layout: layout, on: target.key)
        }
        // Claim only once the key has a slot in the requester's canvas:
        // an inert press must not hand a strange window to this canvas.
        // `stageClaim` leaves a record on another canvas live until the
        // placement stands; a refusal aborts the staged id instead of
        // destroying the old canvas.
        let claim = register.stageClaim(target.handle, on: target.key)
        return place(slot: slot, requester: target.handle, claim: claim, on: target.key)
    }

    /// The manage row's "Tile Focused Window Here": the row names a tiled
    /// window and the canvas it lives on. The action is a slot request on
    /// that same canvas, so the focused window takes the row's slot and
    /// same-canvas behavior matches pressing the row's slot key exactly.
    /// A row on another canvas (a background display or Space) cannot
    /// migrate the focused window, so it answers honestly instead of
    /// tiling on the focused canvas; a row whose window has meanwhile been
    /// untiled answers instead of committing a stale slot.
    @discardableResult
    func handleTileHere(window id: WindowID) -> ActionReceipt {
        // Both branches below prune before they act (`focusedTarget` or
        // `handle(slotKey:)`); a second sweep here doubled the cost of
        // every row click for no gain.
        guard let canvas = directory.owner(of: id),
            let rowSlot = directory.storedCanvas(for: canvas)?.state.slot(of: id)
        else {
            return tileHereNoLongerTiledReceipt(on: focusedTilingSpace)
        }
        // No focused window keeps the standard no-focused answer, exactly
        // as the slot key would answer it.
        guard let target = focusedTarget() else {
            return handle(slotKey: rowSlot.key)
        }
        // `focusedTarget` resolves the requester's canvas, and that heal
        // can re-key a withheld fallback onto the Space the display now
        // names. The row's captured key may be gone while its window is
        // still tiled on the re-keyed canvas, so ownership is re-resolved
        // before the slot is read.
        // `focusedTarget` resolved the requester's canvas; the row's own
        // canvas is a second write destination only when it is a
        // different canvas (another display). Its dead records must be
        // probed too; a same-canvas row was already swept.
        if canvas != target.key {
            pruneDeadWindows(on: [canvas])
        }
        guard let rowCanvas = directory.owner(of: id) else {
            return tileHereNoLongerTiledReceipt(on: focusedTilingSpace)
        }
        // `focusedTarget` pruned: the row's window may have just been
        // released, and a row whose premise is gone answers instead of
        // tiling into a slot nobody owns.
        guard let slot = directory.storedCanvas(for: rowCanvas)?.state.slot(of: id) else {
            return tileHereNoLongerTiledReceipt(on: rowCanvas)
        }
        guard target.key == rowCanvas else {
            let sentence = MenuText.tileHereOnAnotherCanvasAnnouncement()
            return ActionReceipt(
                canvas: rowCanvas, performed: false,
                notice: sentence, announcement: sentence)
        }
        // The target is already resolved and the row's slot is the one its
        // own canvas holds, so this is the slot-key body without a second
        // resolve (which would sweep liveness for every tiled record
        // again, right after the first sweep).
        let claim = register.stageClaim(target.handle, on: target.key)
        return place(
            slot: slot, requester: target.handle, claim: claim, on: rowCanvas)
    }

    /// The row answered because the window it names is no longer tiled.
    /// The sentence is written to the answering canvas, exactly as a slot
    /// request writes its receipt: `NoticePresentation.overlay` reads the
    /// canvas notice for a same-canvas receipt, so a receipt alone would
    /// leave the menu silent. Never establishes a canvas just to carry the
    /// sentence.
    private func tileHereNoLongerTiledReceipt(on space: TilingSpaceKey) -> ActionReceipt {
        let sentence = MenuText.tileHereNoLongerTiledAnnouncement()
        directory.modifyCanvas(space) { $0.notice = sentence }
        return ActionReceipt(
            canvas: space, performed: false,
            notice: sentence, announcement: sentence)
    }

    /// The old slot-request body: an expanded window comes back to earth,
    /// the canvas plans and settles, and the receipt names the result.
    private func place(
        slot: Slot, requester handle: WindowHandle,
        claim: WindowRegister.StagedClaim, on key: TilingSpaceKey
    ) -> ActionReceipt {
        let id = claim.id
        let hadSlot = directory.storedCanvas(for: key)?.state.slot(of: id) != nil
        let context = placementContext(for: key)
        var createdRecord = false
        // An expanded window getting a slot hotkey comes back to earth
        // first: its own slot becomes the strict no-op below; a different
        // slot retiles from the collapsed state.
        let (collapse, outcome) = directory.withCanvas(key) { canvas in
            createdRecord = canvas.attach(id, handle: handle)
            let collapse = canvas.isExpanded(id)
                ? canvas.collapseExpanded(id, context: context)
                : nil
            return (collapse, canvas.apply(slot: slot, requester: id, context: context))
        }
        // A slot request clears an older deferred restore only when it
        // actually claims the window. A refused first tiling leaves no
        // record and no slot, so a restore still pending on the canvas the
        // window came from remains live; only a tiled requester's refusal
        // (its old slot survives) is still a claim.
        let claimed: Bool
        switch outcome.result {
        case .placed, .alreadyTiled, .deferred: claimed = true
        case .refused: claimed = hadSlot
        case .nothingToEvict, .expandRefused, .expandNoFrame, .expandBlocked,
            .noFrame, .switched, .alreadyInLayout:
            claimed = false
        }
        if claimed {
            register.commitStaged(claim)
            discardDeferredRestores(for: handle)
        } else {
            register.abortStaged(claim)
            if createdRecord {
                // A record attached for a request that never committed is
                // not ownership: the window was not tiled, and keeping the
                // zero-frame record would make a later birth look like a
                // duplicate and delay death cleanup. Drop it without a
                // frame write.
                let cleanup = placementContext(for: key)
                directory.withCanvas(key) {
                    $0.discard(window: id, context: cleanup)
                }
                register.forget(id)
            }
        }
        let collapsed = collapse != nil
        if case .alreadyTiled = outcome.result {
            // Already in that tile: a strict no-op; no state, error, or
            // menu side effects. Still answers once so the hotkey path can
            // confirm subtly (the Welcome tab teaches this as safety).
            dbg("noop win\(id) already in \(slot.rawValue)")
            // A collapse that ran just before the no-op already wrote a
            // frame, so the menu must refresh even though the placement
            // itself changed nothing.
            if collapsed { onChange?() }
            return placementReceipt(
                outcome.result, slot: slot, collapse: collapse?.result, on: key)
        }
        apply(outcome, on: key)
        if collapsed { onChange?() }
        // The reflow's survivors share the event's undo chapter: undo
        // restores the pre-event world in one ⌃⇧⌘Z (a move with no
        // eviction has no chapter of its own, so the reflow starts one).
        // The canvas pushed the chapter; the coordinator refreshes.
        onChange?()
        return placementReceipt(
            outcome.result, slot: slot, collapse: collapse?.result, on: key)
    }

    /// A slot key pressed in a layout that has no such position. The
    /// sentence is written to the acting canvas and spoken unchanged; the
    /// key performs nothing and claims no window.
    private func inertReceipt(
        key: SlotKey, layout: LayoutKind, on space: TilingSpaceKey
    ) -> ActionReceipt {
        // The switch hotkey acts on the display under the cursor, not on
        // the requester's canvas. Name it only when the two agree; from a
        // background display the recovery is the menu row, or the press
        // would switch a different screen.
        let switchLabel = directory.cursorKey() == space
            ? switchLayoutLabelProvider?() : nil
        let sentence = MenuText.inertSlotKeyAnnouncement(
            key: key, layout: layout, switchLabel: switchLabel)
        directory.withCanvas(space) {
            $0.error = nil
            $0.notice = sentence
        }
        onChange?()
        return ActionReceipt(
            canvas: space, performed: false, notice: sentence, announcement: sentence)
    }

    /// The Switch Layout hotkey: toggles the canvas on the display the
    /// cursor is on — the display the user is pointing at, whether or not
    /// a window there holds focus. The menu's targeted row follows focus
    /// instead (see `handleSwitchLayout(to:)`).
    @discardableResult
    func handleSwitchLayout() -> ActionReceipt {
        let space = directory.cursorKey()
        pruneDeadWindows(on: [space])
        let target = canvas(for: space).state.layout.other
        return switchLayout(to: target, on: space)
    }

    /// The menu's targeted switch: the row captured the destination when
    /// the menu was built, so it still means "go to Sixths" even if the
    /// focused canvas changed while the menu sat open.
    @discardableResult
    func handleSwitchLayout(to target: LayoutKind) -> ActionReceipt {
        let space = directory.focusedKey()
        pruneDeadWindows(on: [space])
        return switchLayout(to: target, on: space)
    }

    /// One canvas switch: call, apply, refresh, answer. A refused restore
    /// is a failure receipt; the layout itself still changed.
    private func switchLayout(to target: LayoutKind, on space: TilingSpaceKey) -> ActionReceipt {
        let outcome = directory.withCanvas(space) {
            $0.switchLayout(to: target, context: placementContext(for: space))
        }
        apply(outcome, on: space)
        onChange?()
        let error = directory.storedCanvas(for: space)?.error
        switch outcome.result {
        case .switched(let layout, let untiled):
            let spoken = MenuText.switchedLayoutAnnouncement(
                layout: layout, untiled: untiled)
            return receipt(
                canvas: space, performed: error == nil, failure: error,
                success: spoken, noOp: spoken)
        case .alreadyInLayout(let layout):
            return receipt(
                canvas: space, performed: false, failure: nil,
                success: MenuText.switchedLayoutAnnouncement(layout: layout, untiled: 0),
                noOp: MenuText.alreadyInLayoutAnnouncement(layout: layout))
        default:
            return ActionReceipt(
                canvas: space, performed: false,
                notice: error, announcement: error)
        }
    }

    /// One receipt for a hotkey or menu action that found no focused
    /// window. The no-op still names itself rather than staying silent.
    private func noFocusedWindowReceipt(on space: TilingSpaceKey) -> ActionReceipt {
        let canvas = directory.storedCanvas(for: space)
        return ActionReceipt(
            canvas: space, performed: false,
            notice: canvas?.error ?? canvas?.notice,
            announcement: MenuText.noFocusedWindowAnnouncement())
    }

    /// One slot request's receipt. The placement result speaks first; a
    /// collapse that failed or deferred before an otherwise silent
    /// placement still speaks, because the window did not come back to
    /// earth. A refusal's notice prefers the canvas's refusal sentence.
    private func placementReceipt(
        _ result: TilingSpace.Outcome.Result,
        slot: Slot,
        collapse: TilingSpace.Outcome.Result?,
        on space: TilingSpaceKey
    ) -> ActionReceipt {
        let canvas = directory.storedCanvas(for: space)
        let notice = canvas?.error ?? canvas?.notice
        switch result {
        case .refused(let windowName):
            let announcement = MenuText.refusedAnnouncement(windowName: windowName)
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .deferred:
            return ActionReceipt(
                canvas: space, performed: true, notice: notice,
                announcement: MenuText.deferredOffSpaceAnnouncement())
        case .alreadyTiled:
            return ActionReceipt(
                canvas: space, performed: false, notice: notice,
                announcement: MenuText.alreadyTiledAnnouncement(slot: slot))
        case .expandRefused(let windowName):
            let announcement = MenuText.expandRefusedAnnouncement(windowName: windowName)
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .expandNoFrame:
            let announcement = MenuText.expandNoFrameAnnouncement()
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .expandBlocked(let windowName):
            let announcement = MenuText.expandBlockedAnnouncement(windowName: windowName)
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .noFrame:
            let announcement = MenuText.tileNoFrameAnnouncement()
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        // `.nothingToEvict`, `.switched`, and `.alreadyInLayout` come from
        // the evict and switch entry points, not from `place`; the arms
        // keep the shared Result switch exhaustive. They are unreachable
        // here, so no receipt built on this path can grow a silent no-op.
        case .nothingToEvict:
            return ActionReceipt(
                canvas: space, performed: false, notice: notice,
                announcement: nil)
        case .switched(let layout, let untiled):
            return ActionReceipt(
                canvas: space, performed: true, notice: notice,
                announcement: MenuText.switchedLayoutAnnouncement(
                    layout: layout, untiled: untiled))
        case .alreadyInLayout(let layout):
            return ActionReceipt(
                canvas: space, performed: false, notice: notice,
                announcement: MenuText.alreadyInLayoutAnnouncement(layout: layout))
        case .placed:
            if case .expandRefused(let windowName)? = collapse {
                let announcement = MenuText.expandRefusedAnnouncement(windowName: windowName)
                return ActionReceipt(
                    canvas: space, performed: false,
                    notice: canvas?.error ?? announcement,
                    announcement: announcement)
            }
            if case .deferred? = collapse {
                return ActionReceipt(
                    canvas: space, performed: true, notice: notice,
                    announcement: MenuText.deferredOffSpaceAnnouncement())
            }
            return ActionReceipt(
                canvas: space, performed: true, notice: notice, announcement: nil)
        }
    }

    /// One expand toggle's receipt. A landed toggle stays silent (the
    /// canvas's notice/error carries it); a refusal or deferral answers
    /// once, and a deferral is never a failure.
    private func expansionReceipt(
        _ result: TilingSpace.Outcome.Result,
        on space: TilingSpaceKey
    ) -> ActionReceipt {
        let canvas = directory.storedCanvas(for: space)
        let notice = canvas?.error ?? canvas?.notice
        switch result {
        case .deferred:
            return ActionReceipt(
                canvas: space, performed: true, notice: notice,
                announcement: MenuText.deferredOffSpaceAnnouncement())
        case .expandRefused(let windowName):
            let announcement = MenuText.expandRefusedAnnouncement(windowName: windowName)
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .expandNoFrame:
            let announcement = MenuText.expandNoFrameAnnouncement()
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .expandBlocked(let windowName):
            let announcement = MenuText.expandBlockedAnnouncement(windowName: windowName)
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .refused(let windowName):
            let announcement = MenuText.refusedAnnouncement(windowName: windowName)
            return ActionReceipt(
                canvas: space, performed: false,
                notice: canvas?.error ?? announcement,
                announcement: announcement)
        case .nothingToEvict, .alreadyTiled, .noFrame, .switched, .alreadyInLayout:
            return ActionReceipt(
                canvas: space, performed: false, notice: notice,
                announcement: nil)
        case .placed:
            return ActionReceipt(
                canvas: space, performed: true, notice: notice,
                announcement: nil)
        }
    }

    /// Applies one canvas action's coordinator effects: the handle
    /// registry, observation, raising, focus, and the convergence
    /// schedule. `notice`/`error` are already on the canvas.
    private func apply(_ outcome: TilingSpace.Outcome, on key: TilingSpaceKey) {
        // Restored-not-re-housed windows: untiled for good. A re-housed
        // window stayed tiled, so its record and observation survive.
        for evicted in outcome.forget {
            register.forget(evicted)
        }
        for window in outcome.observe {
            observe(window: window)
        }
        // Restored windows sit BELOW the arrangement they left: an
        // evictee returns to its pre-tile frame and must never cover the
        // occupants that stayed (or the requester).
        if outcome.raise {
            raiseOccupants(on: key)
        }
        if !outcome.verify.isEmpty {
            scheduleVerification(of: outcome.verify, on: key)
        }
        if let plan = outcome.verifyMovePlan {
            scheduleMovePlanVerification(plan, on: key)
        }
        // Scheduled after the placement and move checks: a re-housed
        // window that grew is in both lists, and the growth check must be
        // the one the register keeps (a newer schedule supersedes the
        // older).
        for growth in outcome.verifyGrowth {
            scheduleGrowthVerification(growth, on: key)
        }
        for restore in outcome.verifyRestores {
            scheduleRestoreVerification(restore, on: key)
        }
        // A drag-out dropped on another display writes against the drop
        // canvas. When that write deferred, the entry belongs there: the
        // origin's reassert would otherwise skip it forever. Mark the
        // destination stale so its own swipe-back (or the next visible
        // pass) reconciles it.
        for (handle, restore) in outcome.deferredRestoresToFile {
            guard let target = restore.space else { continue }
            directory.withCanvas(target) {
                $0.deferredRestores[handle] = restore
            }
            directory.markStale(target)
        }
    }

    /// One check per move event. The anchor owns the pending entry, so a
    /// newer action for that window supersedes the whole plan; the
    /// closure itself reads every participant at fire time.
    private func scheduleMovePlanVerification(
        _ plan: TilingSpace.MovePlanVerification, on space: TilingSpaceKey
    ) {
        register.scheduleVerification(of: plan.anchor) { [weak self] in
            self?.verifyMovePlan(plan, on: space)
        }
    }

    /// Fires one move event's late check. A moved window keeps its record
    /// and slot, so a silent ignore is narrated, never discarded: a
    /// per-window rollback would strand the other side of a swap or
    /// re-house. The occupancy stays where the event committed it, and
    /// the menu names the window whose screen never agreed.
    private func verifyMovePlan(
        _ plan: TilingSpace.MovePlanVerification, on space: TilingSpaceKey
    ) {
        guard let errorSpace = directory.owner(of: plan.anchor),
            let canvas = directory.storedCanvas(for: errorSpace),
            canvas.state.slot(of: plan.anchor) == plan.anchorSlot
        else { return }
        var ignored: [WindowID] = []
        for move in plan.moves {
            guard directory.owner(of: move.window) == errorSpace,
                canvas.state.slot(of: move.window) == move.to,
                tracker.convergence(for: move.window) == .ignored
            else { continue }
            ignored.append(move.window)
        }
        guard !ignored.isEmpty else { return }
        let names = ignored.compactMap { appName(for: $0) }
        let announcement = names.count == ignored.count
            ? (names.count == 1
                ? MenuText.moveIgnoredAnnouncement(windowName: names[0])
                : MenuText.moveIgnoredAnnouncement(count: names.count))
            : MenuText.moveIgnoredAnnouncement(count: ignored.count)
        // Clear the stale expectation and measure the next drag from the
        // frame the app actually left the window at.
        for window in ignored {
            tracker.cancelExpected(window)
            if let handle = directory.storedCanvas(for: errorSpace)?
                .record(of: window)?.handle,
                let live = gateway.frame(of: handle)
            {
                tracker.seedBaseline(window, live)
            }
        }
        var hadError = false
        directory.modifyCanvas(errorSpace) { canvas in
            hadError = canvas.error != nil
            if !hadError { canvas.error = announcement }
        }
        // Refresh first, exactly as the placement's late check does: the
        // receipt must not be superseded by the change it causes.
        onChange?()
        onLateReceipt?(ActionReceipt(
            canvas: errorSpace, performed: false,
            notice: announcement, announcement: announcement))
        dbg("verify move FAILED: silent ignore, left in its current tile")
    }

    /// Late check for one reflow survivor's growth: the window is still
    /// tiled on screen, so a silent ignore cannot use the placement
    /// rollback (which discards the record and slot). The occupancy goes
    /// back to the slot the window visibly holds, with no frame write;
    /// the tracker forgets the expectation and measures the next drag
    /// from that slot.
    private func scheduleGrowthVerification(
        _ growth: TilingSpace.GrowthVerification, on space: TilingSpaceKey
    ) {
        register.scheduleVerification(of: growth.window) { [weak self] in
            self?.verifyGrowth(growth, on: space)
        }
    }

    /// Fires one growth's late check. Only a write that drew total echo
    /// silence and still holds `to` is judged: a newer placement moved the
    /// window on purpose, and a frame read that failed is a can't-judge.
    private func verifyGrowth(
        _ growth: TilingSpace.GrowthVerification, on space: TilingSpaceKey
    ) {
        guard let owner = directory.owner(of: growth.window),
            directory.storedCanvas(for: owner)?.state.slot(of: growth.window) == growth.to,
            tracker.convergence(for: growth.window) == .ignored
        else { return }
        let name = appName(for: growth.window) ?? "That window"
        var hadError = false
        var baseline: CGRect?
        directory.withCanvas(owner) { canvas in
            hadError = canvas.error != nil
            // The window is still where `from` left it, but the app may
            // have rounded that write. Measure the next drag from the
            // frame the app actually reports, never the target it ignored.
            if let handle = canvas.record(of: growth.window)?.handle {
                baseline = gateway.frame(of: handle)
            }
            if baseline == nil {
                baseline = canvas.rect(for: growth.from)
            }
            canvas.rollbackGrowth(growth)
        }
        tracker.cancelExpected(growth.window)
        if let baseline { tracker.seedBaseline(growth.window, baseline) }
        let announcement = MenuText.growthIgnoredAnnouncement(windowName: name)
        // A later error (e.g. a newer refusal) wins over this late one on
        // the canvas. The receipt still speaks this window's story: an
        // existing error belongs to another action, and borrowing it would
        // print that sentence twice while the ignore went unnamed.
        if !hadError {
            directory.withCanvas(owner) { $0.error = announcement }
        }
        // Refresh first, exactly as the placement's late check does: the
        // receipt must not be superseded by the change it causes.
        onChange?()
        onLateReceipt?(ActionReceipt(
            canvas: owner, performed: false,
            notice: announcement, announcement: announcement))
        dbg("verify growth FAILED win\(growth.window): silent ignore, rolled back")
    }

    /// Late check for one restore write: the window has already left the
    /// canvas, so a silent ignore cannot be rolled back. It is narrated
    /// exactly like a refused restore instead, so the menu never claims a
    /// clean board over a window still sitting in its old tile.
    private func scheduleRestoreVerification(
        _ restore: TilingSpace.RestoreVerification, on space: TilingSpaceKey
    ) {
        _ = scheduleVerify { [weak self] in
            self?.verifyRestore(restore, on: space)
        }
    }

    /// Fires one restore's late check. The question is only whether the
    /// window left the tile it no longer owns: a frame where the tile put
    /// it is the silent ignore this check exists for, and a frame anywhere
    /// else took the write, however much the app rounded the quarter
    /// target (the write policy repins a clamp, it never insists). A frame
    /// read that fails is a can't-judge, exactly as the tracker's
    /// convergence treats it.
    private func verifyRestore(
        _ restore: TilingSpace.RestoreVerification, on space: TilingSpaceKey
    ) {
        // A window tiled again within the check's delay sits on a tile by
        // design, so the restore's question is moot. A merely managed
        // window is not enough: untile-all re-observes every restored
        // handle for its undo chapter, and those floating records must
        // not silence the check that exists to catch a window still
        // sitting in the tile it no longer owns.
        if let liveID = register.liveID(for: restore.handle),
            let owner = directory.owner(of: liveID),
            directory.storedCanvas(for: owner)?.state.slot(of: liveID) != nil
        {
            return
        }
        guard let live = gateway.frame(of: restore.handle) else { return }
        let tolerance = DragTracker.echoTolerance
        guard DragTracker.framesClose(live, restore.from, tolerance: tolerance),
            !DragTracker.framesClose(live, restore.target, tolerance: tolerance)
        else { return }
        // A canvas the prune retired owes the user nothing: modify only an
        // existing one, never establish a stale key just to carry a
        // sentence about a window that is no longer managed. The key was
        // captured when the check was scheduled, and a heal may have
        // re-keyed the withheld fallback since: follow a withheld key to
        // the Space its display now names, but only when that canvas
        // exists too.
        let failureCanvas: TilingSpaceKey?
        if directory.storedCanvas(for: space) != nil {
            failureCanvas = space
        } else if space.space == nil {
            let translated = directory.key(for: space.screen)
            failureCanvas = directory.storedCanvas(for: translated) != nil
                ? translated : nil
        } else {
            failureCanvas = nil
        }
        if let failureCanvas {
            directory.modifyCanvas(failureCanvas) { canvas in
                // A later error wins, exactly as the placement's late check.
                if canvas.error == nil {
                    canvas.error = MenuText.restoreFailureMessage([restore.name])
                }
            }
        }
        dbg("verify restore FAILED: silent ignore, left in its old tile")
        onChange?()
    }

    /// The collaborators one action needs. A fresh context is built per
    /// action so a re-resolved canvas (a swipe, a focus move) is always
    /// reflected; the id allocator writes through to the register.
    private func placementContext(for key: TilingSpaceKey) -> TilingSpace.Context {
        TilingSpace.Context(
            gateway: gateway,
            frameWriter: frameWriter,
            tracker: tracker,
            reflowEnabled: features.reflowEnabled(),
            reflowDirection: features.reflowDirection(),
            space: key,
            allocateID: { [weak self] handle in
                guard let self else { return 0 }
                return self.register.stageClaim(handle, on: key).id
            },
            commitID: { [weak self] id in
                guard let self else { return }
                self.register.commitStagedID(id)
            },
            discardID: { [weak self] id in
                guard let self else { return }
                self.register.abortStagedID(id)
            },
            discardDeferredRestores: { [weak self] handle in
                self?.discardDeferredRestores(for: handle)
            },
            log: { [weak self] message in self?.dbg(message) })
    }

    /// Schedules one convergence check per window, superseding any pending
    /// check for the same window: only the latest write is ever judged.
    private func scheduleVerification(of placed: [WindowID], on space: TilingSpaceKey) {
        for window in placed {
            register.scheduleVerification(of: window) { [weak self] in
                self?.verifyConvergence(window, on: space)
            }
        }
    }

    /// Late silent-ignore check: `scheduleVerification` fires this one
    /// verify-delay after the placement. Converged / inconclusive /
    /// re-placed windows are left alone; a window whose write drew total
    /// AX silence is rolled back exactly like a refused write (slot
    /// released, tracker entry cleared, standard refusal surfaced), so
    /// state and screen agree instead of disagreeing silently.
    private func verifyConvergence(_ id: WindowID, on space: TilingSpaceKey) {
        guard let errorSpace = directory.owner(of: id),
            directory.storedCanvas(for: errorSpace)?.state.slot(of: id) != nil
        else { return }
        guard tracker.convergence(for: id) == .ignored else { return }
        // Name the window before its record goes; the rollback itself
        // writes nothing (the write never took effect).
        let name = appName(for: id) ?? "That window"
        let hasError = directory.withCanvas(errorSpace) { canvas in
            canvas.discard(window: id, context: placementContext(for: errorSpace))
            return canvas.error != nil
        }
        register.forget(id)
        // A later error (e.g. a newer refusal) wins over this late one.
        // Scoped to the window's own canvas: the placement may tile onto
        // a background display or Space while focus sits elsewhere.
        if !hasError {
            directory.withCanvas(errorSpace) {
                $0.error = TilingSpace.refusalMessage(windowName: name)
            }
        }
        // The receipt tells one story about this window. The canvas's
        // error is not borrowed into the notice: an existing one belongs
        // to another action and already renders as its own menu row, so
        // borrowing it would print that sentence twice while the spoken
        // announcement named this window.
        let announcement = MenuText.refusedAnnouncement(windowName: name)
        // Refresh first: `onChange` bumps the notice generation, and a
        // receipt presented before the bump is superseded in the same
        // turn, so a background canvas's sentence would never render.
        onChange?()
        onLateReceipt?(ActionReceipt(
            canvas: errorSpace, performed: false,
            notice: announcement, announcement: announcement))
        dbg("verify FAILED win\(id): silent ignore, rolled back")
    }

    // MARK: Placement (delegated)

    /// Recomputes and pushes rects for all occupants (resize propagation).
    /// Each canvas reasserts its own occupants under its own grid and
    /// reports refusals: the push half of the tracker's decide/push
    /// split. Nil reasserts every currently visible canvas (display
    /// changes); a key scopes to one canvas (reset, restore, stale
    /// reassert). The splitters are already correct on every one of these
    /// paths, so the source is `.grid`.
    private func applyAll(on space: TilingSpaceKey? = nil) {
        let keys: [TilingSpaceKey] =
            if let space { [space] } else { directory.visibleKeys() }
        // One display-list refresh for the whole batch: every canvas in
        // this pass derives from the same display set, so rebuilding the
        // memo per canvas was pure WindowServer IPC.
        directory.refreshFrames(keys)
        for key in keys {
            // The mark means "this canvas still owes a reassert", so it may
            // only be cleared by a reassert with real geometry to write
            // against: `reassert` early-returns on a degenerate visible
            // frame (and an absent display cannot be written), and clearing
            // the mark then would drop the deferred reassert for good.
            let hasGeometry = directory.isDisplayAttached(key.screen)
                && (directory.storedCanvas(for: key)?.visibleFrame)
                    .map { $0.width > 0 && $0.height > 0 } == true
            directory.withCanvas(key, refresh: false) {
                $0.reassert(.grid, context: placementContext(for: key))
            }
            if hasGeometry {
                directory.clearStale(key)
            }
        }
    }

    /// The window gap changed: re-derive every canvas so the tiles on
    /// screen take the new spacing now, not on the next tile. Same shape as
    /// a display change — mark every canvas stale, reassert the visible
    /// ones, and let a hidden one re-derive when the user swipes back
    /// (writing an off-Space window blind could pull it onto the visible
    /// Space) — because the gap, like the visible frame, is canvas geometry
    /// that every rect derives from.
    private func windowGapChanged() {
        directory.markAllStale()
        applyAll()
        onChange?()
    }

    /// The window's frame as the app reports it: the silent-convergence
    /// check consults it before calling echo silence an ignore. Never the
    /// tracker's intent, which equals the push target by definition.
    private func liveFrameForTracker(_ id: WindowID) -> CGRect? {
        guard let record = record(of: id) else { return nil }
        return gateway.frame(of: record.handle)
    }

    // MARK: Registry

    /// Drops `handle`'s deferred pre-tile restore on every canvas. Call
    /// this at a claim (a slot request, an undo re-place, or an expand):
    /// the window's frame now belongs to the new action, so the canvas
    /// it left must never write the old frame over it on the swipe back.
    private func discardDeferredRestores(for handle: WindowHandle) {
        for key in directory.allKeys {
            directory.modifyCanvas(key) { $0.discardDeferredRestore(for: handle) }
        }
    }

    /// Test seam for the ownership invariant (audit M1/L2): the id the
    /// register currently names for `handle` while its record lives. A
    /// forgotten window must leave no entry behind; a live tiled window
    /// names its canvas's id.
    func registeredID(for handle: WindowHandle) -> WindowID? { register.liveID(for: handle) }

    /// Test seam for ticket 09's visibility guard: whether the canvas is
    /// currently marked stale, i.e. still owes a reassert for when its
    /// display or Space becomes visible. A deferred write marks the
    /// canvas; a reassert with real geometry clears it.
    func isMarkedStale(_ space: TilingSpaceKey) -> Bool {
        directory.isMarkedStale(space)
    }

    /// Test seam for the death-bookkeeping half of ticket 02: whether `id`
    /// has an unconfirmed death pending. Forgetting a window must clear
    /// this clock along with the handle entry.
    func hasPendingDeath(_ id: WindowID) -> Bool { register.hasPendingDeath(id) }

    /// Releases the record `id` holds on `owner` because another canvas is
    /// claiming its handle: the freed cells reflow and the coordinator's
    /// bookkeeping drops the id, but no frame is written — the claiming
    /// canvas owns the window's next write.
    private func releaseRecordClaimedByAnotherCanvas(_ id: WindowID, on owner: TilingSpaceKey) {
        let outcome = directory.withCanvas(owner) {
            $0.release(window: id, context: placementContext(for: owner))
        }
        apply(outcome, on: owner)
    }

    /// Drops records whose handle is gone (window closed, app quit).
    /// Called lazily before each hotkey and by the prune timer; internal so
    /// tests can drive ghost cleanup without waiting on the runloop. Only
    /// confirmed deaths prune: a busy app's unanswerable probe is unknown,
    /// and pruning on a maybe would untile a live window.
    ///
    /// How much synchronous Accessibility time one prune may spend
    /// probing tiled records. A responsive app answers in microseconds,
    /// so a normal board is fully probed; one hung app's read can consume
    /// its messaging timeout, and the remaining records then wait for the
    /// next prune instead of stacking that timeout per window. Nothing is
    /// lost: the death clock only starts for records actually probed, and
    /// the next action or timer tick continues the sweep.
    static let pruneProbeBudget: TimeInterval = 0.5

    /// The action path probes tiled records only: only they hold a slot a
    /// dead window could keep, and probing every adopted window (sheets,
    /// palettes, popovers, every birth) made hotkey latency grow with the
    /// number of open windows in the system instead of the layout. The
    /// prune timer's `allRecords` sweep still reclaims dead untiled
    /// records, where their only cost is memory.
    ///
    /// `on` scopes the sweep to the canvases the action resolves (plus
    /// any undo destinations); nil is the timer's whole-table sweep.
    func pruneDeadWindows(
        allRecords: Bool = false, on keys: [TilingSpaceKey]? = nil
    ) {
        pruneVanishedCanvases()
        let probeKeys = keys ?? Array(directory.allCanvases.keys)
        let deadline = uptime() + Self.pruneProbeBudget
        var budgetSpent = false
        var dead: [(key: TilingSpaceKey, id: WindowID, handle: WindowHandle)] = []
        var probed: Set<WindowID> = []
        search: for key in probeKeys {
            guard let canvas = directory.storedCanvas(for: key) else { continue }
            let candidates: [WindowID] =
                allRecords ? Array(canvas.records.keys) : canvas.state.tiledWindows
            for id in candidates {
                guard uptime() < deadline else {
                    budgetSpent = true
                    break search
                }
                guard let record = canvas.records[id] else { continue }
                probed.insert(id)
                guard gateway.liveness(of: record.handle) == .dead
                else { continue }
                dead.append((key, id, record.handle))
            }
        }
        if budgetSpent {
            dbg("prune: AX probe budget spent; remaining records wait for the next tick")
        }
        let timestamp = now()
        let awake = uptime()
        var confirmed: [TilingSpaceKey: [(id: WindowID, handle: WindowHandle)]] = [:]
        for entry in dead {
            let first = register.deathClock(entry.id, seenAt: awake)
            // A window the window server no longer lists is gone: that
            // absence outranks the confirmation clock, exactly as it does
            // for the destroy report (see `windowDestroyed`). Anything
            // less conclusive waits out the interval.
            guard
                awake - first >= deathConfirmation
                    || gateway.windowServerListing(of: entry.handle) == false
            else {
                dbg(
                    "prune win\(entry.id): dead handle sighted at \(timestamp), "
                        + "awaiting confirmation")
                continue
            }
            register.clearDeath(entry.id)
            dbg("prune win\(entry.id): dead handle confirmed, releasing slot")
            // The window is gone: any pre-tile restore parked for it on a
            // hidden canvas can never land, and attempting it on the swipe
            // back would name a ghost in the restore-failure notice.
            discardDeferredRestores(for: entry.handle)
            // Hand the element back to the adapter before the record
            // (the only holder of the handle) goes away.
            gateway.release(entry.handle)
            confirmed[entry.key, default: []].append((entry.id, entry.handle))
        }
        for (key, entries) in confirmed {
            let outcome = directory.withCanvas(key) {
                $0.releaseAll(
                    entries.map { $0.id },
                    context: placementContext(for: key))
            }
            apply(outcome, on: key)
        }
        // A recovered probe or a vanished record clears the pending
        // death: a window this sweep actually probed keeps its clock only
        // if it still read dead. A window the budget or the canvas scope
        // left unprobed keeps its clock untouched; clearing it here would
        // restart the confirmation window for a death another action
        // already observed.
        register.retainDeaths(probed: probed, dead: Set(dead.map(\.id)))
    }

    /// Retires canvases whose Mission Control Space was deleted. The window
    /// server moves those windows to a neighbouring Space, so the old
    /// canvas can never become visible: a slot request there would defer
    /// forever, and the window would be unable to tile again.
    private func pruneVanishedCanvases() {
        let known = gateway.existingSpaceIDs
        guard !known.isEmpty else { return }
        for key in directory.vanishedCanvases(known: known) {
            let canvas = directory.storedCanvas(for: key)
            for id in canvas?.records.keys ?? [:].keys {
                // The window is alive (only its Space vanished): forget the
                // ownership, but keep the handle binding so the next focus
                // re-adopts it instead of re-resolving from scratch. The
                // tracker's echo, drag, and pending-reassert entries go with
                // the record: the retired canvas will never reassert them.
                register.forget(id)
                tracker.forget(id)
            }
            directory.dropCanvas(key)
            dbg("prune canvas \(key): its Space no longer exists")
        }
    }

    private func raiseOccupants(on space: TilingSpaceKey) {
        // Raising an off-Space window can pull it to the visible Space;
        // z-order is a nicety, so a hidden canvas waits for its swipe.
        guard directory.isVisible(space) else { return }
        // Expanded windows are non-evicted too: they cover the layout
        // while holding their slots, and the evictee sits below them.
        for (_, id) in spaceState(for: space).occupants
            .sorted(by: { $0.key.rawValue < $1.key.rawValue })
        {
            guard let handle = directory.storedCanvas(for: space)?.handle(of: id) else {
                continue
            }
            gateway.raise(handle)
        }
    }

    // MARK: Bulk operations

    /// Dissolves the focused canvas's arrangement. Returns the one receipt
    /// the menu and hotkey paths present: performed only when windows were
    /// actually restored without a refusal.
    @discardableResult
    func untileAll() -> ActionReceipt {
        // Untile-all dissolves only the focused canvas: other displays
        // and Spaces keep their arrangements.
        let space = directory.focusedKey()
        pruneDeadWindows(on: [space])
        return untileAll(in: space)
    }

    /// Dissolves one tiling canvas, leaving every other canvas alone.
    /// The undo chapter tags each window with its canvas so the recovery
    /// retiles per display and per Space.
    @discardableResult
    private func untileAll(in space: TilingSpaceKey) -> ActionReceipt {
        // The public caller pruned; a second sweep here probed every tiled
        // record twice per action.
        let hadWindows =
            directory.storedCanvas(for: space)?.state.tiledWindows.isEmpty == false
        let outcome = directory.withCanvas(space) {
            $0.untileAll(context: placementContext(for: space))
        }
        apply(outcome, on: space)
        onChange?()
        let error = directory.storedCanvas(for: space)?.error
        let performed = hadWindows && error == nil
        return receipt(
            canvas: space, performed: performed,
            failure: error, success: MenuText.untileAllAnnouncement(),
            noOp: MenuText.nothingToUntileAnnouncement())
    }

    /// Resets the focused canvas's splitters, or restores the parked
    /// backup when one exists. One action for both surfaces: the menu row
    /// and the reset hotkey must agree, and a reset must never overwrite
    /// a parked restore (the menu already branches this way; the hotkey
    /// did not). The receipt names which outcome happened.
    @discardableResult
    func resetOrRestoreSplitters() -> ActionReceipt {
        // Every other action prunes first: a window whose destroy report
        // has not arrived yet would otherwise be written by the reassert,
        // and the receipt would blame its app for a refusal about a window
        // that no longer exists. The action only reasserts the focused
        // canvas, so only that canvas's tiled records need the probe.
        let space = directory.focusedKey()
        pruneDeadWindows(on: [space])
        let canvas = directory.storedCanvas(for: space)
        let restored = canvas?.hasSplitterBackup == true
        // A default grid with no tiled windows has nothing to reset and
        // nothing to park. The hotkey used to claim success here and leave
        // a pointless backup behind, which also made the menu grow a
        // "Restore Previous Splitters" row out of nowhere.
        let hasTiledWindows = canvas?.state.tiledWindows.isEmpty == false
        let hasCustomGrid = canvas.map { $0.grid != GridLayout() } ?? false
        if !restored, !hasTiledWindows, !hasCustomGrid {
            return receipt(
                canvas: space, performed: false,
                failure: nil, success: MenuText.splittersResetAnnouncement(),
                noOp: MenuText.splittersNothingToDoAnnouncement())
        }
        let outcome = directory.withCanvas(space) { canvas in
            if restored {
                return canvas.restoreSplitters(context: placementContext(for: space))
            }
            canvas.visibleFrame = directory.visibleFrame(for: space)
            return canvas.resetSplitters(context: placementContext(for: space))
        }
        // The outcome owns the coordinator's effects (restored windows sit
        // below, observations, verification), exactly as on every other
        // action: discarding it left this the one path that could not apply
        // what its canvas returned.
        apply(outcome, on: space)
        onChange?()
        let error = directory.storedCanvas(for: space)?.error
        return receipt(
            canvas: space, performed: error == nil, failure: error,
            success: restored
                ? MenuText.splittersRestoredAnnouncement()
                : MenuText.splittersResetAnnouncement(),
            noOp: MenuText.splittersNothingToDoAnnouncement())
    }


    /// What the focused window's expand toggle does right now: drives the
    /// menu row's stateful title.
    var focusedExpandState: ExpandToggleState {
        guard let handle = gateway.focusedWindow(),
            let id = register.liveID(for: handle),
            let key = directory.owner(of: id)
        else { return .expands }
        return directory.storedCanvas(for: key)?.expandToggleState(of: id) ?? .expands
    }

    /// The same answer scoped to one canvas: a menu describing a canvas
    /// reports the toggle only when the focused window lives there, never
    /// another canvas's expansion borrowed into this one's rows.
    func focusedExpandState(on space: TilingSpaceKey) -> ExpandToggleState {
        guard let handle = gateway.focusedWindow(),
            let id = register.liveID(for: handle),
            directory.owner(of: id) == space,
            let canvas = directory.storedCanvas(for: space)
        else { return .expands }
        return canvas.expandToggleState(of: id)
    }

    /// Undoes the freshest destructive tiling action: a layout switch, an
    /// ordinary eviction, or a swap. All share one recovery path: the
    /// displaced windows return to their slots, the requester to its
    /// pre-tile frame (a swap's requester entry re-tiles it into its
    /// vacated tile, swapping back). Consumes the entry it restores, so
    /// repeated ⌃⌥⇧⌘Z walks back through history up to `undoDepth`: the
    /// stack, not amnesia, bounds the past.
    ///
    /// This Bool seam exists for tests and callers that only need the
    /// verdict; the menu and hotkey paths present `undoAction()`'s receipt.
    @discardableResult
    func undoLastDisplacement() -> Bool {
        undoReceipt(in: directory.focusedKey()).performed
    }

    /// The menu and hotkey Undo path: one receipt carrying whether the
    /// chapter restored, its canvas and notice, and exactly one sentence.
    @discardableResult
    func undoAction() -> ActionReceipt {
        undoReceipt(in: directory.focusedKey())
    }

    @discardableResult
    private func undoReceipt(in space: TilingSpaceKey) -> ActionReceipt {
        guard let chapter = directory.withCanvas(space, { $0.undoStack.popLast() }) else {
            // Expired or empty: the one announcement is the answer.
            return receipt(
                canvas: space, performed: false,
                failure: nil, success: MenuText.undoAnnouncement(),
                noOp: MenuText.nothingToUndoAnnouncement())
        }
        let restoration = restoreChapter(chapter, on: space)
        let error = directory.storedCanvas(for: space)?.error
        // A layout-only recovery restored no windows: name the layout
        // instead of claiming displaced windows came back.
        let success: String
        if restoration.restored == 0, let layout = restoration.layoutRestored {
            success = MenuText.undoLayoutAnnouncement(layout: layout)
        } else {
            success = MenuText.undoAnnouncement()
        }
        return receipt(
            canvas: space, performed: restoration.performed,
            failure: error, success: success,
            noOp: MenuText.nothingToUndoAnnouncement())
    }

    /// What one chapter restoration restored: the window count and the
    /// layout it put back, so the undo receipt can tell a windows-returned
    /// recovery from a layout-only one whose windows all closed first.
    private struct ChapterRestoration {
        let restored: Int
        let layoutRestored: LayoutKind?
        /// Whether the chapter restored everything it owed.
        let performed: Bool
    }

    /// Chapter restoration, owned here because the controller routes the
    /// cross-canvas effects. The directory holds the canvas table; the
    /// canvas supplies the primitives: `TilingSpace.restore` returns a
    /// window and `restoreEvictees` re-places a group. This one named
    /// behaviour owns the cross-canvas rules — layout reconciliation, the
    /// per-canvas grouping, the requester's barrier, and the notice/error
    /// precedence that lets a partial failure surface ahead of the success
    /// sentence. Returns what the chapter restored, so the receipt can
    /// announce a layout-only recovery honestly.
    ///
    /// A chapter's layout comes from its entries, not a stored field. When
    /// the destination canvas now shows another layout (the user switched,
    /// or re-tiled in it after the chapter was pushed), every current
    /// occupant is first restored to its pre-tile frame and forgotten —
    /// chapter members included — and the canvas adopts the chapter's
    /// layout. Only then do the entries land, so undo can never leave two
    /// layouts on one canvas or trap on a cross-layout commit.
    @discardableResult
    private func restoreChapter(
        _ chapter: TilingSpace.UndoChapter, on space: TilingSpaceKey
    ) -> ChapterRestoration {
        // The undo touches this canvas plus every canvas an entry names:
        // probe just those, not the whole table.
        var destinations: Set<TilingSpaceKey> = [space]
        for entry in chapter.snapshot {
            if let tagged = entry.space { destinations.insert(tagged) }
        }
        pruneDeadWindows(on: Array(destinations))
        directory.withCanvas(space) { $0.error = nil; $0.notice = nil }
        var failures: [String] = []
        var failedWindows: Set<WindowHandle> = []
        // Restore writes that landed still owe their late check; the
        // window has left the canvas, so the check narrates a silent
        // ignore instead of rolling anything back.
        var restoreChecks: [(verification: TilingSpace.RestoreVerification, space: TilingSpaceKey)] = []
        // One window can be refused on both its pre-tile restore and its
        // chapter entry; the handle is stable across the id reissue, so
        // the undo story names that window once, not twice.
        func recordFailure(_ handle: WindowHandle, name: String) {
            guard failedWindows.insert(handle).inserted else { return }
            failures.append(name)
        }
        var restored = 0
        var layoutRestored: LayoutKind?

        var orderedSnapshot = chapter.snapshot
        let requesterHandle = chapter.requester.flatMap { handle(of: $0) }
        if let requesterHandle,
            let index = orderedSnapshot.firstIndex(where: { $0.handle == requesterHandle })
        {
            orderedSnapshot.insert(orderedSnapshot.remove(at: index), at: 0)
        }
        // Group the chapter by destination canvas: each window returns to
        // the canvas it left (legacy untagged entries restore into the
        // undone canvas). Grouping is the first decision because the
        // canvas's layout must match the entries before anything lands.
        var order: [TilingSpaceKey] = []
        var bySpace: [TilingSpaceKey: [EvictedWindow]] = [:]
        for evicted in orderedSnapshot {
            let destination = evicted.space ?? space
            if bySpace[destination] == nil { order.append(destination) }
            bySpace[destination, default: []].append(evicted)
        }
        // Reconcile each destination's layout: a canvas showing the other
        // layout is emptied (its occupants restored to their pre-tile
        // frames, chapter members included) and adopts the chapter's.
        // Refusals are recorded, not hidden; the entry itself is not
        // restored here, so the ordinary group pass below still runs.
        for destination in order {
            guard let group = bySpace[destination],
                let groupLayout = group.first?.slot.layout
            else { continue }
            let current = canvas(for: destination).state.layout
            guard current != groupLayout else { continue }
            let occupants = (directory.storedCanvas(for: destination)?.state.occupants ?? [:])
                .sorted { $0.key.rawValue < $1.key.rawValue }
            for (_, id) in occupants {
                let occupantHandle = handle(of: id)
                let name = appName(for: id) ?? "A window"
                let refused = directory.withCanvas(destination) { canvas -> Bool in
                    let landed = canvas.restore(
                        window: id, context: placementContext(for: destination))
                    if let check = landed.verification {
                        restoreChecks.append((check, destination))
                    }
                    return !landed.landed
                }
                if refused, let occupantHandle {
                    recordFailure(occupantHandle, name: name)
                }
                register.forget(id)
            }
            directory.withCanvas(destination) { $0.adoptLayout(groupLayout) }
            layoutRestored = groupLayout
        }
        // Restore the requester first, in the canvas owning its record:
        // its pre-tile frame wherever it sits — frames, not spaces, decide
        // that. (Reconciliation may already have untiled it; the restore
        // is a no-op then.) Doing this before step-aside admission means a
        // fresh requester is restored by the requester path, not untiled
        // as a blocker, so its refusal is narrated rather than absorbed.
        var retainedRequester: (space: TilingSpaceKey, slot: Slot)?
        let requesterPairedHandle = chapter.requester.flatMap { handle(of: $0) }
        if let requester = chapter.requester {
            let requesterSpace = directory.owner(of: requester) ?? space
            let handle = requesterPairedHandle
            let name = appName(for: requester) ?? "A window"
            let hasChapterEntry = handle.map { handle in
                chapter.snapshot.contains { $0.handle == handle }
            } ?? false
            // A live requester that refuses to leave keeps the slot it
            // visibly holds (mirroring a refused move). A confirmed-dead
            // one is forgotten: it has no state left to own.
            let isDead = handle.map { gateway.liveness(of: $0) == .dead } ?? false
            let refused = directory.withCanvas(requesterSpace) { canvas -> Bool in
                let landed = canvas.restore(
                    window: requester, context: placementContext(for: requesterSpace),
                    keepingOccupancyOnRefusal: !isDead)
                if let check = landed.verification {
                    restoreChecks.append((check, requesterSpace))
                }
                return !landed.landed
            }
            if refused, let handle { recordFailure(handle, name: name) }
            // A retained requester owns its slot again; every other
            // outcome released the record. Without a chapter entry this
            // slot is a final barrier for the evictees below. With one,
            // the entry is re-placed first and decides the barrier.
            if directory.owner(of: requester) == nil {
                register.forget(requester)
            } else if !hasChapterEntry {
                retainedRequester = directory.owner(of: requester).flatMap { key in
                    spaceState(for: key).slot(of: requester).map { (space: key, slot: $0) }
                }
            }
        }
        // Step-aside admission: every remaining occupant the restoration
        // would land on (overlapping cells) or contradict (the other
        // layout) is untiled to its pre-tile frame first. After layout
        // reconciliation the contradiction case can only come from a
        // destination that kept its layout, exactly as before. The
        // requester is already handled above and stays exempt.
        let handled: Set<WindowID> = chapter.requester.map { [$0] } ?? []
        for blocker in blockers(of: chapter, on: space, excluding: handled).sorted() {
            let handle = handle(of: blocker)
            let name = appName(for: blocker) ?? "A window"
            if untile(window: blocker, reflowing: false), let handle {
                recordFailure(handle, name: name)
            }
        }
        // Restore each group's evictees; the requester's entry goes first
        // so a refused move back becomes the barrier the rest respect.
        for destination in order {
            guard let group = bySpace[destination] else { continue }
            let retainedSlots: [Slot]
            if let retainedRequester, retainedRequester.space == destination {
                retainedSlots = [retainedRequester.slot]
            } else {
                retainedSlots = []
            }
            let result = directory.withCanvas(destination) {
                $0.restoreEvictees(
                    group, retained: retainedSlots,
                    context: placementContext(for: destination))
            }
            for window in result.restored {
                observe(window: window)
            }
            restored += result.restored.count
            // Restored windows sit below the arrangement they left, the
            // same rule the forward path applies through `outcome.raise`.
            if !result.restored.isEmpty {
                raiseOccupants(on: destination)
            }
            for failure in result.failures {
                recordFailure(failure.handle, name: failure.name)
            }
            // A restore the canvas refused left no record: forget the
            // id (and death clock) for every window it released, not
            // just the requester's.
            for window in result.forget {
                register.forget(window)
            }
            scheduleVerification(of: result.verify, on: destination)
        }
        for check in restoreChecks {
            scheduleRestoreVerification(check.verification, on: check.space)
        }
        // The chapter's story, told once here: any refused frame surfaces
        // ahead of the success sentence, so a partial failure can never
        // hide behind "N windows restored". A layout restore counts as
        // performed even when zero windows came back, and the notice names
        // the layout that returned.
        if !failures.isEmpty {
            directory.withCanvas(space) {
                $0.error = MenuText.restoreFailureMessage(failures)
            }
        } else if restored > 0 || layoutRestored != nil {
            directory.withCanvas(space) {
                $0.notice = MenuText.undoDisplacementNotice(
                    restored: restored, layoutRestored: layoutRestored)
            }
        } else {
            // Nothing restored and nothing refused (a chapter whose
            // windows all died): report the standard failure. The entry
            // is consumed either way.
            directory.withCanvas(space) { $0.error = MenuText.restoreDisplacedWindowsFailure }
        }
        onChange?()
        // A refused frame means the chapter did not fully restore: report
        // not-performed so a caller cannot speak a success sentence over
        // the canvas's refusal.
        let performed = (restored > 0 || layoutRestored != nil) && failures.isEmpty
        return ChapterRestoration(
            restored: restored, layoutRestored: layoutRestored,
            performed: performed)
    }

    /// The current occupants that must step aside before `chapter`
    /// returns: those whose cells a restored window would land on, or
    /// whose layout the chapter contradicts. Chapter members are exempt —
    /// each has an entry of its own that re-places it, and their
    /// destinations are pre-event slots, therefore disjoint, so no member
    /// can block another — and so is the window being restored.
    private func blockers(
        of chapter: TilingSpace.UndoChapter, on space: TilingSpaceKey,
        excluding handled: Set<WindowID>
    ) -> Set<WindowID> {
        let chapterHandles = Set(chapter.snapshot.map(\.handle))
        var blockers: Set<WindowID> = []
        for evicted in chapter.snapshot {
            let destination = evicted.space ?? space
            for (slot, current) in spaceState(for: destination).occupants
            where slot.overlaps(evicted.slot) || slot.layout != evicted.slot.layout {
                guard let handle = directory.storedCanvas(for: destination)?.handle(of: current),
                      handle != evicted.handle,
                      !chapterHandles.contains(handle),
                      !handled.contains(current)
                else { continue }
                blockers.insert(current)
            }
        }
        return blockers
    }

    // MARK: Live resize (observe & decide)

    /// The user pressed the mouse button at `point` (AppKit global
    /// coordinates, like every frame the tracker compares against):
    /// records the hand evidence a single far drag needs, so it can
    /// untile at mouse-up while a programmatic jump cannot. Wired from
    /// the production mouse-down monitor, which converts the event's
    /// Quartz location first; tests call it directly.
    func mousePressed(at point: CGPoint) {
        tracker.mousePressed(at: point)
    }

    /// The user moved the mouse with the button down. Refreshes the
    /// freshness of the press evidence so a slow-starting drag stays
    /// eligible; the press point itself remains the containment witness.
    /// Wired from the production drag monitor; tests call it directly.
    func mouseDragged() {
        tracker.mouseDragged()
    }

    /// The user released the mouse button: the tracker names each pending
    /// edge drag as a resize decision, which the coordinator routes to the
    /// canvas's reassert, and decides each in-flight title-bar drag's drop.
    /// Wired from the production mouse-up monitor; tests call it directly.
    func mouseLifted() {
        tracker.mouseLifted()
    }

    /// Routes one drag-end decision to the owning canvas. The tracker
    /// decided; the coordinator performs the one effect the pure core
    /// cannot — reading the dragged window's achieved frame — and hands
    /// it to the canvas's resize reassert. A snapback reasserts the same
    /// canvas under its existing splitters; an untile is the unchanged
    /// drag-out path; a self-resize re-holds the one window on its slot
    /// rect, with no canvas-wide pass at all.
    private func handleDragEnd(_ decision: DragTracker.DragDecision) {
        switch decision {
        case .resize(let id):
            guard let handle = handle(of: id) else { return }
            let achieved = Self.readableFrame(gateway.frame(of: handle))
            // A fullscreen achieved frame on a plain tiled window is the
            // presentation mid-flight (a pending reassert armed before
            // the transition): reconciling splitters from it would
            // corrupt the canvas, and mapping tile rects would yank the
            // presentation back to its tile. Drop it; the window keeps
            // its slot. Expanded windows are exempt: covering the screen
            // is their own state, and their reassert already reconciles
            // nothing from them.
            if let achieved, isPresentation(achieved, id: id) {
                dbg("dragend win\(id): fullscreen achieved; dropping resize")
                return
            }
            // An unreadable achieved frame (the lid-close transient) is
            // not a reason to drop the release: keep the stored splitters
            // and still map every rect, so neighbours never go stale.
            let source: TilingSpace.ReassertSource =
                features.edgeResizeEnabled()
                ? .resize(dragged: id, achieved: achieved)
                : .grid
            reassert(id, source: source)
        case .snapback(let id):
            if isPresentationLiveFrame(of: id) {
                dbg("dragend win\(id): fullscreen; dropping snapback")
                return
            }
            reassert(id, source: .grid)
        case .untile(let id):
            if isPresentationLiveFrame(of: id) {
                dbg("dragend win\(id): fullscreen; dropping untile")
                return
            }
            untileFromDrag(id)
        case .selfResize(let id):
            // The app changed its own window's frame: the slot still owns
            // it. A presentation owns its frame instead, and a window that
            // has been untiled in the meantime owes no slot.
            if isPresentationLiveFrame(of: id) {
                dbg("selfresize win\(id): fullscreen; dropping repair")
                return
            }
            holdOccupant(id)
        }
    }

    /// Puts one tiled window back on its slot rect after its app resized
    /// it on its own. One occupant's write, not a reassert: nobody dragged
    /// an edge, so no splitter is reconciled and no neighbour is
    /// re-derived from a frame the app chose, and the canvas narrates a
    /// refusal through its own one sentence rather than a receipt.
    private func holdOccupant(_ id: WindowID) {
        guard let key = directory.owner(of: id) else { return }
        dbg("selfresize win\(id): re-holding its slot on \(key)")
        let outcome = directory.withCanvas(key) {
            $0.holdOccupant(id, context: placementContext(for: key))
        }
        apply(outcome, on: key)
        onChange?()
    }

    /// A live frame that can be used as geometry. `.zero` is the pure
    /// core's "no frame recorded" sentinel, and a non-finite or empty AX
    /// answer is the same can't-judge: feeding either into the splitter
    /// math clamps every edge to the minimum and corrupts the stored grid.
    private static func readableFrame(_ frame: CGRect?) -> CGRect? {
        guard let frame, frame != .zero,
            frame.minX.isFinite, frame.minY.isFinite,
            frame.width.isFinite, frame.height.isFinite,
            frame.width > 0, frame.height > 0
        else { return nil }
        return frame
    }

    /// Whether `frame` covers any attached display's full frame: a native
    /// fullscreen presentation, never a settled drag position.
    private func isFullscreen(_ frame: CGRect) -> Bool {
        screens().contains { DragTracker.isFullscreenFrame(frame, on: $0.frame) }
    }

    /// Whether `frame` is a fullscreen presentation for `id`: the window
    /// still holds a plain (never expanded) tile and its live frame
    /// covers the display. Expanded windows cover the screen by design;
    /// only a presentation suspends drag-end writes.
    private func isPresentation(_ frame: CGRect, id: WindowID) -> Bool {
        guard let key = directory.owner(of: id),
            let canvas = directory.storedCanvas(for: key),
            !canvas.isExpanded(id)
        else { return false }
        return isFullscreen(frame)
    }

    /// Whether the window's live frame is currently a fullscreen
    /// presentation. A drag-end decision for such a window is dropped:
    /// the presentation owns the frame until it exits, and the window
    /// keeps its slot throughout.
    private func isPresentationLiveFrame(of id: WindowID) -> Bool {
        guard let handle = handle(of: id), let frame = gateway.frame(of: handle) else {
            return false
        }
        return isPresentation(frame, id: id)
    }

    /// Reasserts the canvas owning `id` for the given source, then applies
    /// the outcome and refreshes the menu. One spelling for the drag's
    /// resize and snapback reasserts, which differ only in the source.
    private func reassert(_ id: WindowID, source: TilingSpace.ReassertSource) {
        guard let key = directory.owner(of: id) else { return }
        let outcome = directory.withCanvas(key) {
            $0.reassert(source, context: placementContext(for: key))
        }
        apply(outcome, on: key)
        onChange?()
    }

    /// Production mouse-down registrar: global monitors deliver clicks
    /// that go to other apps — where window-edge drags live — and the
    /// local monitor covers clicks this process receives. The tracker
    /// uses the press point only to tell a hand drag from a programmatic
    /// move, and it compares that point against AppKit frames: convert
    /// the event's Quartz top-left location before handing it over.
    static func observeLeftMouseDown(_ fire: @escaping (CGPoint) -> Void) {
        observeLeftMouse(
            .leftMouseDown,
            mouseDownHandler(
                primaryTop: { NSScreen.screens.first?.frame.maxY }, fire))
    }

    /// The press monitor's handler, split out so the conversion is
    /// pinned without installing a real event monitor.
    static func mouseDownHandler(
        primaryTop: @escaping () -> CGFloat?,
        _ fire: @escaping (CGPoint) -> Void
    ) -> (CGPoint?) -> Void {
        { point in
            guard let point, let primaryTop = primaryTop() else { return }
            fire(appKitPoint(fromQuartz: point, primaryTop: primaryTop))
        }
    }

    /// Quartz global event coordinates count y down from the main
    /// display's top; the tracker's frames are AppKit global coordinates,
    /// which count y up from its bottom. Pure, so the conversion is
    /// pinned without installing an event monitor.
    static func appKitPoint(fromQuartz point: CGPoint, primaryTop: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryTop - point.y)
    }

    /// Production mouse-drag registrar. A drag event refreshes the hand
    /// evidence while the button moves, so a press held still before the
    /// drag does not go stale.
    static func observeLeftMouseDragged(_ fire: @escaping () -> Void) {
        observeLeftMouse(.leftMouseDragged) { _ in fire() }
    }

    /// Production mouse-up registrar: the same two monitors as the press,
    /// because a release outside this process is exactly where a window
    /// drag ends. Both forward the event untouched; the handler itself
    /// filters (no pending resize is a no-op). Needs the same
    /// accessibility permission as AX.
    static func observeLeftMouseUp(_ fire: @escaping () -> Void) {
        observeLeftMouse(.leftMouseUp) { _ in fire() }
    }

    /// One registration shape for every left-mouse edge: the global
    /// monitor sees events delivered to other apps, the local one sees
    /// events this process receives. The point is the raw CG event
    /// location in Quartz top-left global coordinates; nil when the
    /// event has no CGEvent, which simply withholds hand evidence rather
    /// than guessing a point. Only the press registrar consumes it, and
    /// it converts into the AppKit space the tracker compares against.
    private static func observeLeftMouse(
        _ mask: NSEvent.EventTypeMask, _ fire: @escaping (CGPoint?) -> Void
    ) {
        NSEvent.addGlobalMonitorForEvents(matching: mask) { event in
            fire(event.cgEvent?.location)
        }
        NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            fire(event.cgEvent?.location)
            return event
        }
    }

    /// Production cursor-move registrar: the same global + local pair
    /// as the left-mouse edges. The dragged variants are load-bearing:
    /// a held button suppresses mouseMoved, so without them the glyph
    /// would freeze mid-drag — precisely when windows cross displays.
    /// Needs the same accessibility permission as AX; pre-trust the
    /// monitors deliver nothing, and the presenter's seed still works
    /// because `NSEvent.mouseLocation` needs no trust. The location is
    /// already in AppKit screen coordinates — the same space the
    /// screen frames use — so no conversion applies.
    static func observeCursorMove(_ fire: @escaping (CGPoint) -> Void) {
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        ]
        NSEvent.addGlobalMonitorForEvents(matching: mask) { _ in fire(NSEvent.mouseLocation) }
        NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            fire(NSEvent.mouseLocation)
            return event
        }
    }

    /// Registers the gateway's change handler and feeds callbacks to the
    /// tracker. Element identity and dedupe live behind the seam; echo,
    /// edges, splitters, and coalescing live in the tracker. The
    /// destruction handler releases the slot as soon as the OS says the
    /// element is gone and the window server no longer lists the window,
    /// instead of waiting out the prune tick and its confirmation window.
    private func observe(window id: WindowID) {
        guard let handle = handle(of: id) else { return }
        gateway.observe(
            handle,
            onChange: { [weak self] in
                guard let self else { return }
                guard let currentID = self.register.liveID(for: handle) else { return }
                guard let frame = self.gateway.frame(of: handle) else { return }
                self.tracker.handleChange(id: currentID, frame: frame)
            },
            onDestroyed: { [weak self] in
                self?.windowDestroyed(handle)
            })
    }

    /// The OS reported this window's element destroyed. That is not a
    /// probe failure — the element is gone — but element identity can
    /// churn while the window lives (display teardowns break it), so the
    /// report is never the whole standard: the window server's own list
    /// has to agree the window is gone before the slot frees on the spot
    /// (a close removes it there; a teardown only moves it), and a
    /// `.dead` verdict the server cannot corroborate waits out the
    /// confirmation window. A live verdict leaves the ordinary prune
    /// cadence in charge. Called on the main thread by both adapters.
    private func windowDestroyed(_ handle: WindowHandle) {
        guard let id = register.liveID(for: handle) else {
            // Untiled and evicted windows keep their adapter binding so a
            // later undo/re-tile can reuse the handle. Once the element is
            // destroyed, that binding is only a leak — but a display
            // teardown can report the same element churn for a live,
            // untiled window. Release only when the window server also
            // says the window is gone; keep it on a teardown (`true`) or
            // an unknown identity (nil).
            if gateway.windowServerListing(of: handle) == false {
                dbg("destroyed untracked handle: window server confirms the close; releasing")
                gateway.release(handle)
            }
            return
        }
        guard gateway.liveness(of: handle) == .dead else {
            dbg("destroyed win\(id): still live by the death standard; prune cadence decides")
            return
        }
        // The window server's own list settles this without a wait. A
        // display teardown churns a live window's element and rescales its
        // frame, which reads exactly like an absence in Accessibility, but
        // the teardown only moves the window: the server still lists it. A
        // close removes it from that list at once, so a window the server
        // no longer lists is really gone and its slot frees on the spot
        // instead of waiting out the confirmation below.
        if gateway.windowServerListing(of: handle) == false {
            dbg("destroyed win\(id): window server confirms the close; releasing slot now")
            releaseDead(id: id, handle: handle)
            return
        }
        // What is left is a dead reading only Accessibility agrees with.
        // One dead reading is not the death standard the prune path holds
        // itself to. The report still accelerates the check — it starts
        // the clock instead of waiting for the next prune — and the
        // release waits a confirmation window at least as long as
        // `deathConfirmation` before it trusts the reading. The scheduler's
        // delay is what buys the second observation: an interval shorter
        // than the confirmation window would re-read the same instant.
        //
        // Before paying that window, though: the close's removal from the
        // server list can trail the destroyed report by a beat (live
        // traces show Terminal and TextEdit windows still listed on the
        // first ask, gone on a later one), which would read like a report
        // the server does not corroborate. Re-ask the cheap non-AX oracle
        // for a short bounded window first; see `pollServerListing`.
        let first = register.deathClock(id, seenAt: uptime())
        guard uptime() - first >= deathConfirmation else {
            dbg("destroyed win\(id): dead handle sighted, awaiting confirmation")
            pollServerListing(
                id: id, handle: handle, remaining: Self.serverListingPollAttempts)
            return
        }
        releaseDead(id: id, handle: handle)
    }

    /// The destroy path's window-server re-checks. The first listing read
    /// can still name a closing window (the removal trails the AX
    /// destroyed report), and reading that as "not corroborated" paid the
    /// full confirmation window on an ordinary close. So re-ask the list
    /// — a non-AX, one-read oracle — every `serverListingPollInterval`
    /// until `serverListingPollAttempts` asks are spent. Absence releases
    /// the slot on the spot. A window the server keeps naming (a display
    /// teardown lists its live windows the whole time) hands back to the
    /// confirmation window the caller armed by starting the death clock:
    /// the confirmation release waits out `deathConfirmation` as before,
    /// and the death-clock sighting the caller recorded keeps the poll
    /// window from counting as confirmation time. Nothing here releases
    /// on "still listed" — only on absence, the same standard the first
    /// read and the prune sweep hold. A window released meanwhile (the
    /// prune cadence beat the polls) makes the registry drop the id, and
    /// the next ask no-ops.
    private func pollServerListing(
        id: WindowID, handle: WindowHandle, remaining: Int
    ) {
        guard register.liveID(for: handle) != nil else { return }
        if gateway.windowServerListing(of: handle) == false {
            dbg(
                "destroyed win\(id): window server confirms the close (re-check); "
                    + "releasing slot now")
            releaseDead(id: id, handle: handle)
            return
        }
        guard remaining > 1 else {
            dbg("destroyed win\(id): server keeps listing the window; confirmation window decides")
            _ = scheduleVerify { [weak self] in
                self?.confirmDestroyed(handle)
            }
            return
        }
        _ = scheduleServerPoll(Self.serverListingPollInterval) { [weak self] in
            self?.pollServerListing(id: id, handle: handle, remaining: remaining - 1)
        }
    }

    /// The re-check cadence: `serverListingPollInterval` between asks,
    /// `serverListingPollAttempts` asks total, so the poll window is
    /// ~0.5s. The interval is the close's perceptible cost — the release
    /// lands on the first ask that reads the absence, and live traces
    /// show the list dropping the window within one or two asks — while
    /// the read itself costs a millisecond or two, so a tight cadence is
    /// nearly free. The window stays long enough to outlast the removal's
    /// trail, and short enough that a teardown case still reaches its
    /// confirmation release well inside the confirmation window.
    static let serverListingPollInterval: TimeInterval = 0.05
    static let serverListingPollAttempts = 10

    /// The destroy report's confirmation: probe again once the death
    /// window has run and release only if the death standard still agrees.
    /// A live answer clears the clock and hands the window back to the
    /// ordinary cadence, exactly as the prune path does on a recovered
    /// probe.
    private func confirmDestroyed(_ handle: WindowHandle) {
        guard let id = register.liveID(for: handle) else { return }
        guard gateway.liveness(of: handle) == .dead else {
            register.clearDeath(id)
            dbg("destroyed win\(id): live on confirmation; slot kept")
            return
        }
        releaseDead(id: id, handle: handle)
    }

    /// An app terminated. Its handles' bindings are already dropped by
    /// the adapter; whatever records remain name windows that cannot
    /// exist, so each slot frees on the spot. The pid itself is enough to
    /// prove death — `liveness` already answers `.dead` for a gone
    /// process — so no window-server read, death clock, or confirmation
    /// applies here. Handles with no record (untiled births, released
    /// slots) fall through untouched.
    private func appTerminated(pid: pid_t, handles: [WindowHandle]) {
        var byCanvas: [TilingSpaceKey: [(id: WindowID, handle: WindowHandle)]] = [:]
        for handle in handles {
            guard let id = register.liveID(for: handle),
                let key = directory.owner(of: id)
            else { continue }
            byCanvas[key, default: []].append((id, handle))
        }
        for (key, entries) in byCanvas {
            for entry in entries {
                dbg("terminated pid \(pid) win\(entry.id): releasing slot now")
                discardDeferredRestores(for: entry.handle)
                gateway.release(entry.handle)
            }
            let outcome = directory.withCanvas(key) {
                $0.releaseAll(
                    entries.map { $0.id },
                    context: placementContext(for: key))
            }
            apply(outcome, on: key)
        }
        onChange?()
    }

    /// Releases one confirmed-dead window's slot and record. The caller
    /// owns the death standard: the prune's confirmation window or the
    /// destroy report's.
    private func releaseDead(id: WindowID, handle: WindowHandle) {
        register.clearDeath(id)
        let key = directory.owner(of: id) ?? directory.focusedKey()
        dbg("destroyed win\(id): dead handle confirmed, releasing slot now")
        // The window is gone: a pre-tile restore parked for it elsewhere
        // can never land.
        discardDeferredRestores(for: handle)
        gateway.release(handle)
        let outcome = directory.withCanvas(key) {
            $0.release(window: id, context: placementContext(for: key))
        }
        apply(outcome, on: key)
        onChange?()
    }

    /// The canvas a birth is recorded on: the display owning the window's
    /// frame, so the record lives on the display the window was actually
    /// opened on. Falls back to the cursor display's canvas only when no
    /// display owns the frame (an off-screen or degenerate one); the main
    /// screen is not a policy fallback here, so that cursor branch is
    /// reachable.
    private func birthKey(for frame: CGRect) -> TilingSpaceKey {
        directory.owningScreenInfo(for: frame).map { directory.key(for: $0.id) }
            ?? directory.cursorKey()
    }

    /// A window the OS just created: adopt it as an untiled managed
    /// window at the frame its app opened it at. Tiled never resizes a
    /// birth and never auto-tiles it, so the frame the app chose is the
    /// frame the user sees. The frame rides the creation delivery (`at:`)
    /// so the canvas and the record derive from the geometry the app
    /// chose without a second look at the window. The birth canvas is the
    /// window's own display's canvas.
    ///
    /// A caller that delivers no frame (a direct call, an adapter
    /// without one) reads it here; either way nil or zero geometry claims
    /// nothing, never a guess. A birth delivered while the button is down
    /// (tearing a tab off Firefox) is adopted where the app put it, so
    /// there is no write to fight the gesture, and a hidden-Space birth
    /// has no off-Space write to defer.
    func handleWindowCreated(_ handle: WindowHandle, at delivered: CGRect? = nil) {
        // A duplicate delivery: the first birth already won.
        guard register.liveID(for: handle) == nil else {
            dbg("birth: duplicate delivery, first birth already won")
            return
        }
        // Unreadable (or zero) geometry claims nothing: a dead delivery
        // lands here too, so the birth is never recorded on a guess.
        guard let live = delivered ?? gateway.frame(of: handle), live != .zero else {
            dbg("birth: unreadable or zero frame, no record")
            return
        }
        let key = birthKey(for: live)
        let id = register.claim(handle, on: key)
        directory.withCanvas(key) {
            $0.recordBirth(id, handle: handle, frame: live)
        }
        observe(window: id)
        dbg(
            "birth win\(id): pid handle=\(handle.id) app=\(gateway.appName(of: handle) ?? "?") live=\(live)")
        onChange?()
    }

    // MARK: Presentation

    struct TiledWindowInfo {
        let id: WindowID
        let slot: Slot
        let appName: String?
        /// Display the window tiles on (nil = single-space legacy).
        /// The menu groups rows per monitor when more than one is tiled.
        var screen: ScreenID? = nil
        /// Display name for the menu group header.
        var screenName: String? = nil
    }

    /// The display currently owning focus, resolved from the focused
    /// window's live frame (else its pre-tile frame, else main).
    var focusedScreen: ScreenID? { directory.focusedScreenID() }

    /// The focused tiling canvas (display plus Mission Control Space) —
    /// the one the menu's rows and every action resolve, captured once
    /// so a UI pass reads it consistently even if focus moves between
    /// the reads. The status glyph follows the cursor instead
    /// (`cursorTilingSpace`).
    var focusedTilingSpace: TilingSpaceKey { directory.focusedKey() }

    /// The tiling canvas the status glyph depicts: the display the
    /// cursor is on, captured once per presentation pass like
    /// `focusedTilingSpace`.
    var cursorTilingSpace: TilingSpaceKey { directory.cursorKey() }

    var tiledWindowsInfo: [TiledWindowInfo] {
        allTiledWindowsInfo()
    }

    /// Every visible canvas's refusal, in menu order. The manage list
    /// already aggregates every visible canvas's windows; errors travel
    /// the same route, so a reassert refusal on a background canvas —
    /// which returns no receipt of its own — reaches the menu
    /// instead of only the canvas it happened on.
    func visibleCanvasErrors() -> [(space: TilingSpaceKey, error: String)] {
        directory.visibleErrors()
    }

    /// The provider's display name for a canvas's display, or nil when the
    /// provider does not know that display (headless) or the key is
    /// display-less. The raw lookup shared by the menu header and the
    /// spoken display-name gate; `displayName(for:)` adds the
    /// single-vs-multi-display rule on top.
    private func screenName(for space: TilingSpaceKey) -> String? {
        screens().first(where: { $0.id == space.screen })?.name
    }

    /// The display name to speak for a canvas, or nil when naming it would
    /// distinguish nothing: with a single display attached the glyph's
    /// monitor is unambiguous and the VoiceOver line is left alone. With
    /// more than one display the name tells the user which monitor the
    /// glyph depicts, matching the menu headers.
    func displayName(for space: TilingSpaceKey) -> String? {
        guard screens().count > 1 else { return nil }
        return screenName(for: space)
    }

    /// Every tiled window on every currently shown canvas, grouped by
    /// display (manage list scope). Windows parked in Spaces that are
    /// hidden right now stay managed, but are absent from the menu: the
    /// menu describes what a hotkey acts on, and a hotkey acts on the
    /// visible canvas. A canvas whose Space id the server withheld is not
    /// a hidden Space, so it is listed even when a display action resolves
    /// its identified sibling; the menu dedupes the rows by window. With
    /// no displays (headless tests), falls back to every remembered canvas.
    func allTiledWindowsInfo() -> [TiledWindowInfo] {
        var rows: [TiledWindowInfo] = []
        for key in directory.visibleKeys() {
            let occupants = directory.storedCanvas(for: key)?.state.occupants ?? [:]
            for (slot, id) in occupants.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                rows.append(TiledWindowInfo(
                    id: id, slot: slot, appName: appName(for: id),
                    screen: key.screen, screenName: screenName(for: key)))
            }
        }
        // A display that is gone keeps its canvas for its return, but its
        // windows must stay reachable: the OS moved them onto an attached
        // display, and a slot request re-homes one there.
        for key in directory.absentKeys() {
            let occupants = directory.storedCanvas(for: key)?.state.occupants ?? [:]
            for (slot, id) in occupants.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                rows.append(TiledWindowInfo(
                    id: id, slot: slot, appName: appName(for: id),
                    screen: key.screen, screenName: "Disconnected display"))
            }
        }
        return rows
    }

    /// Every tiled window on every monitor (prune timer + legacy counts).
    private var allTiledWindows: [WindowID] {
        directory.allCanvases.values.flatMap(\.state.tiledWindows)
    }

    /// Brings a tiled window to the front without disturbing the layout.
    func focus(window id: WindowID) {
        guard let handle = handle(of: id) else { return }
        gateway.focus(handle)
    }

    /// Evicts the focused window (⌥⇧⌫): restores its quarter-sized
    /// floating frame, hung from the pre-tile top edge, and releases the
    /// slot. Untiled focused windows and failed focuses are
    /// safe no-ops whose receipt answers once instead of opening a second
    /// outcome channel; like `untile`, eviction
    /// keeps no undo chapter (the restoration IS the frame) — unless the
    /// reflow moved a survivor into the freed cells, which is its own
    /// chapter.
    @discardableResult
    func handleEvict() -> ActionReceipt {
        guard let handle = gateway.focusedWindow() else {
            dbg("no focused window for evict")
            return receipt(
                canvas: directory.focusedKey(), performed: false,
                failure: nil, success: MenuText.evictedAnnouncement(),
                noOp: MenuText.noFocusedWindowAnnouncement())
        }
        // Resolve the canvas first, then probe only its tiled records:
        // eviction writes nowhere else.
        let ownerKey = requestKey(for: handle)
        pruneDeadWindows(on: [ownerKey])
        let liveID = register.liveID(for: handle)
        let key = liveID.flatMap { directory.owner(of: $0) } ?? directory.focusedKey()
        guard directory.isDisplayAttached(key.screen) else {
            let sentence = MenuText.windowOnDisconnectedDisplayAnnouncement()
            directory.modifyCanvas(key) { $0.notice = sentence }
            return receipt(
                canvas: key, performed: false,
                failure: sentence, success: MenuText.evictedAnnouncement(),
                noOp: sentence)
        }
        let id = liveID ?? register.claim(handle, on: key)
        // No pre-attach: a window with no slot is not tiled, and handing
        // it a record only for the eviction to find no slot would leave
        // stale ownership behind. The eviction forgets any record it
        // finds, and this applies that release so the register entry goes
        // with it.
        let outcome = directory.withCanvas(key) {
            $0.evict(window: id, context: placementContext(for: key))
        }
        apply(outcome, on: key)
        if case .nothingToEvict = outcome.result {
            return receipt(
                canvas: key, performed: false,
                failure: nil, success: MenuText.evictedAnnouncement(),
                noOp: MenuText.nothingToEvictAnnouncement())
        }
        onChange?()
        let error = directory.storedCanvas(for: key)?.error
        return receipt(
            canvas: key, performed: error == nil,
            failure: error, success: MenuText.evictedAnnouncement(),
            noOp: MenuText.nothingToEvictAnnouncement())
    }

    /// Untiles one window, restoring its quarter-sized floating frame hung
    /// from the pre-tile top edge. The freed cells
    /// reflow to the mergeable survivor; undo's preparatory untiles pass
    /// `reflowing: false` (they make room for a restoration that follows
    /// immediately, and must not churn the layout nor push a chapter).
    ///
    /// Returns the menu's receipt: the window's own canvas (a background
    /// display or Space, not necessarily the focused one), whether a slot
    /// was actually released without a refusal, and one sentence. A
    /// refusal on another display names that display, so the spoken answer
    /// identifies the canvas the menu row acted on.
    @discardableResult
    func untile(window id: WindowID) -> ActionReceipt {
        // Resolve focus before the action: an untile on another display or
        // Space must still know whether the canvas it touched was the
        // focused one when its refusal is spoken.
        let focusedBefore = directory.focusedKey()
        let key = directory.owner(of: id) ?? focusedBefore
        // Prune before resolving the window and focus: a confirmed dead
        // handle is already untiled by the prune, so the receipt must not
        // call that release a fresh success. The action only writes the
        // window's own canvas.
        pruneDeadWindows(on: [key])
        let name = appName(for: id)
        guard directory.storedCanvas(for: key)?.state.slot(of: id) != nil else {
            // A true no-op leaves the canvas's notice and error alone: the
            // menu must not lose a live receipt just because a stale row
            // was clicked after its window left.
            return receipt(
                canvas: key, performed: false,
                failure: nil, success: MenuText.untileWindowAnnouncement(windowName: name),
                noOp: MenuText.nothingToUntileWindowAnnouncement())
        }
        guard directory.isDisplayAttached(key.screen) else {
            // The record lives on a kept canvas whose display is gone.
            // Writing the floating frame there defers forever and the OS
            // has moved the window onto an attached display, so answer
            // honestly instead of claiming a release that cannot land.
            let sentence = MenuText.windowOnDisconnectedDisplayAnnouncement()
            directory.modifyCanvas(key) { $0.notice = sentence }
            return receipt(
                canvas: key, performed: false,
                failure: sentence,
                success: MenuText.untileWindowAnnouncement(windowName: name),
                noOp: sentence)
        }
        let refused = untile(window: id, reflowing: true)
        let error = directory.storedCanvas(for: key)?.error
        let display = key.screen == focusedBefore.screen ? nil : displayName(for: key)
        let failure = error.map {
            MenuText.untileWindowRefusalAnnouncement(displayName: display, error: $0)
        }
        return receipt(
            canvas: key, performed: !refused,
            failure: failure, success: MenuText.untileWindowAnnouncement(windowName: name),
            noOp: MenuText.nothingToUntileWindowAnnouncement(),
            noticeOverride: failure)
    }

    /// Returns whether the pre-tile restore was refused. Undo's
    /// preparatory untiles use this to fold a blocker's refusal into the
    /// chapter's story instead of letting a later success notice cover it.
    /// The public untile and `restoreChapter` prune once at their entry;
    /// this helper deliberately does not repeat the all-canvas liveness
    /// sweep for every blocker.
    @discardableResult
    func untile(window id: WindowID, reflowing: Bool) -> Bool {
        // The window's own canvas clears (not the focused one): menu
        // untile rows act on background displays and Spaces.
        let key = directory.owner(of: id) ?? directory.focusedKey()
        let (outcome, refused) = directory.withCanvas(key) {
            canvas -> (TilingSpace.Outcome, Bool) in
            let outcome = canvas.untile(
                window: id, reflowing: reflowing, context: placementContext(for: key))
            return (outcome, canvas.error != nil)
        }
        apply(outcome, on: key)
        onChange?()
        return refused
    }

    // MARK: Expand toggle (⌥⇧⏎)

    /// Expands the focused window to fill its screen; pressing again
    /// retiles it to its previous tile (or restores its previous frame
    /// when it wasn't tiled). Layout state is untouched: a tiled window
    /// keeps its slot while expanded, exactly like focusing it. One window
    /// per canvas stays expanded: expanding a second returns the first to
    /// its tile. Returns the one receipt the menu and hotkey paths present.
    @discardableResult
    func handleExpandToggle() -> ActionReceipt {
        guard let handle = gateway.focusedWindow() else {
            dbg("no focused window for expand toggle")
            return noFocusedWindowReceipt(on: directory.focusedKey())
        }
        pruneDeadWindows(on: [requestKey(for: handle)])
        return expandToggle(handle)
    }

    /// The same toggle for a window named by the caller: the title-bar tap
    /// resolves the window under the gesture, which is not necessarily the
    /// one holding keyboard focus.
    @discardableResult
    func handleExpandToggle(for handle: WindowHandle) -> ActionReceipt {
        pruneDeadWindows(on: [requestKey(for: handle)])
        return expandToggle(handle)
    }

    private func expandToggle(_ handle: WindowHandle) -> ActionReceipt {
        // A managed window keeps its owning canvas; an unmanaged one is
        // claimed by the canvas its frame sits on (else focused), exactly
        // like a slot request's requester.
        let key = requestKey(for: handle)
        let claim = register.stageClaim(handle, on: key)
        let id = claim.id
        let wasExpanded = directory.storedCanvas(for: key)?.isExpanded(id) == true
        var createdRecord = false
        let outcome = directory.withCanvas(key) { canvas in
            createdRecord = canvas.attach(id, handle: handle)
            return canvas.expandToggle(
                window: id, context: placementContext(for: key))
        }
        // Only a landed toggle (or a deferred one whose state stands)
        // claims the handle for this canvas. A refused expand (including
        // the no-readable-frame and blocked-by-the-coverer refusals) leaves
        // the window exactly where it was, so a deferred pre-tile restore
        // on another canvas is still live and must not be discarded.
        let expandedNow = directory.storedCanvas(for: key)?.isExpanded(id) == true
        switch outcome.result {
        case .placed:
            register.commitStaged(claim)
            if expandedNow != wasExpanded { discardDeferredRestores(for: handle) }
        case .deferred:
            register.commitStaged(claim)
            discardDeferredRestores(for: handle)
        case .refused, .alreadyTiled, .nothingToEvict, .expandRefused,
            .expandNoFrame, .expandBlocked, .noFrame, .switched, .alreadyInLayout:
            register.abortStaged(claim)
            if createdRecord, expandedNow == false {
                let cleanup = placementContext(for: key)
                directory.withCanvas(key) {
                    $0.discard(window: id, context: cleanup)
                }
                register.forget(id)
            }
        }
        onChange?()
        return expansionReceipt(outcome.result, on: key)
    }

    /// Whether `id` is expanded on its owning canvas.
    private func isExpanded(_ id: WindowID) -> Bool {
        guard let key = directory.owner(of: id) else { return false }
        return directory.storedCanvas(for: key)?.isExpanded(id) ?? false
    }

    /// Slot a window presents to the tracker: expanded windows keep their
    /// slot so their frames stay tracked. The tracker knows they are
    /// expanded and refuses to move a splitter or drag them out.
    private func trackedSlot(of id: WindowID) -> Slot? {
        guard let key = directory.owner(of: id) else { return nil }
        return directory.storedCanvas(for: key)?.state.slot(of: id)
    }

    private var trackedOccupants: [Slot: WindowID] {
        var all: [Slot: WindowID] = [:]
        for space in directory.allCanvases.values {
            for (slot, id) in space.state.occupants where !space.isExpanded(id) {
                all[slot] = id
            }
        }
        return all
    }

    /// Unexpanded occupants of one canvas.
    private func trackedOccupants(on space: TilingSpaceKey) -> [Slot: WindowID] {
        guard let canvas = directory.storedCanvas(for: space) else { return [:] }
        return canvas.state.occupants.filter { !canvas.isExpanded($0.value) }
    }

    // MARK: Drag-out untile

    /// The user dragged a tiled window past the untile distance and
    /// dropped it: release the slot and leave the window where it was
    /// dropped: no pre-tile restore, the drag IS the placement. (Short
    /// drags snap back inside the tracker and never reach here.)
    func untileFromDrag(_ id: WindowID) {
        guard let record = record(of: id) else { return }
        let key = directory.owner(of: id) ?? directory.focusedKey()
        // The drop display owns the floating frame: a window dropped on
        // another display takes that display's quarter and keeps its drop
        // origin, never display 1's edge. Resolved from the live frame the
        // way a birth resolves its display; the slot release and reflow
        // stay on the owning canvas.
        let drop = gateway.frame(of: record.handle).map(dragOutPlacement(for:))
        let outcome = directory.withCanvas(key) {
            $0.untileFromDrag(
                window: id, context: placementContext(for: key),
                placement: drop)
        }
        apply(outcome, on: key)
        dbg("drag-untile win\(id)")
        onChange?()
    }

    /// The floating frame a drag-out's drop owns: sized and pinned against
    /// the canvas of the display the window was dropped on, the same
    /// display resolution a birth uses (`birthKey(for:)`). A nil frame
    /// (unreadable drop) leaves the canvas's own fallback in charge.
    private func dragOutPlacement(
        for frame: CGRect
    ) -> TilingSpace.DragOutPlacement {
        let dropKey = birthKey(for: frame)
        return directory.withCanvas(dropKey) { canvas in
            TilingSpace.DragOutPlacement(
                target: canvas.grid.sizedUntileFrame(
                    keepingTopOf: frame, in: canvas.visibleFrame),
                bounds: canvas.visibleFrame,
                space: dropKey)
        }
    }

    private func appName(for id: WindowID) -> String? {
        record(of: id).flatMap { gateway.appName(of: $0.handle) }
    }

    var isTrusted: Bool { gateway.isTrusted }

    // MARK: Per-canvas spaces

    /// The canvas currently shown on `screen` (nil resolves the main
    /// display). Reads resolve through the same key a display-scoped
    /// action would target, withheld-Space fallback included; a slot
    /// request resolves the requester's own canvas instead (see
    /// `keyForRequester`), so the two can deliberately differ during a
    /// withheld Space.
    func canvas(for screen: ScreenID?) -> TilingSpace {
        directory.canvas(for: directory.actionKey(for: screen))
    }

    /// One canvas by key: the single scoped read surface. A key that has
    /// never been used reads as an empty canvas (never nil); its
    /// `visibleFrame` stays unresolved until an action establishes it.
    func canvas(for space: TilingSpaceKey) -> TilingSpace {
        directory.canvas(for: space)
    }

    /// One action receipt, built after the action so the canvas's notice or
    /// error and the restore verdict are final. The controller chooses the
    /// one announcement: a failure names the error, a performed action the
    /// success sentence, a no-op the no-op sentence. The notice prefers the
    /// error over a stale success notice, so the menu and the spoken answer
    /// cannot tell different stories. `noticeOverride` lets a background
    /// refusal put its display-qualified sentence in the menu too.
    private func receipt(
        canvas space: TilingSpaceKey,
        performed: Bool, failure: String?, success: String, noOp: String,
        noticeOverride: String? = nil
    ) -> ActionReceipt {
        let canvas = directory.storedCanvas(for: space)
        return ActionReceipt(
            canvas: space, performed: performed,
            notice: noticeOverride ?? canvas?.error ?? canvas?.notice,
            announcement: failure ?? (performed ? success : noOp))
    }

    private func spaceState(for space: TilingSpaceKey) -> TilingState {
        directory.canvas(for: space).state
    }

    /// The record of a managed window, wherever it lives.
    private func record(of id: WindowID) -> WindowRecord? {
        directory.owner(of: id).flatMap { directory.canvas(for: $0).record(of: id) }
    }

    /// The pre-tile frame of a handle whose record still lives. Focus
    /// resolution falls back to it when the live frame will not read.
    private func preTileFrame(of handle: WindowHandle) -> CGRect? {
        guard let id = register.liveID(for: handle) else { return nil }
        return record(of: id)?.preTileFrame
    }

    /// The handle of a managed window, wherever it lives.
    private func handle(of id: WindowID) -> WindowHandle? {
        directory.owner(of: id).flatMap { directory.canvas(for: $0).handle(of: id) }
    }
}
