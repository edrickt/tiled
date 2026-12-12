import CoreGraphics
@testable import tiled

/// In-memory `WindowGateway`: the second adapter behind the seam.
///
/// Windows are plain frames in a dictionary; observation handlers fire
/// synchronously via `simulateChange`. Refusals are scripted per handle
/// (`refuseFrames`), deaths via `kill`. No AX, no AppKit, no runloop.
final class FakeWindowGateway: WindowGateway {
    private var nextID = 1
    struct Window {
        var frame: CGRect
        var alive = true
        var refuseNextWrites = 0
        var appName: String?
    }
    private(set) var windows: [WindowHandle: Window] = [:]
    private var changeHandlers: [WindowHandle: () -> Void] = [:]
    private var destroyedHandlers: [WindowHandle: () -> Void] = [:]
    /// Handles in issuance order (stable ids for tests).
    private(set) var issued: [WindowHandle] = []

    var isTrusted = true

    func registerAccessibilityInterest() {}
    /// Handles whose writes report success but never change the frame:
    /// the dominant real-world refusal shape (an app that ignores AX
    /// resizes while returning success).
    var silentIgnore: Set<WindowHandle> = []
    /// Spaces the fake window server reports per display; empty means
    /// unknown, so no canvas is retired.
    var existingSpaceIDs: [CGDirectDisplayID: Set<SpaceID>] = [:]
    /// Whether `focus` makes `focusedWindow` return the focused handle.
    /// The real adapter only requests activation: the system may ignore
    /// it, and the next focus query answers with whatever actually has
    /// focus. Off, focus requests are recorded but the environment keeps
    /// its own focus (the fidelity mode for that divergence).
    var focusChangesFocused = true
    /// The frame a successful write actually applies. Real apps can
    /// clamp or round the requested rect while still reporting success,
    /// so the live frame can differ from the target. Identity by default.
    var writtenFrame: (WindowHandle, CGRect) -> CGRect = { _, target in target }
    /// Handles whose size write is refused while the position write still
    /// lands: the partial application the live adapter must roll back.
    /// The fake models the app (the origin moves, the call reports
    /// false); the adapter's restore policy lives in `AXWrite`.
    var refuseSizeWrites: Set<WindowHandle> = []
    /// Every frame write the adapter applied, in order (a partial write
    /// records the origin move). Lets tests pin "a no-op request issues
    /// zero writes" instead of only the resulting frame.
    private(set) var writes: [(handle: WindowHandle, frame: CGRect)] = []
    /// Handles the controller has released. Only confirmed death may
    /// release: an untiled or evicted window must keep its element so
    /// undo and re-tiling can reuse the stored handle.
    private(set) var releaseCalls: [WindowHandle] = []

    @discardableResult
    func addWindow(frame: CGRect, appName: String? = "TestApp") -> WindowHandle {
        let handle = WindowHandle(id: nextID)
        nextID += 1
        windows[handle] = Window(frame: frame, appName: appName)
        issued.append(handle)
        zOrder.append(handle)
        return handle
    }

    /// Raise calls in order (the controller's z-order side effects).
    private(set) var raiseCalls: [WindowHandle] = []
    /// Window z-order, back to front. `addWindow` appends (newest on
    /// top, like the real WindowServer); `raise` moves to the front.
    private(set) var zOrder: [WindowHandle] = []

    /// The fake has no focus model: tests declare the focused window.
    var focused: WindowHandle?
    /// Focus requests issued, in order: tests assert focus side effects.
    private(set) var focusCalls: [WindowHandle] = []

    // MARK: WindowGateway

    func focusedWindow() -> WindowHandle? {
        guard let focused, windows[focused]?.alive == true else { return nil }
        return focused
    }

    /// Handles whose frame the adapter read, in order. Lets a suite pin
    /// that a push pass does not read a frame it already has.
    private(set) var frameReads: [WindowHandle] = []

    func resetFrameReads() { frameReads.removeAll() }

    func frame(of handle: WindowHandle) -> CGRect? {
        frameReads.append(handle)
        guard let window = windows[handle], window.alive else { return nil }
        if hideFrames.contains(handle) { return nil }
        return window.frame
    }

    /// Called with each handle before a frame write. Lets a test script a
    /// refusal at an exact write in a multi-write sequence, where
    /// `refuseNextWrites` can only target the first.
    var willWrite: ((WindowHandle) -> Void)?

    /// When true, a landed write delivers the app's change notification
    /// synchronously, the way a real app echoes its applied frame. Off by
    /// default so suites can inspect the pending expectation before they
    /// decide whether the app converged or ignored.
    var echoesWrites = false

    @discardableResult
    func setFrame(_ handle: WindowHandle, to frame: CGRect) -> Bool {
        willWrite?(handle)
        guard var window = windows[handle], window.alive else { return false }
        if silentIgnore.contains(handle) {
            // The app swallowed the write: report success but record the
            // attempt, so a write-count assertion sees that it happened.
            writes.append((handle, frame))
            return true
        }
        if window.refuseNextWrites > 0 {
            window.refuseNextWrites -= 1
            windows[handle] = window
            return false
        }
        if refuseSizeWrites.contains(handle) {
            // Position lands, size is refused: the window is half-moved
            // until the adapter puts the origin back.
            window.frame.origin = frame.origin
            windows[handle] = window
            writes.append((handle, frame))
            return false
        }
        window.frame = writtenFrame(handle, frame)
        windows[handle] = window
        writes.append((handle, window.frame))
        if echoesWrites {
            // A real app posts a move notification for the frame it
            // applied. Off by default: most suites drive each echo
            // explicitly so they can inspect the pending expectation
            // first; a suite that wants the whole write/echo loop sets
            // this before acting.
            changeHandlers[handle]?()
        }
        return true
    }

    func release(_ handle: WindowHandle) {
        releaseCalls.append(handle)
        changeHandlers[handle] = nil
        destroyedHandlers[handle] = nil
        windows[handle] = nil
        silentIgnore.remove(handle)
        refuseSizeWrites.remove(handle)
        busy.remove(handle)
        probeDead.remove(handle)
        hideFrames.remove(handle)
        windowServerAbsent.remove(handle)
        windowServerUnknown.remove(handle)
        if focused == handle { focused = nil }
        zOrder.removeAll { $0 == handle }
    }

    /// Handles whose liveness probe reports unknown (a busy app that
    /// cannot answer the probe): alive for every other purpose, never
    /// pruned.
    var busy: Set<WindowHandle> = []
    /// Handles whose liveness probe reports dead while the window lives:
    /// the lid-close transient, where AX answers `.invalidUIElement` for
    /// live windows during the display teardown (observed on live AX).
    var probeDead: Set<WindowHandle> = []
    /// Handles whose frame reads fail while the window lives: the same
    /// lid-close transient on the frame-read path.
    var hideFrames: Set<WindowHandle> = []

    /// Handles whose liveness the controller probed, in order. Lets a
    /// suite pin that an action never sweeps every adopted window.
    private(set) var livenessProbes: [WindowHandle] = []

    func resetLivenessProbes() { livenessProbes.removeAll() }

    func liveness(of handle: WindowHandle) -> Liveness {
        livenessProbes.append(handle)
        guard let window = windows[handle] else { return .dead }
        if probeDead.contains(handle) { return .dead }
        if !window.alive { return .dead }
        return busy.contains(handle) ? .unknown : .alive
    }

    /// Handles the window server no longer lists. `kill` marks a closed
    /// window gone from both oracles; a display-teardown test leaves the
    /// handle listed and makes AX read dead through `probeDead`, which is
    /// the reading the timed confirmation exists for.
    var windowServerAbsent: Set<WindowHandle> = []
    /// Handles the adapter holds no window-server identity for: the live
    /// adapter's unreadable window number. The listing is unknown, never
    /// absence.
    var windowServerUnknown: Set<WindowHandle> = []

    func windowServerListing(of handle: WindowHandle) -> Bool? {
        guard !windowServerUnknown.contains(handle) else { return nil }
        if windowServerAbsent.contains(handle) { return false }
        return windows[handle] != nil
    }

    func observe(
        _ handle: WindowHandle, onChange: @escaping () -> Void,
        onDestroyed: @escaping () -> Void
    ) {
        changeHandlers[handle] = onChange
        destroyedHandlers[handle] = onDestroyed
    }

    private var focusChangeHandler: (() -> Void)?

    func observeFocusChanges(_ onChange: @escaping () -> Void) {
        focusChangeHandler = onChange
    }

    /// Test control: simulates the frontmost app's focused window moving.
    func simulateFocusChange() {
        focusChangeHandler?()
    }

    private var creationHandler: ((WindowHandle, CGRect?) -> Void)?
    /// Birth-hook subscriptions issued, in order. Lets tests pin that a
    /// trust grant re-subscribes already-running apps.
    private(set) var creationSubscriptions = 0

    func observeWindowCreations(
        _ onCreated: @escaping (WindowHandle, CGRect?) -> Void
    ) {
        creationSubscriptions += 1
        creationHandler = onCreated
    }

    /// Test control: simulates the OS delivering a window-creation
    /// notification. Creates the window, then routes it through the
    /// creation handler with the frame the live adapter reads on the
    /// delivery path.
    @discardableResult
    func simulateWindowCreated(frame: CGRect) -> WindowHandle {
        let handle = addWindow(frame: frame)
        creationHandler?(handle, frame)
        return handle
    }

    private var titleBarDoubleClickHandler: ((WindowHandle) -> Void)?
    /// Title-bar double-click subscriptions issued, in order. Lets tests
    /// pin that a trust grant re-subscribes the gesture.
    private(set) var titleBarDoubleClickSubscriptions = 0
    /// The Features switch as the fake last received it. A disabled fake
    /// still remembers a handler (the controller realizes the subscription
    /// at launch), but delivers nothing, mirroring the live adapter's
    /// pass-through.
    private(set) var titleBarDoubleClicksEnabled = true

    func observeTitleBarDoubleClicks(_ onDoubleClick: @escaping (WindowHandle) -> Void) {
        titleBarDoubleClickSubscriptions += 1
        titleBarDoubleClickHandler = onDoubleClick
    }

    func setTitleBarDoubleClicksEnabled(_ enabled: Bool) {
        titleBarDoubleClicksEnabled = enabled
    }

    /// How many times the controller asked the adapter to rebuild its
    /// Accessibility-dependent plumbing after a regrant.
    private(set) var trustRearms = 0

    func rearmAfterTrustRegained() {
        trustRearms += 1
    }

    /// Test control: simulates the tap resolving a title-bar double-click
    /// to `handle`, exactly as the live adapter delivers the gesture.
    func simulateTitleBarDoubleClick(on handle: WindowHandle) {
        guard titleBarDoubleClicksEnabled else { return }
        titleBarDoubleClickHandler?(handle)
    }

    /// Mission Control Space currently shown per display. Empty means
    /// "unknown", so keys fall back to per-display behavior.
    var activeSpaces: [CGDirectDisplayID: SpaceID] = [:]

    func activeSpace(on display: CGDirectDisplayID) -> SpaceID? {
        activeSpaces[display]
    }

    private var spaceChangeHandler: (() -> Void)?

    func observeSpaceChanges(_ onChange: @escaping () -> Void) {
        spaceChangeHandler = onChange
    }

    /// Test control: simulates swiping to another Space on any display.
    /// Mutate `activeSpaces` first.
    func simulateSpaceChange() {
        spaceChangeHandler?()
    }

    func focus(_ handle: WindowHandle) {
        focusCalls.append(handle)
        if focusChangesFocused { focused = handle }
    }

    func raise(_ handle: WindowHandle) {
        raiseCalls.append(handle)
        if let index = zOrder.firstIndex(of: handle) {
            zOrder.remove(at: index)
            zOrder.append(handle)
        }
    }

    func appName(of handle: WindowHandle) -> String? {
        windows[handle]?.appName
    }

    // MARK: Test controls

    /// Moves the window as a user drag would, firing the change handler.
    func simulateChange(_ handle: WindowHandle, to frame: CGRect) {
        windows[handle]?.frame = frame
        changeHandlers[handle]?()
    }

    /// Moves without firing (asserts echo suppression absorbed it).
    func simulateSilentChange(_ handle: WindowHandle, to frame: CGRect) {
        windows[handle]?.frame = frame
    }

    /// Test control: simulates the OS's `AXUIElementDestroyed`
    /// notification. `kill` first to model a window that is really gone;
    /// leave it alive to model element churn.
    func simulateDestroyed(_ handle: WindowHandle) {
        destroyedHandlers[handle]?()
    }

    private var appTerminationHandler:
        ((pid_t, [WindowHandle]) -> Void)?

    func observeAppTerminations(
        _ onTerminated: @escaping (pid_t, [WindowHandle]) -> Void
    ) {
        appTerminationHandler = onTerminated
    }

    /// Test control: simulates the workspace's app-termination
    /// notification for `pid`. Kills the named handles first (a
    /// terminated app's windows are gone) and then routes the event,
    /// mirroring the live adapter's drop-bindings-then-report order.
    func simulateAppTerminated(pid: pid_t, killing handles: [WindowHandle]) {
        for handle in handles { kill(handle) }
        appTerminationHandler?(pid, handles)
    }

    func kill(_ handle: WindowHandle) {
        windows[handle]?.alive = false
        // A closed window leaves the window server's list at once: that
        // absence is the corroboration the close path reads before it
        // waits out the death confirmation.
        windowServerAbsent.insert(handle)
    }

    func refuseNextWrites(_ handle: WindowHandle, count: Int = 1) {
        windows[handle]?.refuseNextWrites = count
    }

    /// Clears the write log: tests assert about writes from here on.
    func clearWrites() {
        writes.removeAll()
    }

    func clearRaiseCalls() {
        raiseCalls.removeAll()
    }

    func observedHandles() -> [WindowHandle] {
        Array(changeHandlers.keys)
    }
}
