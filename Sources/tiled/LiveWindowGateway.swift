import AppKit
import ApplicationServices
import CoreGraphics

/// The private window-server Space table. These symbols live in
/// SkyLight/CoreGraphics on every macOS that has Mission Control; they
/// are resolved with `dlsym` so a future OS that drops them degrades to
/// per-display tiling instead of failing to launch.
private typealias CGSDefaultConnectionFn = @convention(c) () -> Int32
private typealias CGSCopyManagedDisplaySpacesFn =
    @convention(c) (Int32) -> Unmanaged<CFArray>?

private enum CGS {
    static let handle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        ?? dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)

    static let defaultConnection: CGSDefaultConnectionFn? = symbol(
        "_CGSDefaultConnection", as: CGSDefaultConnectionFn.self)
    static let copyManagedDisplaySpaces: CGSCopyManagedDisplaySpacesFn? = symbol(
        "CGSCopyManagedDisplaySpaces", as: CGSCopyManagedDisplaySpacesFn.self)

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}

/// Opaque handle to an AX observer. Production wraps `AXObserver`; a fake
/// can stand in for it, so the suite pins observer reuse and registration
/// without creating a real observer.
protocol AXObserverHandle: AnyObject {}

/// The AXObserver boundary: create the per-pid observer, register the
/// per-window notifications, attach and detach its run-loop source, and
/// deliver notifications. Injecting it keeps the adapter constructible
/// and testable without a live Accessibility grant.
protocol AXObserverDriver: AnyObject {
    /// Creates the observer for `pid`. `onNotification` receives the
    /// notification name and the AXUIElement token (its CFHash) so
    /// a fake can deliver one; the live AXObserver callback carries no
    /// user data, so the production driver routes through the one active
    /// gateway instead.
    func createObserver(
        pid: pid_t, onNotification: @escaping (String, UInt) -> Void
    ) -> (status: AXError, observer: AXObserverHandle?)
    /// Adds one notification for one AXUIElement. `element` is nil for
    /// a scripted test window, which a fake ignores; production refuses.
    func addNotification(
        _ notification: String, to observer: AXObserverHandle,
        element: AXUIElement?) -> AXError
    /// Removes one notification for one AXUIElement. A churned identity
    /// stops observing the element it left; leaving the registration on the
    /// shared observer would retain the element for the life of the
    /// process.
    func removeNotification(
        _ notification: String, from observer: AXObserverHandle,
        element: AXUIElement?) -> AXError
    func addRunLoopSource(_ observer: AXObserverHandle)
    func removeRunLoopSource(_ observer: AXObserverHandle)
}

/// Production AXObserver adapter. Its handles are `AXObserver`s; a
/// foreign handle belongs to a test fake and is left alone.
final class LiveAXObserverDriver: AXObserverDriver {
    private final class LiveObserver: AXObserverHandle {
        let observer: AXObserver

        init(_ observer: AXObserver) {
            self.observer = observer
        }
    }

    func createObserver(
        pid: pid_t, onNotification: @escaping (String, UInt) -> Void
    ) -> (status: AXError, observer: AXObserverHandle?) {
        // The closure is for fakes: AXObserverCreate's C callback has no
        // user data, so the live path routes through the one active
        // gateway, exactly as the adapter always has.
        _ = onNotification
        var created: AXObserver?
        let result = AXObserverCreate(pid, Self.callback, &created)
        guard result == .success, let created else { return (result, nil) }
        return (.success, LiveObserver(created))
    }

    func addNotification(
        _ notification: String, to observer: AXObserverHandle,
        element: AXUIElement?
    ) -> AXError {
        guard let observer = observer as? LiveObserver, let element else {
            return .invalidUIElement
        }
        return AXObserverAddNotification(
            observer.observer, element, notification as CFString, nil)
    }

    func removeNotification(
        _ notification: String, from observer: AXObserverHandle,
        element: AXUIElement?
    ) -> AXError {
        guard let observer = observer as? LiveObserver, let element else {
            return .invalidUIElement
        }
        return AXObserverRemoveNotification(
            observer.observer, element, notification as CFString)
    }

    func addRunLoopSource(_ observer: AXObserverHandle) {
        guard let observer = observer as? LiveObserver else { return }
        CFRunLoopAddSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer.observer),
            CFRunLoopMode.commonModes)
    }

    func removeRunLoopSource(_ observer: AXObserverHandle) {
        guard let observer = observer as? LiveObserver else { return }
        CFRunLoopRemoveSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer.observer),
            CFRunLoopMode.commonModes)
    }

    /// The pid that owns a delivered notification's element. Creation
    /// notifications arrive with the newborn window's element, never the
    /// app element the subscription was registered on — so the app
    /// element's hash cannot name the pid, and the owner is read straight
    /// off the delivered element instead. Internal so the routing is
    /// pinned without an Accessibility grant.
    static func creationPid(from element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    private static let callback: AXObserverCallback = {
        _, element, notification, _ in
        if (notification as String) == kAXWindowCreatedNotification as String {
            LiveWindowGateway.active?.handleAXNotification(
                notification: notification as String,
                token: UInt(CFHash(element)),
                pid: creationPid(from: element),
                element: element)
            return
        }
        LiveWindowGateway.active?.handleAXNotification(
            notification: notification as String,
            token: UInt(CFHash(element)))
    }
}

/// The AX frame calls for one registered window, in AppKit global
/// coordinates. Production wraps `AXUIElement`; a fake scripts position,
/// size, and refusal answers, so the adapter's write pair, retry, and
/// partial-write rollback are testable without a live app.
protocol WindowFrames: AnyObject {
    /// The window's frame, or nil when the app will not answer.
    func frame() -> CGRect?
    /// The window's top-left corner in AppKit global coordinates (y
    /// grows up): the counterpart of AX's top-left position attribute,
    /// and the point the partial-write rollback restores. Nil when it
    /// cannot be read.
    func topLeft() -> CGPoint?
    /// Moves the window's top-left corner; the AX result. The size is
    /// unchanged.
    func setTopLeft(_ topLeft: CGPoint) -> AXError
    /// Resizes; the AX result. AX anchors a resize at the window's
    /// top-left, so the size write never moves that corner.
    func setSize(_ size: CGSize) -> AXError
}

/// The production window frames: AX position/size reads and writes with
/// the AppKit y-flip. No screen means no coordinate space, so every
/// method refuses rather than guessing, exactly as the old write path did.
final class AXWindowFrames: WindowFrames {
    private let element: AXUIElement

    init(element: AXUIElement) {
        self.element = element
    }

    func frame() -> CGRect? {
        LiveWindowGateway.frame(of: element)
    }

    func topLeft() -> CGPoint? {
        guard
            let primaryTop = NSScreen.screens.first?.frame.maxY,
            let axOrigin = LiveWindowGateway.readPoint(
                element, kAXPositionAttribute)
        else { return nil }
        return CGPoint(x: axOrigin.x, y: primaryTop - axOrigin.y)
    }

    func setTopLeft(_ topLeft: CGPoint) -> AXError {
        guard
            let primaryTop = NSScreen.screens.first?.frame.maxY,
            let value = LiveWindowGateway.pointValue(
                CGPoint(x: topLeft.x, y: primaryTop - topLeft.y))
        else { return .failure }
        return AXUIElementSetAttributeValue(
            element, kAXPositionAttribute as CFString, value)
    }

    func setSize(_ size: CGSize) -> AXError {
        guard
            NSScreen.screens.first != nil,
            let value = LiveWindowGateway.sizeValue(size)
        else { return .failure }
        return AXUIElementSetAttributeValue(
            element, kAXSizeAttribute as CFString, value)
    }
}

/// The production `WindowGateway`: macOS Accessibility plus the private
/// window-server Space table, behind the seam.
///
/// Owns every framework detail the controller must never see: AX element
/// identity, AppKit/AX coordinate conversion, AXObserver registration
/// with its refcon plumbing, app activation, and the display-to-Space
/// lookup that makes each Mission Control Space an independent canvas.
/// Issues one stable `WindowHandle` per live window so the controller
/// keys records on handles, never on `AXUIElement`s.
final class LiveWindowGateway: WindowGateway {
    /// The single live instance (AXObserver callbacks carry no user data).
    static weak var active: LiveWindowGateway?

    /// Per-message timeout (seconds) applied to every element we touch.
    /// The AX default is ~6s per call, and a beachballing app would block
    /// the hotkey path that long on every read or write; a drag-resize loop
    /// makes several. One second bounds the worst case while leaving
    /// healthy-but-busy apps room to answer; a write that times out is
    /// retryable anyway, so an over-tight bound costs a retry, not the
    /// placement.
    private static let messagingTimeout: Float = 1.0

    private var nextHandleID = 1
    /// One handle's registration. One value per handle makes a
    /// registration all-or-nothing: a test window's missing AX element is
    /// an explicit nil field, not a half-registered set of maps, and
    /// `release` is one removal.
    struct WindowBinding {
        /// The live element; nil for a scripted test window.
        var element: AXUIElement? = nil
        let pid: pid_t
        /// The frame calls: production resolves the live element, a test
        /// window carries scripted answers.
        var frames: WindowFrames
        /// The AXUIElement token (production: its CFHash; a test window
        /// carries its own).
        var token: UInt
        /// The observation key registered per observed handle, so `release`
        /// can forget exactly that key while the pid's shared observer and
        /// its other windows stay. Nil until `observe`.
        var observedKey: UInt? = nil
        /// Change handler per observed handle.
        var changeHandler: (() -> Void)? = nil
        /// Destruction handler per observed handle: the OS reported the
        /// element destroyed, which is categorically different from a
        /// move or resize, so the controller never reads a frame for it.
        var destructionHandler: (() -> Void)? = nil
        /// Last successfully-read frame per handle: the geometry a death
        /// confirmation matches against, refreshed by every frame read and
        /// by a successful liveness probe.
        var lastFrame: CGRect? = nil
        /// The window server's own id for this window (the private
        /// `AXWindowNumber` attribute, which is the `CGWindowID` the server
        /// lists). Read once per element adoption: at death time the element
        /// is already gone, so the id has to be cached. Nil when the app
        /// does not answer the attribute, which costs the handle fast
        /// confirmation and nothing else.
        var windowNumber: CGWindowID? = nil
        /// The visible Terminal window's `AXTabGroup` element token, cached
        /// while the window is selected. Terminal gives each tab its own
        /// window and swaps which one is visible when a tab opens, closes,
        /// or is selected; while the group has two or more tabs the visible
        /// window's tab group token survives the swap. Nil for apps without
        /// tabs and for a single-tab Terminal window.
        var tabGroupToken: UInt? = nil
    }

    /// The one registration per live handle.
    private var bindings: [WindowHandle: WindowBinding] = [:]
    /// Observation token -> handle: the notification router's index,
    /// derived from each binding's `observedKey` and updated with it.
    private var tokenIndex: [UInt: WindowHandle] = [:]
    /// Last focused-window resolution, memoized for one refresh pass:
    /// a single menu build asks three times (has-focused, the expanded
    /// slot, the icon's canvas), and every answer is a system-wide AX
    /// element plus attribute reads. The focus observer and `release`
    /// clear it; the lifetime only bounds a pass that races a notification.
    private var focusMemo = FocusMemo()
    /// Test seam: replaces the system-wide focus read so the memo's
    /// lifetime and release invalidation run without an Accessibility
    /// grant. Production leaves it nil.
    private var testFocusedWindow: (() -> WindowHandle?)?
    /// Test seam: replaces the system-wide focus pair read so the
    /// handle-resolution path (including the focus-only binding prune)
    /// runs without an Accessibility grant. Production leaves it nil.
    private var testFocusedAXWindow: (() -> (element: AXUIElement, pid: pid_t)?)?
    /// Observer per pid; registrations outlive untiled records and can
    /// never be unregistered, so they are created once and shared.
    private var observers: [pid_t: AXObserverHandle] = [:]
    /// The AXObserver calls behind registration and teardown. Injected so
    /// the adapter can be constructed and exercised without a real
    /// observer or an Accessibility grant.
    private let observerDriver: AXObserverDriver
    /// Retry backoff for the AX write pair. Injected so tests exercise a
    /// transient failure through the adapter without waiting.
    private let writeRetrySleep: (TimeInterval) -> Void
    /// Which elements have change notifications registered, and which
    /// processes already own a shared observer (CFHash keyed; dedupe, since
    /// re-tiling must not double-register). The adapter performs the AX
    /// calls; this decides what a registration request needs.
    private var registry = ObservationRegistry()
    /// Focus observer for the frontmost application: its key-window
    /// changes move which display's layout the status icon depicts.
    /// Separate from the per-window resize observers so an app with no
    /// managed windows still reports focus moves.
    private var focusObserver: AXObserver?
    private var focusObserverPID: pid_t?
    private var focusObserverElement: AXUIElement?
    private var focusChangeHandler: (() -> Void)?
    /// Re-targets `focusObserver` when a different app becomes frontmost.
    private var activeAppObserver: NSObjectProtocol?
    /// Drops a quit app's shared observer. Window death alone cannot
    /// catch this: an app that quits with every window untiled leaves no
    /// handle to probe, and its observer and runloop source would
    /// otherwise outlive it for the life of the session.
    private var appTerminationObserver: NSObjectProtocol?
    /// Space-change observer: swiping to another Space must rebuild the
    /// menu and, when the focused display changed canvas, the glyph.
    private var spaceChangeHandler: (() -> Void)?
    private var spaceChangeObserver: NSObjectProtocol?
    /// Birth callback: one handler for every created window, whatever
    /// app owns it, with the frame read once on the delivery path. Set
    /// by `observeWindowCreations`; nil until the controller subscribes.
    private var creationHandler: ((WindowHandle, CGRect?) -> Void)?
    /// App-termination callback: the pid that quit and the handles whose
    /// bindings belonged to it (dropped before the call). Set by
    /// `observeAppTerminations`; nil until the controller subscribes.
    private var appTerminationHandler:
        ((pid_t, [WindowHandle]) -> Void)?
    /// App element per creation-subscribed pid, retained so the birth
    /// router can list the app's windows and so the notification can be
    /// removed. Keyed by pid, alongside the shared observers.
    private var creationAppElements: [pid_t: AXUIElement] = [:]
    /// Window tokens already seen per pid, baselined at subscription:
    /// windows open before the subscription predate it, so only later
    /// creations route to the callback.
    private var creationSeenTokens: [pid_t: Set<UInt>] = [:]
    /// Tracks future launches: an app that starts after the birth
    /// subscription still gets its app element observed, so its first
    /// window fires like any other birth.
    private var appLaunchObserver: NSObjectProtocol?
    /// Title-bar double-click callback: one handler for the window under a
    /// title-bar double-click, whatever app owns it. Set by
    /// `observeTitleBarDoubleClicks`; nil until the controller subscribes.
    private var titleBarDoubleClickHandler: ((WindowHandle) -> Void)?
    /// Whether the gesture is allowed to consume clicks. The Features tab
    /// sets this through `setTitleBarDoubleClicksEnabled`; false tears the
    /// tap down so the app and macOS see the double-click again.
    private var titleBarDoubleClicksEnabled = true
    /// The process's one title-bar tap and its run-loop source. Nil when the
    /// tap could not install (pre-trust, or a denied event tap); a later
    /// subscription retries, so the grant is enough to recover.
    private var titleBarTap: CFMachPort?
    private var titleBarTapSource: CFRunLoopSource?
    /// Whether a consumed mouse-down still owes its paired mouse-up: the
    /// app must never receive an unmatched release.
    private var swallowTitleBarMouseUp = false
    /// When the last left-mouse down reached the tap, on the same
    /// `TimeInterval` clock the gesture's `.down` carries. The tap's own
    /// processing clock stamps both clicks, so the gate measures the
    /// hand's speed, not the event-timestamp units.
    private var lastTitleBarDownTime: TimeInterval?
    /// Test seam: replaces the system-wide AX title-bar read. Production
    /// leaves it nil; tests script the hit so the gesture decision and its
    /// consumption run without an Accessibility grant.
    private var testTitleBarWindow: ((CGPoint) -> WindowHandle?)?
    /// Display-to-Space cache, refreshed on a short interval and
    /// invalidated by the workspace notification, so one menu build
    /// never walks the window-server Space table once per row.
    private var spaceCache: [CGDirectDisplayID: SpaceID] = [:]
    private var spaceCacheStamp: Date?
    /// The full per-display Space inventory, at the prune cadence rather
    /// than the current-Space cadence: it changes only when a Space is
    /// created or deleted, while every action copied the private table
    /// for it. The workspace notification still drops it, so switching to
    /// a newly created Space sees the new inventory before the next
    /// action can judge a canvas vanished.
    private var existingSpacesCache: [CGDirectDisplayID: Set<SpaceID>] = [:]
    private var existingSpacesStamp: Date?
    /// The window-server Space table, injected so the cache policy is
    /// testable without the private SkyLight symbols.
    private let spaceTable: () -> [CGDirectDisplayID: SpaceID]
    /// The full per-display Space inventory, for retiring canvases whose
    /// Space was deleted. Injected for the same reason as `spaceTable`.
    var existingSpaceIDs: [CGDirectDisplayID: Set<SpaceID>] {
        let current = now()
        if let stamp = existingSpacesStamp,
            current.timeIntervalSince(stamp) < Self.existingSpacesLifetime
        {
            return existingSpacesCache
        }
        existingSpacesStamp = current
        existingSpacesCache = existingSpacesTable()
        return existingSpacesCache
    }
    private let existingSpacesTable: () -> [CGDirectDisplayID: Set<SpaceID>]
    /// The clock behind the cache lifetime. Injected so a test can age
    /// the cache without sleeping.
    private let now: () -> Date
    /// Successful liveness answers for the current action turn. Short
    /// enough that a window that dies between actions is re-probed on the
    /// next prune, long enough to spare the prune and the action's own
    /// resolution from repeating the same synchronous AX read.
    static let aliveLivenessLifetime: TimeInterval = 1.0
    private var livenessCache = LivenessCache(
        lifetime: LiveWindowGateway.aliveLivenessLifetime)
    /// The workspace notification centre. The production default is
    /// NSWorkspace's; tests pass a private centre so constructing the
    /// adapter never subscribes to the running session.
    private let workspaceNotifications: NotificationCenter
    /// The workspace's frontmost app, the fallback's own input (see
    /// `FocusSource`). Injected so the fallback is testable without the
    /// running session; production reads NSWorkspace.
    private let frontmostPID: () -> pid_t?
    /// The running apps whose births Tiled subscribes: their process ids.
    /// Injected so the self-pid skip is testable without the running
    /// session; production reads NSWorkspace. The app itself is in that
    /// list, which is why the skip exists.
    private let runningProcessIDs: () -> [pid_t]
    /// This process's pid. Tiled never subscribes its own births (see
    /// `subscribeCreations`).
    private let ownProcessID: () -> pid_t
    /// The owning app's fresh window list, the membership read that
    /// proves a focus-only binding stale. Injected so the
    /// close-while-running prune runs without an Accessibility grant;
    /// production reads AX.
    private let windowList: (pid_t) -> [AXUIElement]?
    /// The window server's id for one element (its `CGWindowID`), read
    /// from the private but stable `AXWindowNumber` attribute. Injected so
    /// the adoption that caches it is testable without an Accessibility
    /// grant; production reads AX. Takes the element as an optional so a
    /// scripted test window (no element) can still be given an id.
    private let windowNumberReader: (AXUIElement?) -> CGWindowID?
    /// The window server's own window list, as the ids it knows windows
    /// by: the death oracle a display teardown cannot fake. Injected so
    /// the corroboration is testable without a live window server;
    /// production reads CoreGraphics.
    private let windowServerNumbers: () -> Set<CGWindowID>?
    /// One element's frame in AppKit coordinates, injected for the same
    /// reason as `windowNumberReader`: successor checks read candidate
    /// frames without a live Accessibility grant in tests.
    private let elementFrameReader: (AXUIElement?) -> CGRect?
    /// One element's visible `AXTabGroup` token, cached on Terminal
    /// bindings. Injected so tab-group churn is testable without AX.
    private let tabGroupTokenReader: (AXUIElement?) -> UInt?
    /// Owning app bundle identifier per pid, used to keep tab-group
    /// inspection scoped to Terminal. Injected so tests can script the
    /// app identity without a running Terminal.
    private let processBundleIdentifier: (pid_t) -> String?
    /// Frames builder for an adopted element. Injected so successor and
    /// churn adoption can be wired to scripted frames without AX.
    private let framesFactory: (AXUIElement) -> WindowFrames
    /// The title-bar tap factory. Injected so the wiring tests never arm a
    /// real session event tap (which would consume the test machine's
    /// clicks); production creates the tap at session level.
    private let titleBarTapFactory:
        (CGEventTapCallBack, CGEventMask, UnsafeMutableRawPointer?) -> CFMachPort?
    /// Runs a closure after a delay on the main queue. Injected so the
    /// birth-subscription retry is testable without waiting.
    private let scheduleRetry: (TimeInterval, @escaping () -> Void) -> Void
    /// The Accessibility trust probe. Injected so the pre-trust gate on the
    /// birth retry is testable; production asks TCC.
    private let trustProbe: () -> Bool
    /// Retry attempts already spent per pid on a failed birth
    /// subscription, and the pids with a retry in flight. The pending set
    /// keeps one timer per pid; the attempts bound the whole sequence.
    private var creationRetryAttempts: [pid_t: Int] = [:]
    private var creationRetryPending: Set<pid_t> = []
    /// Per-window observation retries. A transient AX refusal while an app
    /// is busy must not silently cost that window its move/resize/destroy
    /// notifications for the rest of the session.
    private var observationRetryAttempts: [WindowHandle: Int] = [:]
    private var observationRetryPending: Set<WindowHandle> = []
    /// Delays before each retry of a failed birth subscription: an app
    /// that is still launching usually answers within a few seconds.
    static let creationRetryDelays: [TimeInterval] = [0.25, 1.0, 3.0]

    init(
        observerDriver: AXObserverDriver = LiveAXObserverDriver(),
        spaceTable: @escaping () -> [CGDirectDisplayID: SpaceID] =
            LiveWindowGateway.currentSpaces,
        existingSpacesTable: @escaping () -> [CGDirectDisplayID: Set<SpaceID>] = {
            LiveWindowGateway.existingSpaces()
        },
        now: @escaping () -> Date = Date.init,
        workspaceNotifications: NotificationCenter =
            NSWorkspace.shared.notificationCenter,
        writeRetrySleep: @escaping (TimeInterval) -> Void = {
            Thread.sleep(forTimeInterval: $0)
        },
        frontmostPID: @escaping () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        runningProcessIDs: @escaping () -> [pid_t] = {
            NSWorkspace.shared.runningApplications.map(\.processIdentifier)
        },
        ownProcessID: @escaping () -> pid_t = {
            ProcessInfo.processInfo.processIdentifier
        },
        windowList: @escaping (pid_t) -> [AXUIElement]? = {
            LiveWindowGateway.appWindowList(pid: $0)
        },
        windowNumberReader: @escaping (AXUIElement?) -> CGWindowID? = {
            LiveWindowGateway.windowNumber(of: $0)
        },
        windowServerNumbers: @escaping () -> Set<CGWindowID>? = {
            LiveWindowGateway.listedWindowNumbers()
        },
        elementFrameReader: @escaping (AXUIElement?) -> CGRect? = {
            $0.flatMap { LiveWindowGateway.frame(of: $0) }
        },
        tabGroupTokenReader: @escaping (AXUIElement?) -> UInt? = {
            LiveWindowGateway.tabGroupToken(of: $0)
        },
        processBundleIdentifier: @escaping (pid_t) -> String? = {
            NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
        },
        framesFactory: @escaping (AXUIElement) -> WindowFrames = {
            AXWindowFrames(element: $0)
        },
        titleBarTapFactory: @escaping (
            CGEventTapCallBack, CGEventMask, UnsafeMutableRawPointer?
        ) -> CFMachPort? = {
            CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: $1, callback: $0,
                userInfo: $2)
        },
        scheduleRetry: @escaping (TimeInterval, @escaping () -> Void) -> Void = {
            delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        },
        trustProbe: @escaping () -> Bool = { LiveWindowGateway.isTrusted }
    ) {
        self.observerDriver = observerDriver
        self.frontmostPID = frontmostPID
        self.runningProcessIDs = runningProcessIDs
        self.ownProcessID = ownProcessID
        self.windowList = windowList
        self.windowNumberReader = windowNumberReader
        self.windowServerNumbers = windowServerNumbers
        self.elementFrameReader = elementFrameReader
        self.tabGroupTokenReader = tabGroupTokenReader
        self.processBundleIdentifier = processBundleIdentifier
        self.framesFactory = framesFactory
        self.titleBarTapFactory = titleBarTapFactory
        self.scheduleRetry = scheduleRetry
        self.trustProbe = trustProbe
        self.spaceTable = spaceTable
        self.existingSpacesTable = existingSpacesTable
        self.now = now
        self.workspaceNotifications = workspaceNotifications
        self.writeRetrySleep = writeRetrySleep
        LiveWindowGateway.active = self
        activeAppObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            let activated = notification.userInfo?[
                NSWorkspace.applicationUserInfoKey
            ] as? NSRunningApplication
            self?.retargetFocusObserver(to: activated)
            if let pid = activated?.processIdentifier {
                self?.appActivated(pid: pid)
            }
        }
        appTerminationObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            let terminated = notification.userInfo?[
                NSWorkspace.applicationUserInfoKey
            ] as? NSRunningApplication
            guard let pid = terminated?.processIdentifier else { return }
            self?.appTerminated(pid: pid)
        }
        spaceChangeObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // One main-queue hop: the notification can arrive while the
            // window server is still committing the switch, and the
            // Space table must answer with the newly visible Space.
            DispatchQueue.main.async {
                self?.spaceDidChange()
            }
        }
        // An app that launches after the birth subscription still gets
        // its app element observed, so its first window fires like any
        // other birth. Tiled's own pid is skipped by the same
        // `subscribeCreations` guard the running-app pass uses.
        appLaunchObserver = workspaceNotifications.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            let launched = notification.userInfo?[
                NSWorkspace.applicationUserInfoKey
            ] as? NSRunningApplication
            guard let pid = launched?.processIdentifier else { return }
            self?.appLaunched(pid: pid)
        }
    }

    deinit {
        if let activeAppObserver {
            workspaceNotifications.removeObserver(activeAppObserver)
        }
        if let appTerminationObserver {
            workspaceNotifications.removeObserver(appTerminationObserver)
        }
        if let spaceChangeObserver {
            workspaceNotifications.removeObserver(spaceChangeObserver)
        }
        if let appLaunchObserver {
            workspaceNotifications.removeObserver(appLaunchObserver)
        }
        releaseFocusObserver()
        tearDownTitleBarTap()
    }

    // MARK: WindowGateway

    func focusedWindow() -> WindowHandle? {
        focusMemo.resolve(now: now()) {
            if let testFocusedWindow {
                return testFocusedWindow()
            }
            if let testFocusedAXWindow {
                guard let (element, pid) = testFocusedAXWindow() else {
                    return nil
                }
                return handle(for: element, pid: pid)
            }
            guard let (element, pid) = self.focusedAXWindow() else {
                return nil
            }
            return handle(for: element, pid: pid)
        }
    }

    /// Test seam: supplies the focus answer in place of the system-wide
    /// read. Production never calls this.
    func setTestFocusedWindow(_ read: (() -> WindowHandle?)?) {
        testFocusedWindow = read
    }

    /// Test seam: supplies the system-wide focused element and pid, so
    /// `handle(for:)` runs exactly as production's focus read drives it.
    /// Production never calls this.
    func setTestFocusedAXWindow(
        _ read: (() -> (element: AXUIElement, pid: pid_t)?)?
    ) {
        testFocusedAXWindow = read
    }

    func frame(of handle: WindowHandle) -> CGRect? {
        guard let frames = bindings[handle]?.frames else { return nil }
        guard let frame = frames.frame() else { return nil }
        bindings[handle]?.lastFrame = frame
        return frame
    }

    /// Writes the position and size as one retrying pair, then restores
    /// the origin if the position landed and the size did not. The calls
    /// live behind `WindowFrames`, so a fake can model position-landed /
    /// size-refused and silent-ignore without a live app.
    ///
    /// Position is written BEFORE size: AX size-sets anchor the window's
    /// top-left at its *current* position, so sizing first can push a bottom
    /// window past the screen bottom, where AppKit silently clamps the height
    /// and the later position write can't undo it. Anchoring at the target
    /// top-left (always inside the visible frame) never clamps.
    @discardableResult
    func setFrame(_ handle: WindowHandle, to frame: CGRect) -> Bool {
        guard let frames = bindings[handle]?.frames else { return false }
        // The pair can part-apply: a position write that lands followed by
        // a permanently refused size leaves the window moved at its old
        // size. Remember the top-left before writing, so the failure path
        // can put the window back; the README promises a refusing app's
        // window is left alone, not half-moved with state believing
        // nothing happened.
        let previousTopLeft = frames.topLeft()
        var positionLanded = false

        // The write pair retries as a unit: position writes are idempotent,
        // so a retry after a partial application (position landed, size hit
        // a busy app) just rewrites both, never a half-moved window. A
        // refused position stops before the size: sizing at the old origin
        // would half-apply the write in the other direction.
        var lastError: AXError = .success
        let error = AXWrite.retrying(
            operation: {
                // AX's position attribute is the top-left corner, so hand
                // it frame.maxY: passing the AppKit frame's bottom-left
                // origin (frame.origin) lands every window a full height
                // too low, pushing bottom-row tiles off the screen.
                let positionResult = frames.setTopLeft(
                    CGPoint(x: frame.minX, y: frame.maxY))
                guard positionResult == .success else {
                    lastError = positionResult
                    return lastError
                }
                positionLanded = true
                let sizeResult = frames.setSize(frame.size)
                guard sizeResult == .success else {
                    lastError = sizeResult
                    return lastError
                }
                return .success
            },
            sleep: writeRetrySleep)
        if AXWrite.needsPositionRestore(
            positionLanded: positionLanded, failed: error != nil),
            let previousTopLeft
        {
            // Best effort: if even the position write is refused, the
            // window is where the app left it and the refusal is still
            // reported, so screen and state agree on the outcome.
            _ = frames.setTopLeft(previousTopLeft)
        }
        if let error, ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog("Tiled: setFrame failed after retries (error %d)", error.rawValue)
        }
        return error == nil
    }

    /// Drops a confirmed-gone handle: its whole binding and its
    /// observation-token entry. The shared observer outlives any one
    /// window and only goes when the pid's last handle does.
    func release(_ handle: WindowHandle) {
        release(handle, invalidatingFocusMemo: true)
    }

    /// The shared release body. `invalidatingFocusMemo` is false for the
    /// focus-only prune: it runs inside `focusedWindow()`'s memoized
    /// resolution, which owns the memo and writes the fresh answer when
    /// it returns, so touching the memo there would be an overlapping
    /// access to the same value.
    private func release(_ handle: WindowHandle, invalidatingFocusMemo: Bool) {
        observationRetryAttempts[handle] = nil
        observationRetryPending.remove(handle)
        guard
            let binding = dropBinding(
                handle, invalidatingFocusMemo: invalidatingFocusMemo)
        else { return }
        if let key = binding.observedKey {
            registry.forget(key: key)
            // A creation subscription keeps the pid's observer alive past
            // its last window, but the released element's three
            // notifications would keep it (and its now-closed window)
            // retained for the whole process. Best effort: the element may
            // already be gone.
            if let element = binding.element, let observer = observers[binding.pid] {
                removeChanges(on: observer, element: element)
            }
        }
        if !bindings.values.contains(where: { $0.pid == binding.pid }) {
            // A birth subscription outlives any one window: the app is
            // still running, and its next window must still fire. Only
            // an app quit (see `appTerminated`) retires the observer.
            if creationHandler == nil {
                pruneObserver(for: binding.pid)
            }
        }
    }

    /// Removes one handle's binding and every index derived from it,
    /// without touching the pid's shared observer. `release` and
    /// `appTerminated` own the observer lifetime; keeping the removal
    /// here means an app-quit drop can clear all of a pid's bindings
    /// without a per-handle last-binding check (and so without a second
    /// prune of the same pid).
    @discardableResult
    private func dropBinding(
        _ handle: WindowHandle, invalidatingFocusMemo: Bool = true
    ) -> WindowBinding? {
        guard let binding = bindings.removeValue(forKey: handle) else {
            return nil
        }
        livenessCache.forget(handle)
        if invalidatingFocusMemo { focusMemo.invalidate(handle) }
        if let key = binding.observedKey, tokenIndex[key] == handle {
            tokenIndex[key] = nil
        }
        return binding
    }

    /// Test seam: registers a handle with a scripted AXUIElement token and
    /// frame source, so the observation and frame wiring run without a
    /// live `AXUIElement` or an Accessibility grant. Production never
    /// calls this; a test window normally has no AX element, so liveness,
    /// focus, and raise are outside this seam. The binding-lifetime tests
    /// pass an element proxy to exercise the stale-binding prune.
    @discardableResult
    func registerTestWindow(
        pid: pid_t, token: UInt, frames: WindowFrames,
        element: AXUIElement? = nil
    ) -> WindowHandle {
        let handle = WindowHandle(id: nextHandleID)
        nextHandleID += 1
        bindings[handle] = WindowBinding(
            element: element, pid: pid, frames: frames, token: token)
        return handle
    }

    /// Test seam: apply the adoption update the live `handle(for:)` path
    /// performs, without a live AXUIElement.
    func adoptTestWindow(
        _ handle: WindowHandle, token: UInt, frames: WindowFrames,
        element: AXUIElement? = nil
    ) {
        guard let pid = bindings[handle]?.pid else { return }
        adopt(handle, element: element, token: token, frames: frames, pid: pid)
    }

    /// An app quit. Its windows are gone: drop every binding for the pid
    /// and every index derived from it, then retire the pid's shared
    /// observer and birth bookkeeping. Observed bindings go too: a window
    /// that was tiled, then untiled, has no record for the controller's
    /// death pass to release, and the app will never focus again, so
    /// nothing else would ever drop it. The controller's prune still
    /// releases the tiled records (liveness reads dead with no binding
    /// left), and undo skips a dead handle by itself. One prune for the
    /// whole pid, after the drop, so no per-handle release prunes twice.
    func appTerminated(pid: pid_t) {
        if pid == focusObserverPID { releaseFocusObserver() }
        let handles = Array(bindings.filter({ $0.value.pid == pid }).keys)
        for handle in handles {
            observationRetryAttempts[handle] = nil
            observationRetryPending.remove(handle)
            dropBinding(handle)
        }
        pruneObserver(for: pid)
        // The controller owns the records: tell it before anything else
        // looks, so a quitting app's tiled slots free on the notification
        // instead of waiting for the next prune sweep. The bindings are
        // already dropped, so the handles name records, not live seams.
        appTerminationHandler?(pid, handles)
    }

    func observeAppTerminations(
        _ onTerminated: @escaping (pid_t, [WindowHandle]) -> Void
    ) {
        appTerminationHandler = onTerminated
    }

    func liveness(of handle: WindowHandle) -> Liveness {
        guard let binding = bindings[handle], let element = binding.element else {
            livenessCache.forget(handle)
            return .dead
        }
        let stamp = now()
        if livenessCache.isAlive(handle, at: stamp) {
            return .alive
        }
        let pid = binding.pid
        var value: CFTypeRef?
        let probeError = AXUIElementCopyAttributeValue(
            element, kAXPositionAttribute as CFString, &value)
        // The frame read alongside a successful probe is the death match's
        // one chance to catch up with a window nothing else re-reads (move
        // notifications can fail to register, and a user drag or a sleep
        // rescale then moves it): the baseline must not keep the frame the
        // window left behind. Reuse the position the probe already read:
        // reading it again would double the successful probe's AX cost.
        let probedFrame = probeError == .success
            ? Self.frame(of: element, positionValue: value) : nil
        let processAlive = Self.processExists(pid)
        var appAnswer = Self.AppWindowAnswer(
            appWindowsError: .success, listedFrames: [], processAlive: processAlive,
            identityListed: false, identityFrame: nil)
        if probeError != .success {
            // The probe failed — but a failure can be a transient. Across a
            // lid close/open, window-level probes fail (.invalidUIElement on
            // held refs, .attributeUnsupported on fresh refs) for LIVE
            // windows; the app element keeps answering and still lists them.
            // Death is therefore confirmed against the app's own window
            // list, never from the window probe alone. Which is also why the
            // owning process gets a vote: a process that no longer exists
            // owns no live windows, and its AX answers (.cannotComplete) are
            // not a maybe.
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, Self.messagingTimeout)
            var listRef: CFTypeRef?
            let listError = AXUIElementCopyAttributeValue(
                app, kAXWindowsAttribute as CFString, &listRef)
            let list = listRef as? [AXUIElement] ?? []
            // The app's fresh list naming our own element is the primary
            // membership signal: a frame that moved or rescaled during
            // sleep is still the window the app lists, not absence.
            // Geometry stays the fallback, because after a display
            // teardown a held element stops comparing equal.
            let identityIndex = list.firstIndex { CFEqual($0, element) }
            // Frames only matter where the failed handle has a baseline to
            // compare them against; the count of listed windows still
            // decides absence. The fan-out is bounded by time, not by a
            // count: every read is a synchronous main-thread round trip
            // bounded only by its own messaging timeout, so a hung app's
            // reads each cost that timeout, while a responsive app answers
            // its whole list in microseconds — which is what lets the death
            // standard still prove an absence instead of parking the slot
            // as an unprunable "unknown". The listed elements are fresh
            // from the app, so the timeout applied to the held element at
            // registration does not cover them; each must be bounded
            // before its read or one hung attribute read outlasts the
            // whole budget.
            let (listedFrames, identityFrame) = Self.listedFrameAnswers(
                count: list.count, identityIndex: identityIndex,
                baseline: binding.lastFrame, now: now,
                read: { index in
                    let listed = list[index]
                    Self.applyMessagingTimeout(listed)
                    return Self.frame(of: listed)
                })
            appAnswer = Self.AppWindowAnswer(
                appWindowsError: listError, listedFrames: listedFrames,
                processAlive: processAlive, identityListed: identityIndex != nil,
                identityFrame: identityFrame)
        }
        let pass = Self.livenessPass(
            probe: Self.LivenessProbe(error: probeError, frame: probedFrame),
            baseline: binding.lastFrame, appAnswer: appAnswer)
        if let refreshed = pass.baseline {
            bindings[handle]?.lastFrame = refreshed
        }
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog(
                "Tiled: [DEBUG-lv] win handle %ld probe=%d appList err=%d count=%ld identity=%d processAlive=%d → %@",
                handle.id, probeError.rawValue, appAnswer.appWindowsError.rawValue,
                appAnswer.listedFrames.count, appAnswer.identityListed ? 1 : 0,
                processAlive ? 1 : 0,
                pass.verdict == .alive ? "alive" : pass.verdict == .dead ? "dead" : "unknown")
        }
        // A dead verdict is not a retirement. The controller confirms it
        // across `deathConfirmation`, precisely so a transient (a lid
        // close where window probes fail for live windows) can recover on
        // the next probe. Retiring the element here would make the next
        // call return `.dead` without probing and collapse the
        // confirmation window to a single tick. The element stays until
        // the controller confirms and forgets the window, which is when
        // `release` runs and the slot actually frees.
        livenessCache.record(pass.verdict, for: handle, at: stamp)
        return pass.verdict
    }

    /// One window's presence in the window server's own list, which is
    /// outside Accessibility and therefore outside every reading a display
    /// teardown corrupts. A teardown relocates and rescales a live window's
    /// element, so the app's window list can stop matching it, but the
    /// window itself stays in the server's list; a close removes it there
    /// at once. That is what makes an absence read here conclusive without
    /// waiting out the confirmation window. The listing is read fresh per
    /// call: the question is about now, and a close is rare enough that
    /// one server read per death report costs nothing.
    func windowServerListing(of handle: WindowHandle) -> Bool? {
        guard let number = bindings[handle]?.windowNumber else { return nil }
        guard let listed = windowServerNumbers() else { return nil }
        return listed.contains(number)
    }

    /// Raw answers for one window's liveness observation, gathered by the
    /// adapter and judged purely by `livenessPass` so the death standard
    /// and the frame-baseline refresh are testable without AX.
    struct LivenessProbe {
        /// The per-window position-probe error.
        var error: AXError
        /// The frame read when the probe answered; nil when the probe
        /// failed or the frame would not read.
        var frame: CGRect?
    }

    /// What one owning app answered about its windows.
    struct AppWindowAnswer {
        /// The app element's window-list read.
        var appWindowsError: AXError
        /// One entry per listed window, in order: its frame, or nil when
        /// that frame would not read (membership stays undeterminable).
        var listedFrames: [CGRect?]
        /// Whether the owning process still exists.
        var processAlive: Bool
        /// Whether the app's fresh list contains the probed window's own
        /// element: the app still names this exact window, wherever its
        /// frame moved. Death confirmation is geometric, so this is an
        /// additional membership signal, never a replacement.
        var identityListed: Bool
        /// The probed window's frame as the app's list reports it, when
        /// the list contains it and its frame reads. Refreshes the
        /// baseline after a move.
        var identityFrame: CGRect?
    }

    /// How long one failed probe may spend reading the owning app's listed
    /// frames, in total. Each read is two synchronous attributes bounded
    /// only by its own messaging timeout, and a hung app's reads each take
    /// that timeout; a responsive app answers every listed window in
    /// microseconds. The budget bounds the pathological case without
    /// giving up the complete list the death standard needs to prove an
    /// absence: a count cap would turn every closed window of a busy app
    /// into an "unknown" that never prunes and keeps its slot forever.
    static let listedFrameReadBudget: TimeInterval = 1.0

    /// The frames one failed probe reads from the app's window list: one
    /// entry per listed window, in list order. A window the app's list
    /// names by identity needs no geometry for membership, so only its own
    /// frame is read, for the baseline refresh. Otherwise the list is read
    /// in order until the budget is spent; the unread rest stay `nil` —
    /// undeterminable, never the "read and did not match" that proves
    /// absence. No baseline means no comparison to make, so nothing is
    /// read. `now` and `read` are the seam: a test spends the budget
    /// without a hung app.
    static func listedFrameAnswers(
        count: Int, identityIndex: Int?, baseline: CGRect?, now: () -> Date,
        read: (Int) -> CGRect?
    ) -> (listedFrames: [CGRect?], identityFrame: CGRect?) {
        guard baseline != nil, count > 0 else { return ([], nil) }
        var frames = [CGRect?](repeating: nil, count: count)
        if let identityIndex, frames.indices.contains(identityIndex) {
            let frame = read(identityIndex)
            frames[identityIndex] = frame
            return (frames, frame)
        }
        let deadline = now().addingTimeInterval(Self.listedFrameReadBudget)
        for index in 0..<count {
            frames[index] = read(index)
            // A read that took the timeout is the signal to stop: the rest
            // of the list would cost the same silence again.
            if now() >= deadline { break }
        }
        return (frames, nil)
    }

    /// One window's liveness pass assembled from its raw answers. A
    /// successful probe is alive and refreshes the frame baseline; a
    /// failed probe is judged against its app's answer. Returns the
    /// verdict and the baseline to cache. Pure, so the assembly and the
    /// baseline rules are testable without AX.
    static func livenessPass(
        probe: LivenessProbe, baseline: CGRect?, appAnswer: AppWindowAnswer
    ) -> (verdict: Liveness, baseline: CGRect?) {
        if probe.error == .success {
            // A successful probe refreshes the baseline: it is the only
            // chance to track a window nothing reads, and a frame that
            // will not read keeps the old baseline — a maybe, never a
            // reset to nothing.
            return (.alive, probe.frame ?? baseline)
        }
        let match = appWindowMatch(
            baseline: baseline, listedFrames: appAnswer.listedFrames,
            identityListed: appAnswer.identityListed)
        let verdict = Self.liveness(
            probeError: probe.error, appWindowsError: appAnswer.appWindowsError,
            appWindowMatch: match, processAlive: appAnswer.processAlive)
        // The app still lists the window: refresh the baseline to where
        // the app reports it, so the next comparison does not judge
        // against the frame the window left.
        return (verdict, appAnswer.identityFrame ?? baseline)
    }

    /// Whether the app's window list contains the probed window, from its
    /// last-read baseline and the app's listed frames. A listed window is
    /// membership even at a moved or rescaled frame: `identityListed`
    /// (the app's fresh list naming the window's own element) matches
    /// outright. Otherwise geometry decides: a listed frame close to the
    /// baseline is a match; the app answering with a complete list and no
    /// match means absent; an unreadable listed frame, or no baseline
    /// read yet, is a maybe. Never identity alone for absence — after a
    /// display teardown a held element stops comparing equal, so a false
    /// negative there falls through to geometry, not death.
    static func appWindowMatch(
        baseline: CGRect?, listedFrames: [CGRect?], identityListed: Bool
    ) -> Bool? {
        if identityListed { return true }
        guard let baseline else { return nil }
        let readFrames = listedFrames.compactMap { $0 }
        if readFrames.contains(where: { Self.framesClose($0, baseline) }) {
            return true
        }
        if listedFrames.isEmpty || readFrames.count == listedFrames.count {
            // Every listed frame read and none matched (or the app lists
            // nothing at all): the window is really gone.
            return false
        }
        // Some listed frames unreadable: undeterminable — a maybe.
        return nil
    }

    /// Drops a pid's shared observer once nothing is left to observe:
    /// the runloop source comes off the main runloop and the registry
    /// forgets which pids and element keys it was serving. The observer's
    /// elements are already gone by the time this runs (that is the
    /// condition), so there is no notification left to unregister: what
    /// would leak is the observer object and its runloop source, which
    /// the runloop retains forever once added.
    private func pruneObserver(for pid: pid_t) {
        let keys = registry.forget(pid: pid)
        creationAppElements[pid] = nil
        creationSeenTokens[pid] = nil
        creationRetryAttempts[pid] = nil
        creationRetryPending.remove(pid)
        guard let observer = observers[pid] else { return }
        observerDriver.removeRunLoopSource(observer)
        observers[pid] = nil
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog("Tiled: [DEBUG-obs] pruned observer for pid %d (%d keys)",
                  pid, keys.count)
        }
    }

    /// Frames within a point of each other: the cached last-read frame
    /// and a fresh read of the same window differ only by rounding. The
    /// point is inclusive: exactly one point of drift is still the same
    /// window, and an exclusive comparison untiled live windows whose
    /// app rounded a single edge.
    private static let framesCloseTolerance: CGFloat = 1

    /// Whether two frames of the same window differ by no more than
    /// `framesCloseTolerance` on every edge.
    private static func framesClose(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= Self.framesCloseTolerance
            && abs(a.minY - b.minY) <= Self.framesCloseTolerance
            && abs(a.width - b.width) <= Self.framesCloseTolerance
            && abs(a.height - b.height) <= Self.framesCloseTolerance
    }

    /// Churn matches within two points: rounding, plus a point of
    /// allowance for the nudge a display change or Dock shift lands
    /// between the baseline read and the newborn read. A genuinely
    /// different window differs by tens of points (cascade offsets), so
    /// the extra point buys jitter tolerance without buying false
    /// adoptions.
    private static let churnTolerance: CGFloat = 2

    private static func churnFramesClose(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= churnTolerance
            && abs(a.minY - b.minY) <= churnTolerance
            && abs(a.width - b.width) <= churnTolerance
            && abs(a.height - b.height) <= churnTolerance
    }

    /// The largest height a tab bar plus one character line can add.
    /// Terminal's tab bar is system-sized; 80pt leaves room for a large
    /// font while keeping a general resize from reading as a tab change.
    private static let tabBarHeightAllowance: CGFloat = 80
    /// A tab-bar change never moves the window's screen top-left; the
    /// width may absorb the app's character-cell rounding.
    private static let tabBarWidthTolerance: CGFloat = 8

    /// Whether `new` is `old` with a tab bar appearing or disappearing:
    /// the same screen top-left, nearly the same width, and a small
    /// height change. Terminal represents each tab as its own window and
    /// shows one at a time, so opening the first tab reveals a new window
    /// with a new window-server id and grows it for the tab bar. The id
    /// and frame both change; only this shape identifies the same
    /// terminal window. The caller must have proved the held element
    /// stale, so a live window that merely moved its top edge never
    /// matches.
    static func framesFormTabBarChange(_ old: CGRect, _ new: CGRect) -> Bool {
        guard abs(new.minX - old.minX) <= churnTolerance,
            abs(new.maxY - old.maxY) <= churnTolerance,
            abs(new.width - old.width) <= tabBarWidthTolerance
        else { return false }
        let delta = abs(new.height - old.height)
        return delta > churnTolerance && delta <= tabBarHeightAllowance
    }

    func observe(
        _ handle: WindowHandle, onChange: @escaping () -> Void,
        onDestroyed: @escaping () -> Void
    ) {
        guard let binding = bindings[handle] else { return }
        let pid = binding.pid
        let token = binding.token
        bindings[handle]?.changeHandler = onChange
        bindings[handle]?.destructionHandler = onDestroyed
        // The death check confirms absence geometrically (the app answers
        // and no listed frame matches the last read frame), so it needs a
        // baseline even for a window whose frame was never read: a
        // destroy notification can arrive before any move or resize tick.
        if binding.lastFrame == nil {
            _ = frame(of: handle)
        }
        bindings[handle]?.observedKey = token
        tokenIndex[token] = handle
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog("Tiled: [DEBUG-obs] observe win%d pid=%d key=%lu observed=%d",
                  handle.id, pid, token, registry.isObserved(key: token) ? 1 : 0)
        }
        switch registry.begin(key: token, pid: pid) {
        case .skip:
            return

        case .createObserver:
            let result = observerDriver.createObserver(
                pid: pid,
                onNotification: { [weak self] notification, token in
                    self?.handleAXNotification(
                        notification: notification, token: token)
                })
            guard result.status == .success, let newObserver = result.observer
            else {
                registry.finish(
                    key: token, pid: pid, outcome: .observerUnavailable)
                NSLog(
                    "tiled: AXObserverCreate failed for pid %d (%d)", pid,
                    result.status.rawValue)
                scheduleObservationRetry(for: handle)
                return
            }
            observers[pid] = newObserver
            observerDriver.addRunLoopSource(newObserver)
            registerChanges(
                on: newObserver, element: bindings[handle]?.element, pid: pid,
                key: token)
            noteObservationOutcome(handle, token: token)

        case .register:
            guard let observer = observers[pid] else {
                // The registry believed this pid had an observer and the
                // object is gone: forget the belief so the next attempt
                // creates one instead of failing here forever.
                registry.finish(
                    key: token, pid: pid, outcome: .observerUnavailable)
                scheduleObservationRetry(for: handle)
                return
            }
            registerChanges(
                on: observer, element: bindings[handle]?.element, pid: pid, key: token)
            noteObservationOutcome(handle, token: token)
        }
    }

    /// Clears a window's retry budget on a landed registration; otherwise
    /// schedules the next bounded attempt.
    private func noteObservationOutcome(_ handle: WindowHandle, token: UInt) {
        if registry.isObserved(key: token) {
            observationRetryAttempts[handle] = nil
            observationRetryPending.remove(handle)
        } else {
            scheduleObservationRetry(for: handle)
        }
    }

    /// Retries one window's notification registration on the same bounded
    /// cadence as a failed birth subscription. A retry that fires after
    /// the handle is released does nothing.
    private func scheduleObservationRetry(for handle: WindowHandle) {
        guard trustProbe(), !observationRetryPending.contains(handle),
            bindings[handle] != nil
        else { return }
        let attempt = observationRetryAttempts[handle, default: 0]
        guard attempt < Self.creationRetryDelays.count else { return }
        observationRetryAttempts[handle] = attempt + 1
        observationRetryPending.insert(handle)
        scheduleRetry(Self.creationRetryDelays[attempt]) { [weak self] in
            guard let self, self.observationRetryPending.remove(handle) != nil,
                let binding = self.bindings[handle]
            else { return }
            self.observe(
                handle,
                onChange: binding.changeHandler ?? {},
                onDestroyed: binding.destructionHandler ?? {})
        }
    }

    /// Removes the three window notifications from an element the identity
    /// churn left behind. Best effort: the element may already be gone, and
    /// a failed removal leaves nothing worse than the registration this
    /// call exists to drop.
    private func removeChanges(on observer: AXObserverHandle, element: AXUIElement) {
        for name in [
            kAXWindowResizedNotification, kAXWindowMovedNotification,
            kAXUIElementDestroyedNotification,
        ] {
            _ = observerDriver.removeNotification(
                name, from: observer, element: element)
        }
    }

    /// Registers the resize and move notifications for one element, then
    /// reports how the attempt ended. Only a landed registration is
    /// remembered: a window whose notifications could not be registered
    /// stays retryable, instead of losing drag-resize for the rest of the
    /// session with nothing on screen to say so.
    private func registerChanges(
        on observer: AXObserverHandle, element: AXUIElement?, pid: pid_t,
        key: UInt
    ) {
        var failure: AXError?
        for name in [
            kAXWindowResizedNotification, kAXWindowMovedNotification,
            kAXUIElementDestroyedNotification,
        ] {
            let status = observerDriver.addNotification(
                name, to: observer, element: element)
            if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
                NSLog("Tiled: [DEBUG-obs] add %@ on pid %d (%d)", name as String, pid, status.rawValue)
            }
            if !ObservationRegistry.addSucceeded(status) {
                failure = status
                NSLog(
                    "tiled: could not observe %@ on pid %d (%d)", name as String, pid,
                    status.rawValue)
            }
        }
        registry.finish(
            key: key, pid: pid,
            outcome: failure == nil ? .registered : .registrationFailed)
    }

    func observeFocusChanges(_ onChange: @escaping () -> Void) {
        focusChangeHandler = onChange
        retargetFocusObserver()
    }

    /// One creation subscription for every app: subscribes each running
    /// app's app element now, and future launches via the launch
    /// observer, so a brand-new app's first window fires like any other
    /// birth. Windows already open are only baselined, never reported.
    ///
    /// Tiled's own pid is never subscribed: its Settings/Welcome windows
    /// are Tiled's own UI, not windows for the tiling board (the audited
    /// 440×480 Settings window was being adopted as if it were one). The
    /// skip is subscribe-time, in `subscribeCreations`, so both the
    /// running-app pass and the launch observer share it; with no
    /// observer on the own pid, its creation notifications never arrive.
    ///
    /// Other apps' dialogs and sheets are still reported. The creation
    /// notification names a window, not a role, and a newly created
    /// window of another app is a birth by product rule; filtering
    /// subroles would add an AX role read to every app's first window
    /// and protect nothing the audit found broken.
    func observeWindowCreations(
        _ onCreated: @escaping (WindowHandle, CGRect?) -> Void
    ) {
        creationHandler = onCreated
        for pid in runningProcessIDs() {
            subscribeCreations(for: pid)
        }
    }

    /// A workspace launch report: subscribe the new app's births. Split
    /// out of the notification closure so the own-pid skip is pinned
    /// without a live NSWorkspace launch report.
    func appLaunched(pid: pid_t) {
        guard pid > 0 else { return }
        subscribeCreations(for: pid)
    }

    /// An app became frontmost: the one cheap moment to heal a birth
    /// subscription that failed at launch (the app's AX server was not
    /// answering yet) and ran out of retries. An app whose subscription is
    /// live is a no-op: `subscribeCreations` dedupes through the registry.
    func appActivated(pid: pid_t) {
        guard pid > 0 else { return }
        subscribeCreations(for: pid)
    }

    /// Subscribes one app's app element to window-creation on its shared
    /// observer, reusing the registry: the same begin/finish shape as
    /// `observe`, with the app element in place of a window element and
    /// the creation notification in place of move/resize/destroy. Tiled's
    /// own pid is rejected here, the one place both subscription paths
    /// pass through: the app's own windows are never births.
    ///
    /// A failed attempt schedules a bounded retry (see
    /// `creationRetryDelays`): an app that is still launching often cannot
    /// answer its first AX call, and nothing else would try again.
    private func subscribeCreations(for pid: pid_t) {
        guard creationHandler != nil, pid > 0, pid != ownProcessID() else {
            return
        }
        let appElement = AXUIElementCreateApplication(pid)
        Self.applyMessagingTimeout(appElement)
        let key = UInt(CFHash(appElement))
        // An app whose creation observer is already registered has already
        // been baselined. `observeWindowCreations` is called at launch and
        // again when Accessibility trust arrives; reading every running
        // app's window list before the registry's dedupe repeated the whole
        // launch sweep at exactly the moment the app must become responsive.
        // A missing baseline is the exception: the first sweep's list would
        // not read, so the retry seeds it now even though the registration
        // has nothing to do. Without that, a later creation reports the
        // app's pre-existing windows as births.
        guard registry.needsWork(key: key) || creationSeenTokens[pid] == nil
        else { return }
        seedSeenWindows(pid: pid)
        creationAppElements[pid] = appElement
        switch registry.begin(key: key, pid: pid) {
        case .skip:
            // Registered already (or an attempt is in flight): only the
            // baseline needed work, so there is nothing to retry.
            return
        case .createObserver:
            let result = observerDriver.createObserver(
                pid: pid,
                onNotification: { [weak self] notification, token in
                    self?.handleAXNotification(
                        notification: notification, token: token)
                })
            guard result.status == .success, let newObserver = result.observer
            else {
                registry.finish(
                    key: key, pid: pid, outcome: .observerUnavailable)
                NSLog(
                    "tiled: AXObserverCreate failed for pid %d (%d)", pid,
                    result.status.rawValue)
                scheduleCreationRetry(for: pid)
                return
            }
            observers[pid] = newObserver
            observerDriver.addRunLoopSource(newObserver)
            noteCreationOutcome(
                registerCreations(
                    on: newObserver, appElement: appElement, pid: pid, key: key),
                pid: pid)
        case .register:
            guard let observer = observers[pid] else {
                // The registry believed this pid had an observer and the
                // object is gone: forget the belief so the next attempt
                // creates one instead of failing here forever.
                registry.finish(
                    key: key, pid: pid, outcome: .observerUnavailable)
                scheduleCreationRetry(for: pid)
                return
            }
            noteCreationOutcome(
                registerCreations(
                    on: observer, appElement: appElement, pid: pid, key: key),
                pid: pid)
        }
    }

    /// A landed registration ends the retry sequence; a failed one
    /// schedules the next attempt.
    private func noteCreationOutcome(_ registered: Bool, pid: pid_t) {
        if registered {
            creationRetryAttempts[pid] = nil
            creationRetryPending.remove(pid)
        } else {
            scheduleCreationRetry(for: pid)
        }
    }

    /// Schedules the next birth-subscription retry for `pid` unless one is
    /// already in flight or the bounded sequence is spent. A retry that
    /// fires after the app quit (`pruneObserver` clears the pending mark)
    /// does nothing.
    private func scheduleCreationRetry(for pid: pid_t) {
        // Pre-trust every attempt fails by definition; the grant re-runs
        // the whole sweep (`observeWindowCreations`), so a timer would only
        // repeat the failure against every running app.
        guard trustProbe(), !creationRetryPending.contains(pid) else { return }
        let attempt = creationRetryAttempts[pid, default: 0]
        guard attempt < Self.creationRetryDelays.count else { return }
        creationRetryAttempts[pid] = attempt + 1
        creationRetryPending.insert(pid)
        scheduleRetry(Self.creationRetryDelays[attempt]) { [weak self] in
            guard let self, self.creationRetryPending.remove(pid) != nil else {
                return
            }
            self.subscribeCreations(for: pid)
        }
    }

    /// Registers the creation notification for one app element, then
    /// reports how the attempt ended. Only a landed registration routes
    /// births; a window whose app element could not be registered stays
    /// retryable through the retry timer, the next activation, and the
    /// next subscribe. Returns whether the registration landed.
    private func registerCreations(
        on observer: AXObserverHandle, appElement: AXUIElement?, pid: pid_t,
        key: UInt
    ) -> Bool {
        let status = observerDriver.addNotification(
            kAXWindowCreatedNotification as String, to: observer,
            element: appElement)
        let landed = ObservationRegistry.addSucceeded(status)
        if !landed {
            NSLog(
                "tiled: could not observe window creation on pid %d (%d)",
                pid, status.rawValue)
        }
        registry.finish(
            key: key, pid: pid,
            outcome: landed ? .registered : .registrationFailed)
        return landed
    }

    /// Baselines one app's currently open windows, so only later
    /// creations route to the callback. An unreadable list baselines
    /// nothing: the next notification retries from the same state.
    /// Baselines the app's already-open windows so they are never reported
    /// as births. Reads the list through the injected seam, like every
    /// other list read: the app element is the same one it names.
    private func seedSeenWindows(pid: pid_t) {
        guard let list = windowList(pid) else { return }
        creationSeenTokens[pid, default: []].formUnion(
            list.map { UInt(CFHash($0)) })
    }

    /// Whether a listed element is already managed: its token is
    /// observed, or its identity matches an observed window. Tokens are
    /// hashes, so identity confirms before a handle is reused or issued.
    /// Focus-only bindings — adopted by a focus read, never observed or
    /// given a record — never shadow a birth: the newborn loop reuses
    /// their handle instead. Internal so the rule is pinned without an
    /// Accessibility grant.
    static func isManagedBirth(
        token: UInt, element: AXUIElement,
        observedTokens: Set<UInt>, observedElements: [AXUIElement]
    ) -> Bool {
        if observedTokens.contains(token) { return true }
        return observedElements.contains { CFEqual($0, element) }
    }

    /// The observed handle a newborn element churns from, if any.
    ///
    /// The window server's id is the window's identity: an observed
    /// window of the same pid that names the newborn's id is the same
    /// window under a replaced element, even when the frame moved — a
    /// Terminal tab bar appearing grows the window in the same gesture
    /// that replaces the element. That match is conclusive, so it needs
    /// no frame or app-list evidence.
    ///
    /// Without an id match, the frame rule applies: an observed window
    /// whose last-read frame matches the newborn's, and whose held
    /// element the app no longer lists. That triple is a tab switch
    /// (Terminal replaces its window element on every switch while still
    /// reporting one window), never a new window: the caller adopts
    /// instead of birthing, or every switch forges a second identity for
    /// the tile. A held element the app still lists is a live window (a
    /// Firefox tab tear-off shares the source frame mid-drag), so it
    /// never matches — that window is still a birth. The same stale gate
    /// admits a tab-bar frame change (`framesFormTabBarChange`): Terminal
    /// shows one tab window at a time, and opening the first tab reveals
    /// a new window, with a new id, grown for the tab bar. When the tab
    /// bar is already showing, opening another tab swaps to a sibling tab
    /// window at the same frame with a new id; the shared `AXTabGroup`
    /// token (`tabGroupToken`) identifies that swap. When several
    /// candidates match, the closest frame wins and exact ties break to
    /// the smallest handle id, so the adoption never depends on
    /// Dictionary iteration order. Internal so the rule is pinned
    /// without an Accessibility grant.
    static func churnedHandle(
        frame: CGRect?, windowNumber: CGWindowID? = nil,
        tabGroupToken: UInt? = nil, listed: [AXUIElement],
        candidates: [WindowHandle: WindowBinding]
    ) -> WindowHandle? {
        // The id is conclusive: two windows never share one. Prefer the
        // oldest handle when an earlier fork left two bindings for the
        // same window, so the record-bearing identity is the one kept.
        if let windowNumber {
            let inherited = candidates
                .filter { $0.value.windowNumber == windowNumber }
                .keys
                .sorted(by: { $0.id < $1.id })
                .first
            if let inherited {
                if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
                    NSLog(
                        "Tiled: [DEBUG-churn] id=%u chosen=%d",
                        windowNumber, inherited.id)
                }
                return inherited
            }
        }
        var best: WindowHandle?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for handle in candidates.keys.sorted(by: { $0.id < $1.id }) {
            guard let binding = candidates[handle],
                let held = binding.element,
                let base = binding.lastFrame,
                let frame,
                !listed.contains(where: { CFEqual($0, held) })
            else { continue }
            let sameFrame = Self.churnFramesClose(base, frame)
            let tabChange = Self.framesFormTabBarChange(base, frame)
            let tabGroupMatch =
                tabGroupToken != nil && binding.tabGroupToken == tabGroupToken
            guard sameFrame || tabChange || tabGroupMatch else { continue }
            // Both ids readable and different: a different window, even
            // when it answers at the same frame. A tab-bar change or a
            // shared Terminal tab group token is the exception: Terminal
            // shows one tab window at a time and an open/close swaps in a
            // different visible window with a new server id.
            if !tabChange, !tabGroupMatch, let windowNumber,
                let cachedNumber = binding.windowNumber,
                cachedNumber != windowNumber
            {
                continue
            }
            let distance =
                abs(base.minX - frame.minX) + abs(base.minY - frame.minY)
                + abs(base.width - frame.width)
                + abs(base.height - frame.height)
            if distance < bestDistance {
                bestDistance = distance
                best = handle
            }
        }
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog(
                "Tiled: [DEBUG-churn] frame=%@ candidates=%d chosen=%d",
                frame.map { "\($0)" } ?? "unreadable",
                candidates.count, best?.id ?? -1)
        }
        return best
    }

    /// One window-creation notification. The notification names the
    /// newborn element, so the birth path uses it directly: its frame is
    /// read once and handed to the callback, and the controller records
    /// the newborn at that frame — the only AX work before the adoption is
    /// the read that names the geometry. A delivery that needs the app's
    /// fresh window list (a possible churned identity, or a creation with
    /// no delivered element) falls through to the list diff, which owns
    /// the adoption rule.
    private func windowCreated(pid: pid_t, element: AXUIElement?) {
        guard let handler = creationHandler else { return }
        if let element, deliverBirth(element: element, pid: pid, handler: handler) {
            return
        }
        windowCreatedByListDiff(pid: pid, handler: handler)
    }

    /// The route one creation notification takes on the direct birth path:
    /// the decision half of `deliverBirth`, pure and pinned without AX.
    enum BirthRoute: Equatable {
        /// No readable frame: the list diff drops it as unreadable.
        case unreadable
        /// The delivered element is already bound: report that handle.
        case existing(WindowHandle)
        /// An observed token or identity: already managed, never a birth.
        case alreadyKnown
        /// A close-frame observed window may be its churned identity:
        /// confirm against the app's fresh window list before the report.
        case confirmChurn
        /// A genuine newborn: report it and adopt it at once.
        case birth
    }

    /// Orders the direct path's answers: an already-bound element reports
    /// its handle first (a focus read or an earlier delivery owns it), an
    /// observed token or identity is never a birth, an unreadable frame
    /// drops to the list diff, and only a possible churn pays for the
    /// app's fresh window list. Everything left is a newborn.
    static func birthRoute(
        frame: CGRect?, existing: WindowHandle?, managed: Bool,
        seen: Bool, churnCandidate: Bool
    ) -> BirthRoute {
        if let existing { return .existing(existing) }
        if managed || seen { return .alreadyKnown }
        guard frame != nil else { return .unreadable }
        if churnCandidate { return .confirmChurn }
        return .birth
    }

    /// The direct birth path. The delivered element is read once, and the
    /// route decides whether that read is a report, a drop, or the newborn
    /// the controller adopts immediately. A close-frame observed window of
    /// the same pid is the one ambiguous shape — a churned identity
    /// (Terminal replaces its window element on every tab switch) — so it
    /// returns false and the list diff confirms it; every other birth
    /// hands the frame over for the adoption with no further AX work.
    private func deliverBirth(
        element: AXUIElement, pid: pid_t,
        handler: (WindowHandle, CGRect?) -> Void
    ) -> Bool {
        Self.applyMessagingTimeout(element)
        // The one read before the adoption.
        let frame = Self.frame(of: element)
        // Read once here: the server id is the churn identity that the
        // frame cannot be when a tab bar appears mid-switch, and the
        // creation route below hands it to the list diff.
        let windowNumber = windowNumberReader(element)
        let tabGroupToken = terminalTabGroupToken(of: element, pid: pid)
        if windowNumber != nil {
            // A newborn's first adoption may have cached no id; read the
            // held elements now so the churn match has something to compare.
            refreshWindowNumbers(for: pid)
        }
        let token = UInt(CFHash(element))
        // A focus read may have adopted this window first, and a managed
        // window re-notified reuses its handle: report the existing handle
        // rather than forking a second record for one window.
        let existing = bindings.first(where: {
            $0.value.pid == pid
                && ($0.value.element.map { CFEqual($0, element) } ?? false)
        })?.key
        let observed = bindings.filter {
            $0.value.pid == pid && $0.value.observedKey != nil
        }
        let route = Self.birthRoute(
            frame: frame,
            existing: existing,
            managed: Self.isManagedBirth(
                token: token, element: element,
                observedTokens: Set(observed.values.map(\.token)),
                observedElements: observed.values.compactMap(\.element)),
            seen: creationSeenTokens[pid]?.contains(token) ?? false,
            churnCandidate: Self.hasChurnCandidate(
                frame: frame, windowNumber: windowNumber,
                tabGroupToken: tabGroupToken, pid: pid,
                bindings: bindings))
        switch route {
        case .unreadable, .confirmChurn:
            return false
        case .existing(let handle):
            handler(handle, frame)
            return true
        case .alreadyKnown:
            return true
        case .birth:
            guard let frame else { return false }
            creationSeenTokens[pid, default: []].insert(token)
            let handle = WindowHandle(id: nextHandleID)
            nextHandleID += 1
            let frames = framesFactory(element)
            bindings[handle] = WindowBinding(pid: pid, frames: frames, token: token)
            adopt(handle, element: element, token: token, frames: frames, pid: pid)
            if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
                NSLog(
                    "Tiled: [DEBUG-birth] pid=%d route=direct newborn=1 frame=%@",
                    pid, "\(frame)")
            }
            handler(handle, frame)
            return true
        }
    }

    /// Whether an observed window of `pid` could be the newborn's churned
    /// identity: the same window server id, a matching Terminal tab group
    /// token, a held element plus a last-read frame within the churn
    /// tolerance, or a tab-bar frame change (Terminal's tab-window swap).
    /// The app-list half of `churnedHandle` is deliberately left out —
    /// this is the cheap pre-filter that decides whether paying that read
    /// is necessary, so it must be a superset of what `churnedHandle` can
    /// adopt from.
    static func hasChurnCandidate(
        frame: CGRect?, windowNumber: CGWindowID? = nil,
        tabGroupToken: UInt? = nil, pid: pid_t,
        bindings: [WindowHandle: WindowBinding]
    ) -> Bool {
        bindings.values.contains {
            guard $0.pid == pid, $0.observedKey != nil, $0.element != nil
            else { return false }
            if Self.sameWindowNumber($0.windowNumber, windowNumber) {
                return true
            }
            if let tabGroupToken, $0.tabGroupToken == tabGroupToken {
                return true
            }
            guard let frame, let lastFrame = $0.lastFrame else { return false }
            // A tab-bar change carries a new server id: Terminal swaps
            // the visible tab window. It is a churn candidate anyway.
            if Self.framesFormTabBarChange(lastFrame, frame) {
                return true
            }
            // Both ids readable and different: a different window, even
            // when it answers at the same frame.
            if let windowNumber, let cachedNumber = $0.windowNumber,
                cachedNumber != windowNumber
            {
                return false
            }
            return Self.churnFramesClose(lastFrame, frame)
        }
    }

    /// Two readable window-server ids are the same window exactly when
    /// they are equal. A nil on either side proves nothing.
    private static func sameWindowNumber(
        _ lhs: CGWindowID?, _ rhs: CGWindowID?
    ) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs == rhs
    }

    /// One window-creation notification for `pid`, resolved by diffing the
    /// app's window list against its observed bindings and baseline: the
    /// fallback for a creation with no delivered element and the
    /// confirmation half of the churn rule. Routes each genuine newborn to
    /// the birth callback. Dead-on-arrival windows are dropped before the
    /// callback, never reported.
    private func windowCreatedByListDiff(
        pid: pid_t, handler: (WindowHandle, CGRect?) -> Void
    ) {
        guard let listed = windowList(pid) else { return }
        // A focus read adopts a window before its creation notification
        // is processed; that focus-only binding (never observed, never
        // given a record) must not shadow the birth the way a managed
        // window's does.
        var observedBindings = bindings.filter {
            $0.value.pid == pid && $0.value.observedKey != nil
        }
        let observedTokens = Set(observedBindings.values.map(\.token))
        let observedElements = observedBindings.values.compactMap(\.element)
        var seen = creationSeenTokens[pid] ?? []
        var newborns:
            [(
                element: AXUIElement, frame: CGRect?, number: CGWindowID?,
                tabGroupToken: UInt?
            )] = []
        for element in listed {
            let token = UInt(CFHash(element))
            guard
                !Self.isManagedBirth(
                    token: token, element: element,
                    observedTokens: observedTokens,
                    observedElements: observedElements),
                !seen.contains(token)
            else { continue }
            seen.insert(token)
            // The one frame read this element gets: the churn match and the
            // callback both use it, so the list diff never reads twice. The
            // element is fresh from the app's list, so bound it first: the
            // read budget's clock only advances at a read's return, and an
            // unbounded attribute read would block ~6 s per listed window.
            Self.applyMessagingTimeout(element)
            newborns.append(
                (
                    element, Self.frame(of: element),
                    windowNumberReader(element),
                    terminalTabGroupToken(of: element, pid: pid)
                ))
        }
        creationSeenTokens[pid] = seen
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1", !newborns.isEmpty {
            let frames = newborns.map { $0.frame.map { "\($0)" } ?? "unreadable" }
            let numbers = newborns.map { $0.number.map { "\($0)" } ?? "?" }
            NSLog(
                "Tiled: [DEBUG-birth] pid=%d listed=%d observed=%d newborn=%d frames=%@ numbers=%@",
                pid, listed.count, observedBindings.count, newborns.count,
                frames.joined(separator: "; "), numbers.joined(separator: "; "))
        }
        if newborns.contains(where: { $0.number != nil }) {
            // The candidates' ids may have been unreadable at their first
            // adoption; read them now so a moved-frame churn can match.
            refreshWindowNumbers(for: pid)
            observedBindings = bindings.filter {
                $0.value.pid == pid && $0.value.observedKey != nil
            }
        }
        for (element, newbornFrame, newbornNumber, newbornTabGroupToken) in newborns {
            // A focus read may have adopted this window first: reuse that
            // handle so focus and birth share one identity instead of
            // forking a second record for the same window. A managed
            // window re-notified this way reuses its handle too, and the
            // birth callback's duplicate delivery drops it.
            var existing = bindings.first(where: {
                $0.value.pid == pid
                    && ($0.value.element.map { CFEqual($0, element) } ?? false)
            })?.key
            if existing == nil {
                // Tab churn: the same on-screen window under a new
                // identity adopts its observed handle, never births. The
                // server id recognizes it even when a tab bar appearing
                // grew the frame in the same gesture; Terminal's shared
                // tab group token recognizes a sibling tab window at the
                // same frame with a new server id.
                existing = Self.churnedHandle(
                    frame: newbornFrame, windowNumber: newbornNumber,
                    tabGroupToken: newbornTabGroupToken,
                    listed: listed, candidates: observedBindings)
            }
            if let existing {
                let token = UInt(CFHash(element))
                let frames = framesFactory(element)
                adopt(
                    existing, element: element, token: token,
                    frames: frames, pid: pid)
                guard
                    liveness(of: existing) != .dead,
                    frame(of: existing) != nil
                else {
                    release(existing)
                    continue
                }
                handler(existing, newbornFrame)
                continue
            }
            let handle = WindowHandle(id: nextHandleID)
            nextHandleID += 1
            let token = UInt(CFHash(element))
            let frames = framesFactory(element)
            bindings[handle] = WindowBinding(
                pid: pid, frames: frames, token: token)
            adopt(handle, element: element, token: token, frames: frames, pid: pid)
            guard liveness(of: handle) != .dead, frame(of: handle) != nil else {
                release(handle)
                continue
            }
            handler(handle, newbornFrame)
        }
    }

    func activeSpace(on display: CGDirectDisplayID) -> SpaceID? {
        guard display != 0 else { return nil }
        refreshSpaceCacheIfNeeded()
        return spaceCache[display]
    }

    func observeSpaceChanges(_ onChange: @escaping () -> Void) {
        spaceChangeHandler = onChange
    }

    /// Drops the cached Space table and tells the canvas layer to rebuild.
    /// The workspace notification calls this after one main-queue hop;
    /// tests call it directly, so the invalidation is pinned without
    /// posting a real notification.
    func spaceDidChange() {
        spaceCacheStamp = nil
        existingSpacesStamp = nil
        spaceChangeHandler?()
    }

    /// Cache lifetime for the Space table. Long enough to collapse a
    /// menu build's repeated per-row lookups, short enough that a Space
    /// the workspace notification missed cannot misdirect a hotkey.
    private static let spaceCacheLifetime: TimeInterval = 0.1

    /// Cache lifetime for the full Space inventory: it is consulted by the
    /// vanished-canvas prune, and five seconds bounds how long a deleted
    /// Space's canvas can outlive it. A Space switch invalidates it
    /// immediately (see `spaceDidChange`), so a Space created in Mission
    /// Control is known before the next action can prune its canvas.
    private static let existingSpacesLifetime: TimeInterval = 5

    private func refreshSpaceCacheIfNeeded() {
        let current = now()
        if let stamp = spaceCacheStamp,
            current.timeIntervalSince(stamp) < Self.spaceCacheLifetime
        { return }
        spaceCacheStamp = current
        spaceCache = spaceTable()
    }

    /// One pass over the live window server's managed-display Space
    /// table: display UUID -> id of the Space currently shown there.
    /// Empty when the private symbols are unavailable, which keeps every
    /// canvas keyed by display (the old behavior).
    static func currentSpaces() -> [CGDirectDisplayID: SpaceID] {
        guard
            let connection = CGS.defaultConnection?(),
            let displays = CGS.copyManagedDisplaySpaces?(connection)?
                .takeRetainedValue() as? [[String: Any]]
        else { return [:] }
        return spaces(
            from: displays,
            displayIDs: displayIDs(),
            mainDisplayID: CGMainDisplayID(),
            uuidString: uuidString(for:))
    }

    /// Every Space id the window server reports per display, from the same
    /// managed-display table the current-Space lookup reads.
    static func existingSpaces() -> [CGDirectDisplayID: Set<SpaceID>] {
        guard
            let connection = CGS.defaultConnection?(),
            let displays = CGS.copyManagedDisplaySpaces?(connection)?
                .takeRetainedValue() as? [[String: Any]]
        else { return [:] }
        return existingSpaces(
            from: displays,
            displayIDs: displayIDs(),
            mainDisplayID: CGMainDisplayID(),
            uuidString: uuidString(for:))
    }

    /// Pure core: per display, the ids of the Spaces it owns. The current
    /// Space is unioned in, so an unfamiliar table shape can never delete
    /// a live canvas; a display with no readable list is omitted (unknown,
    /// prune nothing there).
    static func existingSpaces(
        from displays: [[String: Any]],
        displayIDs: [CGDirectDisplayID],
        mainDisplayID: CGDirectDisplayID,
        uuidString: (CGDirectDisplayID) -> String?
    ) -> [CGDirectDisplayID: Set<SpaceID>] {
        var result: [CGDirectDisplayID: Set<SpaceID>] = [:]
        for display in displays {
            guard
                let displayID = displayID(
                    identifier: display["Display Identifier"] as? String,
                    among: displays,
                    displayIDs: displayIDs,
                    mainDisplayID: mainDisplayID,
                    uuidString: uuidString)
            else { continue }
            let listed = (display["Spaces"] as? [[String: Any]] ?? [])
                .compactMap { spaceID(from: $0["id64"]) }
            guard !listed.isEmpty else { continue }
            var spaces = Set(listed)
            if let current = display["Current Space"] as? [String: Any],
                let id = spaceID(from: current["id64"])
            {
                spaces.insert(id)
            }
            result[displayID] = spaces
        }
        return result
    }

    /// Pure core of the Space-table parse. Injecting the table, display
    /// list, and UUID lookup keeps the release-dependent table shapes
    /// unit-testable without window-server symbols or attached displays.
    static func spaces(
        from displays: [[String: Any]],
        displayIDs: [CGDirectDisplayID],
        mainDisplayID: CGDirectDisplayID,
        uuidString: (CGDirectDisplayID) -> String?
    ) -> [CGDirectDisplayID: SpaceID] {
        var spaces: [CGDirectDisplayID: SpaceID] = [:]
        for display in displays {
            let identifier = display["Display Identifier"] as? String
            guard
                let current = display["Current Space"] as? [String: Any],
                let space = spaceID(from: current["id64"]),
                let displayID = displayID(
                    identifier: identifier,
                    among: displays,
                    displayIDs: displayIDs,
                    mainDisplayID: mainDisplayID,
                    uuidString: uuidString)
            else { continue }
            spaces[displayID] = space
        }
        return spaces
    }

    /// Window-server Space ids bridge as numbers; accept every numeric
    /// shape the table has used across releases.
    static func spaceID(from value: Any?) -> SpaceID? {
        if let number = value as? NSNumber { return SpaceID(rawValue: number.uint64Value) }
        if let value = value as? UInt64 { return SpaceID(rawValue: value) }
        if let value = value as? Int64 { return SpaceID(rawValue: UInt64(bitPattern: value)) }
        if let string = value as? String, let raw = UInt64(string) {
            return SpaceID(rawValue: raw)
        }
        return nil
    }

    /// Map a Space-table entry back to its CoreGraphics display. The
    /// table identifies displays by UUID (or "Main" for the menu-bar
    /// display); both round-trip through the same UUID the public
    /// CGDisplay APIs produce, so there is no index guessing.
    static func displayID(
        identifier: String?,
        among displays: [[String: Any]],
        displayIDs: [CGDirectDisplayID],
        mainDisplayID: CGDirectDisplayID,
        uuidString: (CGDirectDisplayID) -> String?
    ) -> CGDirectDisplayID? {
        if let identifier {
            for displayID in displayIDs {
                guard let string = uuidString(displayID) else { continue }
                if string.caseInsensitiveCompare(identifier) == .orderedSame {
                    return displayID
                }
            }
            if identifier == "Main" { return mainDisplayID }
        }
        // Unknown identifier shapes: a single-display machine is
        // unambiguous, and guessing there is safer than dropping Space
        // identity on an OS that renamed the key.
        if displays.count == 1, let only = displayIDs.first { return only }
        return nil
    }

    /// The UUID string CoreGraphics publishes for a live display, the
    /// same identity the managed-display Space table writes down.
    private static func uuidString(for displayID: CGDirectDisplayID) -> String? {
        guard
            let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?
                .takeRetainedValue()
        else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// Every attached CoreGraphics display, for UUID mapping and the
    /// unambiguous single-display fallback.
    private static func displayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return [CGMainDisplayID()]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
            return [CGMainDisplayID()]
        }
        return Array(ids.prefix(Int(count)))
    }

    /// Moves the focus observer to `application` (the just-activated app,
    /// when the activation notification names one) or the current
    /// frontmost application. AX cannot observe the system-wide element
    /// (it does not support notifications), so following focus means
    /// observing each frontmost app's `kAXFocusedWindowChangedNotification`.
    /// App activation re-targets; same-app window focus changes arrive on
    /// the callback.
    private func retargetFocusObserver(to application: NSRunningApplication? = nil) {
        guard focusChangeHandler != nil else { return }
        guard
            let frontmost = application ?? NSWorkspace.shared.frontmostApplication,
            frontmost.processIdentifier > 0
        else {
            releaseFocusObserver()
            return
        }
        let pid = frontmost.processIdentifier
        guard pid != focusObserverPID else { return }
        releaseFocusObserver()

        var created: AXObserver?
        let createResult = AXObserverCreate(pid, Self.focusObserverCallback, &created)
        guard createResult == .success, let observer = created else {
            NSLog(
                "tiled: AXObserverCreate failed for focus on pid %d (%d)",
                pid, createResult.rawValue)
            return
        }
        let appElement = AXUIElementCreateApplication(pid)
        Self.applyMessagingTimeout(appElement)
        let addResult = AXObserverAddNotification(
            observer, appElement, kAXFocusedWindowChangedNotification as CFString, nil)
        guard addResult == .success else {
            NSLog(
                "tiled: could not observe focused window on pid %d (%d)",
                pid, addResult.rawValue)
            return
        }
        focusObserver = observer
        focusObserverPID = pid
        focusObserverElement = appElement
        CFRunLoopAddSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer),
            CFRunLoopMode.commonModes)
    }

    /// Drops the current focus observer and its runloop source. Called
    /// when the frontmost app changes and from `deinit`.
    private func releaseFocusObserver() {
        if let observer = focusObserver {
            if let appElement = focusObserverElement {
                AXObserverRemoveNotification(
                    observer, appElement, kAXFocusedWindowChangedNotification as CFString)
            }
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer),
                CFRunLoopMode.commonModes)
        }
        focusObserver = nil
        focusObserverPID = nil
        focusObserverElement = nil
    }

    func focus(_ handle: WindowHandle) {
        guard let binding = bindings[handle], let element = binding.element else { return }
        AXUIElementSetAttributeValue(
            element, kAXMainAttribute as CFString, kCFBooleanTrue)
        NSRunningApplication(processIdentifier: binding.pid)?.activate()
    }

    /// Raises the window above its siblings without focusing it. Best
    /// effort: not every app supports the AXRaise action, and a z-order
    /// nicety must never surface as an error.
    func raise(_ handle: WindowHandle) {
        guard let element = bindings[handle]?.element else { return }
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
    }

    func appName(of handle: WindowHandle) -> String? {
        guard let pid = bindings[handle]?.pid else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.localizedName
    }

    var isTrusted: Bool { trustProbe() }

    func registerAccessibilityInterest() {
        // Prompt:false, so the explainer window asks in the product's own
        // words; this call only puts Tiled on the System Settings list
        // so the toggle is findable when the user gets there.
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): false] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    // MARK: Title-bar double-click

    /// One left-mouse edge the title-bar tap routes. The point is Quartz
    /// global (top-left origin), the space the AX hit test reads. Split from
    /// `CGEvent` so the gesture decision is testable without a live tap.
    enum TitleBarMouseEvent: Equatable {
        case down(clickCount: Int, point: CGPoint, time: TimeInterval = 0)
        case up
    }

    /// The fastest a title-bar double-click may be spread and still count
    /// as the gesture: the completed click must land within this window
    /// after the click that opened it. The system click count alone follows
    /// System Settings' double-click speed, which can be slow enough that
    /// two deliberate single clicks read as a double-click and expand the
    /// window by accident. Tiled's own gate is stricter, so only a crisp
    /// double-click expands.
    static let titleBarDoubleClickMaxInterval: TimeInterval = 0.2

    /// The AX messaging timeout for the title-bar hit test. The tap callback
    /// must answer inside the system's tap deadline, so a busy app's read is
    /// bounded much tighter than the ordinary write timeout (one second).
    private static let titleBarHitTestTimeout: Float = 0.05

    func observeTitleBarDoubleClicks(_ onDoubleClick: @escaping (WindowHandle) -> Void) {
        titleBarDoubleClickHandler = onDoubleClick
        installTitleBarTapIfNeeded()
    }

    /// Accessibility came back after a revoke: everything armed against the
    /// old grant is suspect, so it is rebuilt from the state the adapter
    /// already holds. The title-bar tap is dropped and reinstalled (a tap
    /// the system disabled with the grant never fires again, and the
    /// install guard would otherwise keep it), the focus observer is
    /// retargeted, every per-pid observer is retired and re-created, the
    /// observed windows are re-registered from their stored handlers, and
    /// the birth subscriptions run again. Hotkeys are not touched: Carbon
    /// registrations never depended on the grant.
    func rearmAfterTrustRegained() {
        swallowTitleBarMouseUp = false
        lastTitleBarDownTime = nil
        tearDownTitleBarTap()
        installTitleBarTapIfNeeded()

        releaseFocusObserver()
        focusMemo.clear()
        retargetFocusObserver()

        let observed = bindings
            .filter { $0.value.observedKey != nil }
            .sorted { $0.key.id < $1.key.id }
        for observer in observers.values {
            observerDriver.removeRunLoopSource(observer)
        }
        observers = [:]
        registry = ObservationRegistry()
        creationAppElements = [:]
        creationRetryAttempts = [:]
        creationRetryPending = []
        for (handle, binding) in observed {
            observe(
                handle, onChange: binding.changeHandler ?? {},
                onDestroyed: binding.destructionHandler ?? {})
        }
        guard creationHandler != nil else { return }
        for pid in runningProcessIDs() {
            subscribeCreations(for: pid)
        }
    }

    func setTitleBarDoubleClicksEnabled(_ enabled: Bool) {
        guard titleBarDoubleClicksEnabled != enabled else {
            // A true repeat is a retry: a tap that failed pre-trust or was
            // disabled by the system deserves another attempt.
            if enabled { installTitleBarTapIfNeeded() }
            return
        }
        titleBarDoubleClicksEnabled = enabled
        if enabled {
            installTitleBarTapIfNeeded()
            return
        }
        // Drop a half-consumed click before removing the tap: the app must
        // never receive an unmatched release.
        swallowTitleBarMouseUp = false
        lastTitleBarDownTime = nil
        tearDownTitleBarTap()
    }

    /// Test seam: scripts the title-bar hit test. Production never calls it.
    func setTestTitleBarWindow(_ read: ((CGPoint) -> WindowHandle?)?) {
        testTitleBarWindow = read
    }

    /// The tap's decision for one mouse edge. Returns true when the event is
    /// Tiled's title-bar gesture and must not reach the app: a second (or
    /// fourth, for two quick double-clicks) left click on a title bar is
    /// consumed, and its paired release with it, so the app never sees the
    /// double-click its own title-bar action would answer.
    @discardableResult
    func handleTitleBarMouseEvent(_ event: TitleBarMouseEvent) -> Bool {
        guard titleBarDoubleClicksEnabled else {
            // A setting flipped mid-gesture must not leave a swallowed
            // release behind.
            swallowTitleBarMouseUp = false
            lastTitleBarDownTime = nil
            return false
        }
        switch event {
        case let .down(clickCount, point, time):
            // A single click and the odd counts inside a multi-click run
            // pass through: only a completed double-click is the gesture.
            // Each odd down starts the timing window; the completing down
            // must follow within `titleBarDoubleClickMaxInterval`, so a
            // slow second click stays with the app instead of expanding by
            // accident. No predecessor (the tap installed mid-sequence)
            // falls back to the system's click count.
            guard clickCount > 1, clickCount.isMultiple(of: 2) else {
                lastTitleBarDownTime = time
                return false
            }
            if let last = lastTitleBarDownTime, time >= last,
                time - last > Self.titleBarDoubleClickMaxInterval
            {
                lastTitleBarDownTime = nil
                return false
            }
            guard let window = titleBarWindow(atQuartzPoint: point) else { return false }
            swallowTitleBarMouseUp = true
            let handler = titleBarDoubleClickHandler
            // The tap callback must return before the expand writes any
            // frames, so the delivery hops to the main queue.
            DispatchQueue.main.async { handler?(window) }
            return true
        case .up:
            guard swallowTitleBarMouseUp else { return false }
            swallowTitleBarMouseUp = false
            return true
        }
    }

    /// The window role: the title bar's own background. The only role the
    /// gesture still names: the hit element itself is the window, so no
    /// parent walk is needed. Every other role — a unified toolbar, the
    /// window's title text, Firefox's tabs — resolves through its enclosing
    /// window below, and the strip decides.
    static func isTitleBarRole(_ role: CFTypeRef?) -> Bool {
        (role as? String) == kAXWindowRole as String
    }

    /// The full title-bar verdict for `point`: a live pid that is not
    /// Tiled's and a window frame whose title-bar strip contains the point.
    /// The whole strip answers — background, tabs, toolbar, title text —
    /// whatever role the hit test names, because tabbed windows (Firefox)
    /// answer a different role for the same strip point across runs and
    /// pinning roles left most of the strip dead. A role alone is still not
    /// a title bar: apps whose accessibility tree is built on demand answer
    /// the window role for any point in the window until the tree warms up
    /// (Firefox over its content), so geometry must agree — below the strip
    /// is content, whatever the role — and a missing frame fails closed.
    static func isTitleBarHit(
        axFrame: CGRect?, point: CGPoint, pid: pid_t, ownProcessID: pid_t
    ) -> Bool {
        guard pid > 0, pid != ownProcessID, let axFrame,
            Self.pointIsInTitleBarStrip(point, of: axFrame)
        else { return false }
        return true
    }

    /// The window whose title bar is at `point`, or nil when the point is
    /// content or empty space: the deepest AX element under the point must
    /// answer the title-bar gesture and the point must land in that
    /// window's title-bar strip, and Tiled never expands itself.
    private func titleBarWindow(atQuartzPoint point: CGPoint) -> WindowHandle? {
        if let testTitleBarWindow { return testTitleBarWindow(point) }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, Self.titleBarHitTestTimeout)
        var hit: AXUIElement?
        guard
            AXUIElementCopyElementAtPosition(
                systemWide, Float(point.x), Float(point.y), &hit) == .success,
            let element = hit
        else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.titleBarHitTestTimeout)
        guard let roleValue = Self.elementRole(element) else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        // The window element whose frame defines the strip: the hit element
        // itself for the window role, else its enclosing window (a tab, a
        // toolbar part, or the window's title text lives inside it).
        guard let window = Self.titleBarWindowElement(
            for: element, role: roleValue)
        else { return nil }
        guard Self.isTitleBarHit(
            axFrame: Self.axFrame(of: window), point: point, pid: pid,
            ownProcessID: ownProcessID())
        else { return nil }
        return titleBarHandle(for: window, pid: pid)
    }

    /// The window element a title-bar candidate belongs to. The window role
    /// answers itself; every other role — tabs, toolbar parts, title text,
    /// controls — answers through its enclosing window, found with a bounded
    /// parent walk. Nil when the tree does not reach a window, so the click
    /// reaches the app.
    private static func titleBarWindowElement(
        for element: AXUIElement, role: CFTypeRef?
    ) -> AXUIElement? {
        if Self.isTitleBarRole(role) { return element }
        return Self.enclosingWindow(of: element)
    }

    /// Levels the title-bar candidate walk climbs: a title text or a toolbar
    /// sits one or two levels below its window, and the bound keeps a
    /// malformed accessibility tree from stalling the tap.
    private static let titleBarWalkBound = 4

    /// The nearest ancestor of `element` that carries the window role, or
    /// nil when the tree does not reach one within `titleBarWalkBound`.
    private static func enclosingWindow(of element: AXUIElement) -> AXUIElement? {
        var current = element
        for _ in 0..<Self.titleBarWalkBound {
            guard
                let parent = Self.elementAttribute(
                    current, kAXParentAttribute as String)
            else { return nil }
            AXUIElementSetMessagingTimeout(parent, Self.titleBarHitTestTimeout)
            if Self.isTitleBarRole(Self.elementRole(parent)) { return parent }
            current = parent
        }
        return nil
    }

    /// The AX frame of a window (top-left-origin global coordinates), the
    /// same space as the Quartz point the tap hit-tests. Nil when the app
    /// does not answer. A missing frame is not a title-bar hit: the strip
    /// the point must fall in cannot be checked, so the click passes
    /// through.
    private static func axFrame(of element: AXUIElement) -> CGRect? {
        guard
            let origin = Self.readPoint(element, Self.positionAttribute),
            let size = Self.readSize(element, Self.sizeAttribute)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// One AX element attribute read, or nil when the app will not answer or
    /// the value is not an element.
    private static func elementAttribute(
        _ element: AXUIElement, _ name: String
    ) -> AXUIElement? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element, name as CFString, &value) == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    /// One AX role read, or nil when the app will not answer.
    private static func elementRole(_ element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element, kAXRoleAttribute as CFString, &value) == .success
        else { return nil }
        return value
    }

    /// The standard macOS title-bar height: the strip a hit-test answer
    /// must land in. Windows whose draggable toolbar is taller keep the
    /// system's own double-click action below the strip; a larger strip
    /// would swallow double-clicks on toolbar controls and content top
    /// edges of the very apps the strip exists for.
    static let titleBarStripHeight: CGFloat = 28

    /// Whether a Quartz-global point lies in the title-bar strip of a
    /// window whose AX frame is `axFrame`.
    ///
    /// A role answer alone is not a title bar: apps whose accessibility
    /// tree is built on demand answer the window role for any point in the
    /// window until the tree warms up (Firefox answers `AXWindow` over its
    /// content on the first query after idle, which swallowed every
    /// double-click in it as the expand gesture). The role must agree with
    /// geometry: the point sits in the window's top strip, the standard
    /// title-bar height.
    ///
    /// Both sides are already in the same top-left-origin global space:
    /// AX position counts down from the primary display's top and the
    /// Quartz point counts from the same origin, so no flip belongs here.
    /// Re-flipping the frame (measuring the strip from the screen top
    /// instead of the window's top edge) loses the gesture for every
    /// window that does not touch the screen top — every tiled window —
    /// and hands its title-bar double-click back to macOS.
    static func pointIsInTitleBarStrip(
        _ point: CGPoint, of axFrame: CGRect
    ) -> Bool {
        let topEdge = axFrame.minY
        return axFrame.minX <= point.x && point.x <= axFrame.maxX
            && topEdge <= point.y && point.y <= topEdge + titleBarStripHeight
    }

    /// Stable handle for the window under a title-bar double-click. The tap
    /// callback runs on the system's deadline, so this takes the cheap path
    /// only: an exact element match, else a fresh binding. It skips the
    /// stale-binding prune and its window-list read, which a hung app could
    /// hold for a second and get the whole tap disabled.
    private func titleBarHandle(for element: AXUIElement, pid: pid_t) -> WindowHandle {
        for (handle, binding) in bindings {
            if let registered = binding.element, CFEqual(registered, element) {
                return handle
            }
        }
        return bindFreshHandle(for: element, pid: pid)
    }

    /// Installs the one title-bar tap. A failed creation (pre-trust, or a
    /// denied event tap) leaves the system gesture alone; the next
    /// subscription retries.
    private func installTitleBarTapIfNeeded() {
        guard titleBarTap == nil, titleBarDoubleClickHandler != nil,
            titleBarDoubleClicksEnabled
        else { return }
        let mask =
            (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.leftMouseUp.rawValue)
        guard
            let tap = titleBarTapFactory(
                Self.titleBarTapCallback, mask,
                Unmanaged.passUnretained(self).toOpaque())
        else {
            if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
                NSLog("Tiled: title-bar tap unavailable; the system gesture stands")
            }
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, CFRunLoopMode.commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        titleBarTap = tap
        titleBarTapSource = source
    }

    /// Removes the process's title-bar tap and its run-loop source. Shared
    /// by deinit and the Features switch so both paths release the same
    /// resources.
    private func tearDownTitleBarTap() {
        if let titleBarTapSource {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(), titleBarTapSource, CFRunLoopMode.commonModes)
        }
        if let titleBarTap { CGEvent.tapEnable(tap: titleBarTap, enable: false) }
        titleBarTap = nil
        titleBarTapSource = nil
    }

    /// The C callback: forwards to the instance, which decides consumption.
    private static let titleBarTapCallback: CGEventTapCallBack = {
        _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let gateway = Unmanaged<LiveWindowGateway>
            .fromOpaque(refcon).takeUnretainedValue()
        return gateway.handleTitleBarTap(type: type, event: event)
    }

    /// Maps one `CGEvent` to the gesture decision, re-arming the tap when the
    /// system disables it. A disabled tap also drops the unmatched-release
    /// claim: the click whose release it was waiting on is gone.
    private func handleTitleBarTap(
        type: CGEventType, event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            swallowTitleBarMouseUp = false
            lastTitleBarDownTime = nil
            if let titleBarTap { CGEvent.tapEnable(tap: titleBarTap, enable: true) }
        case .leftMouseDown:
            let count = Int(event.getIntegerValueField(.mouseEventClickState))
            // The processing clock stamps both clicks: the gate measures
            // the hand's speed between the two downs, not the event's units.
            let now = CFAbsoluteTimeGetCurrent()
            if handleTitleBarMouseEvent(
                .down(clickCount: count, point: event.location, time: now))
            {
                return nil
            }
        case .leftMouseUp:
            if handleTitleBarMouseEvent(.up) { return nil }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    // MARK: Handle registry

    /// Drops focus-only bindings for `pid` that its app no longer lists,
    /// so `handle(for:)`'s linear scan stays bounded by the app's live
    /// windows. A focus read creates a binding for any focused window,
    /// and nothing else releases one: a window that closes while its app
    /// keeps running has no record for the controller's death pass to
    /// prune, so the next focus read in that app is the proving moment.
    /// The focused element is never a candidate: it is the live answer.
    private func pruneClosedFocusOnlyBindings(
        for pid: pid_t, keeping element: AXUIElement
    ) {
        let hasAnother = bindings.contains {
            $0.value.pid == pid && $0.value.observedKey == nil
                && !($0.value.element.map { CFEqual($0, element) } ?? false)
        }
        guard hasAnother else { return }
        pruneStaleFocusOnlyBindings(
            for: pid, listed: windowList(pid), excluding: element)
    }

    /// Releases the pid's unobserved bindings whose held element the app
    /// no longer lists. `listed` is the app's fresh window list, or nil
    /// when it would not answer; an unreadable list falls back to each
    /// element's own position probe, exactly as `heldElementIsStale` does
    /// for churn adoption. Internal so the close-while-running rule is
    /// pinned with a scripted list and no Accessibility grant.
    func pruneStaleFocusOnlyBindings(
        for pid: pid_t, listed: [AXUIElement]?, excluding excluded: AXUIElement? = nil
    ) {
        let candidates = bindings.filter {
            $0.value.pid == pid && $0.value.observedKey == nil
        }
        guard !candidates.isEmpty else { return }
        for (handle, binding) in candidates {
            guard let held = binding.element else { continue }
            if let excluded, CFEqual(held, excluded) { continue }
            let listedByApp = listed.map { list in
                list.contains { CFEqual($0, held) }
            }
            guard
                Self.heldElementIsStale(
                    listedByApp: listedByApp,
                    probeAnswers: { Self.elementAnswers(held) })
            else { continue }
            release(handle, invalidatingFocusMemo: false)
        }
    }

    /// The window server's id a binding knows, read from the held element
    /// when the first adoption could not cache it. A newborn element can
    /// be adopted before the window server names its id, so the binding
    /// would otherwise carry a nil identity forever — and a later element
    /// churn (Terminal's tab bar appearing) has nothing to match against.
    /// The answer is cached on the binding once read.
    private func resolvedWindowNumber(for handle: WindowHandle) -> CGWindowID? {
        guard var binding = bindings[handle] else { return nil }
        if let cached = binding.windowNumber { return cached }
        guard let element = binding.element,
            let number = windowNumberReader(element)
        else { return nil }
        binding.windowNumber = number
        bindings[handle] = binding
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog("Tiled: [DEBUG-obs] win%d number resolved=%u", handle.id, number)
        }
        return number
    }

    /// Backfills the window-server ids of `pid`'s bindings before a churn
    /// match. Only bindings whose first adoption left the id unread pay a
    /// read, and the answer is cached, so this converges after one pass.
    private func refreshWindowNumbers(for pid: pid_t) {
        let handles = bindings.filter { $0.value.pid == pid }.map(\.key)
        for handle in handles where bindings[handle]?.windowNumber == nil {
            _ = resolvedWindowNumber(for: handle)
        }
    }

    /// Whether `pid` is Terminal, the one app whose tabs are separate
    /// windows hidden from its Accessibility window list. Tab-group
    /// inspection stays scoped here so ordinary windows pay no extra AX
    /// reads.
    private func isTerminalProcess(_ pid: pid_t) -> Bool {
        processBundleIdentifier(pid) == "com.apple.Terminal"
    }

    /// A visible Terminal window's tab group token, or nil outside
    /// Terminal. Used at adoption to cache the token while the tab window
    /// is listed; hidden sibling tab windows no longer answer it.
    private func terminalTabGroupToken(of element: AXUIElement?, pid: pid_t) -> UInt? {
        guard isTerminalProcess(pid) else { return nil }
        return tabGroupTokenReader(element)
    }

    /// The successor index when one candidate frame/token pair is the
    /// surviving visible window of the same Terminal tab group:
    /// - when both sides know their tab group token, equal tokens match
    ///   and different tokens never do (token beats any geometry);
    /// - otherwise (the last remaining tab has lost the tab bar, so its
    ///   token is nil) the same-frame or tab-bar height-change shape
    ///   identifies the successor.
    /// Among matches, an equal token outranks a frame match and the
    /// closest frame breaks ties; dictionary/list order breaks exact
    /// ties, so the choice is deterministic. Nil means no surviving tab
    /// window: the destroy report is a real close.
    static func tabGroupSuccessorIndex(
        oldFrame: CGRect?, oldTabGroupToken: UInt?,
        candidates: [(frame: CGRect?, tabGroupToken: UInt?)]
    ) -> Int? {
        var bestIndex: Int?
        var bestRank = Int.max
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, candidate) in candidates.enumerated() {
            var tokenMatch = false
            if let oldTabGroupToken, let candidateToken = candidate.tabGroupToken {
                guard oldTabGroupToken == candidateToken else { continue }
                tokenMatch = true
            }
            if !tokenMatch {
                guard let oldFrame, let candidateFrame = candidate.frame else { continue }
                guard
                    Self.churnFramesClose(oldFrame, candidateFrame)
                        || Self.framesFormTabBarChange(oldFrame, candidateFrame)
                else { continue }
            }
            let rank = tokenMatch ? 0 : 1
            var distance: CGFloat = 0
            if let oldFrame, let candidateFrame = candidate.frame {
                distance =
                    abs(oldFrame.minX - candidateFrame.minX)
                    + abs(oldFrame.minY - candidateFrame.minY)
                    + abs(oldFrame.width - candidateFrame.width)
                    + abs(oldFrame.height - candidateFrame.height)
            }
            if rank < bestRank || (rank == bestRank && distance < bestDistance) {
                bestRank = rank
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    /// A Terminal tab group outlives its selected tab window: closing a
    /// selected tab destroys that window's element while the app reveals
    /// another tab window at the same tile. Adopt the surviving sibling
    /// onto the same handle and report its frame through the change path
    /// instead of treating the destroy as a window close. A single-tab
    /// window has no cached tab group token, so closing its last tab
    /// stays a real close.
    private func adoptTabGroupSuccessor(for handle: WindowHandle) -> Bool {
        guard let binding = bindings[handle], binding.observedKey != nil,
            let oldTabGroupToken = binding.tabGroupToken,
            isTerminalProcess(binding.pid),
            let listed = windowList(binding.pid)
        else { return false }
        var possible: [(element: AXUIElement, frame: CGRect?, tabGroupToken: UInt?)] = []
        for element in listed {
            if let held = binding.element, CFEqual(held, element) { continue }
            let boundToAnother = bindings.contains { otherHandle, other in
                guard otherHandle != handle, let otherElement = other.element
                else { return false }
                return CFEqual(otherElement, element)
            }
            if boundToAnother { continue }
            Self.applyMessagingTimeout(element)
            possible.append(
                (
                    element, elementFrameReader(element),
                    terminalTabGroupToken(of: element, pid: binding.pid)
                ))
        }
        let candidates = possible.map {
            (frame: $0.frame, tabGroupToken: $0.tabGroupToken)
        }
        guard
            let index = Self.tabGroupSuccessorIndex(
                oldFrame: binding.lastFrame, oldTabGroupToken: oldTabGroupToken,
                candidates: candidates)
        else { return false }
        let successor = possible[index].element
        let newToken = UInt(CFHash(successor))
        let oldKey = binding.observedKey
        adopt(
            handle, element: successor, token: newToken,
            frames: framesFactory(successor), pid: binding.pid)
        if oldKey == newToken {
            // adopt's change report hangs off a token change; guarantee
            // the frame read even on a hash collision.
            bindings[handle]?.changeHandler?()
        }
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog(
                "Tiled: [DEBUG-churn] tab-group successor adopted win%d",
                handle.id)
        }
        return true
    }

    /// Stable handle for a live element: reuses the existing handle when
    /// the element is already registered, issues a fresh one otherwise.
    /// (The controller used to scan records with `CFEqual`; the registry
    /// does that once, here, behind the seam.)
    private func handle(for element: AXUIElement, pid: pid_t) -> WindowHandle {
        // This focus read is also the only cheap moment to prove a
        // previous focus-only binding in the same app stale: without the
        // prune, the scan below grows with every window ever focused.
        pruneClosedFocusOnlyBindings(for: pid, keeping: element)
        for (handle, binding) in bindings {
            if let registered = binding.element, CFEqual(registered, element) {
                return handle
            }
        }
        // A held element can stop comparing equal to the app's fresh
        // reference for the same window after a display teardown (the
        // death rule relies on the same fact). The window server's own
        // id is the window's identity across that churn: it is stable
        // while the element is replaced, unlike the frame. Terminal
        // replaces its window element on every tab switch, and opening
        // the first tab grows the window as the tab bar appears in the
        // same gesture, so the frame alone cannot recognize it. A number
        // match is conclusive — two different windows never share a
        // server id — so it adopts without the staleness read the
        // frame fallback needs. The id is cached at adoption for the
        // death oracle (see `windowServerListing`). Terminal's tabs are
        // separate windows though: opening the first tab can reveal a new
        // window whose id changes with it, the frame fallback's tab-bar
        // shape identifies that reveal, and a later tab open keeps the
        // same `AXTabGroup` token across the same-frame window swap.
        let elementNumber = windowNumberReader(element)
        let elementTabGroupToken = terminalTabGroupToken(of: element, pid: pid)
        if let number = elementNumber {
            refreshWindowNumbers(for: pid)
            let inherited = bindings
                .filter { $0.value.pid == pid && $0.value.windowNumber == number }
                .keys
                .sorted(by: { $0.id < $1.id })
                .first
            if let inherited {
                adopt(
                    inherited, element: element, token: UInt(CFHash(element)),
                    frames: framesFactory(element), pid: pid)
                return inherited
            }
        }
        // No server id (or no match): fall back to geometry. Adopt the
        // fresh element so CFEqual routing recovers with it — but only
        // when the held element is provably stale: geometry alone cannot
        // tell the churned reference of the SAME window from a
        // DIFFERENT window that happens to share its frame (Firefox's
        // tab tear-out opens the detached window on the source
        // window's frame; adopting it silently untiled the original).
        // See `heldElementIsStale` and `inheritedHandle`.
        if let frame = elementFrameReader(element) {
            var matching: [WindowHandle] = []
            for (handle, binding) in bindings where binding.pid == pid {
                guard let cached = binding.lastFrame else { continue }
                let sameFrame = Self.framesClose(cached, frame)
                let tabChange = Self.framesFormTabBarChange(cached, frame)
                let tabGroupMatch =
                    elementTabGroupToken != nil
                    && binding.tabGroupToken == elementTabGroupToken
                guard sameFrame || tabChange || tabGroupMatch else { continue }
                // Both ids readable and different: a different window,
                // even when it answers at the same frame (the Firefox
                // tear-off shape the staleness guard exists for). A
                // tab-bar change or a shared Terminal tab group token is
                // the exception: it carries a new server id.
                if !tabChange, !tabGroupMatch, let elementNumber,
                    let cachedNumber = binding.windowNumber,
                    cachedNumber != elementNumber
                {
                    continue
                }
                matching.append(handle)
            }
            if !matching.isEmpty {
                // One list read serves every candidate; only a geometry
                // match pays for it. Nil means the app would not answer:
                // membership is undeterminable, never "absent".
                let listed = windowList(pid)
                let candidates = matching.map { handle -> HandleCandidate in
                    let held = bindings[handle]?.element
                    let listedByApp = listed.map { list in
                        guard let held else { return false }
                        return list.contains { CFEqual($0, held) }
                    }
                    let heldIsStale = Self.heldElementIsStale(
                        listedByApp: listedByApp,
                        probeAnswers: { held.map(Self.elementAnswers) ?? false })
                    if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
                        NSLog(
                            "Tiled: [DEBUG-obs] geometry match win%d listed=%@ stale=%d",
                            handle.id, listedByApp.map { $0 ? "yes" : "no" } ?? "unknown",
                            heldIsStale ? 1 : 0)
                    }
                    return HandleCandidate(handle: handle, heldIsStale: heldIsStale)
                }
                if let inherited = Self.inheritedHandle(candidates) {
                    adopt(
                        inherited, element: element, token: UInt(CFHash(element)),
                        frames: framesFactory(element), pid: pid)
                    bindings[inherited]?.lastFrame = frame
                    return inherited
                }
            }
        }
        return bindFreshHandle(for: element, pid: pid)
    }

    /// Issues a fresh handle bound to `element`: the shared tail of window
    /// identity resolution. Callers scan the registry for an existing match
    /// first; this never reuses one.
    private func bindFreshHandle(for element: AXUIElement, pid: pid_t) -> WindowHandle {
        let handle = WindowHandle(id: nextHandleID)
        nextHandleID += 1
        let token = UInt(CFHash(element))
        let frames = framesFactory(element)
        bindings[handle] = WindowBinding(pid: pid, frames: frames, token: token)
        adopt(handle, element: element, token: token, frames: frames, pid: pid)
        return handle
    }

    /// Points a handle at the fresh AXUIElement and token. An observed
    /// handle also moves its registry key and re-registers notifications
    /// on the shared observer, so routing follows the adopted identity;
    /// otherwise the old CFHash stayed registered and the fresh element's
    /// notifications fell through.
    ///
    /// A churned identity also reports one frame change after the new
    /// element is registered. The resize that replaced the element could
    /// not be delivered under the old identity — Terminal grows the
    /// window for a tab bar as it replaces the element — so this read is
    /// the only chance the tracker gets to see it. An unchanged frame is
    /// a no-op there.
    private func adopt(
        _ handle: WindowHandle, element: AXUIElement?, token: UInt,
        frames: WindowFrames, pid: pid_t
    ) {
        guard var binding = bindings[handle] else { return }
        // A churned element is a new identity: the old alive answer must
        // not stand in for a probe of the new one.
        livenessCache.forget(handle)
        let oldKey = binding.observedKey
        let oldElement = binding.element
        if let element {
            binding.element = element
            Self.applyMessagingTimeout(element)
        }
        // Cache the window server's id for this window while the element
        // still answers it: the death check's one conclusive reading is
        // "the server no longer lists this window", and at death time the
        // element is already gone. A churned identity keeps its id (the
        // window outlives its element), so an unreadable attribute must
        // not scratch the id an earlier adoption read.
        if let number = windowNumberReader(element) {
            binding.windowNumber = number
        }
        // Cache the visible tab group while this window is listed:
        // Terminal hides sibling tabs from its window list, so the cached
        // token is what lets a later tab swap identify the same group
        // even under a new server id and an unchanged frame. A single-tab
        // Terminal window (or any other app) clears it to nil.
        if let element, isTerminalProcess(pid) {
            binding.tabGroupToken = tabGroupTokenReader(element)
        }
        binding.token = token
        binding.frames = frames
        if let oldKey, oldKey != token {
            registry.forget(key: oldKey)
            if tokenIndex[oldKey] == handle { tokenIndex[oldKey] = nil }
            // The identity churned: the old element must stop observing.
            // The registration would otherwise retain the element and its
            // three notifications on the shared per-pid observer for the
            // life of the process (Terminal replaces its window element on
            // every tab switch).
            if let observer = observers[pid], let oldElement, let element,
                oldElement !== element
            {
                removeChanges(on: observer, element: oldElement)
            }
            binding.observedKey = token
            tokenIndex[token] = handle
            bindings[handle] = binding
            if let observer = observers[pid] {
                registerChanges(
                    on: observer, element: element, pid: pid, key: token)
            } else {
                registry.finish(key: token, pid: pid, outcome: .observerUnavailable)
            }
            // The new identity's first frame read is authoritative: a
            // resize that happened during the replacement had no observed
            // element to report it. The ordinary change path diffs it
            // against the tracker's baseline, so a moved frame reaches the
            // self-resize repair and an unchanged one is a no-op.
            bindings[handle]?.changeHandler?()
            return
        }
        bindings[handle] = binding
    }

    /// One same-pid handle whose last-read frame matches the fresh
    /// element's frame: the only handles geometry could hand over to.
    /// Whether the held element is stale (see `heldElementIsStale`)
    /// decides if it actually may be.
    struct HandleCandidate: Equatable {
        var handle: WindowHandle
        var heldIsStale: Bool
    }

    /// The handle a fresh element may inherit, or nil for a fresh handle.
    /// Only a provably stale candidate can be inherited: a live window
    /// that merely shares the frame must never lose its identity to a
    /// newcomer. Among several stale candidates (stacked churned
    /// references) the first is as good as any.
    static func inheritedHandle(_ candidates: [HandleCandidate]) -> WindowHandle? {
        candidates.first(where: { $0.heldIsStale })?.handle
    }

    /// Whether a held element is provably stale, from what the owning app
    /// answered. The fresh window list decides when it read: a listed
    /// element is a live window (listed wins even if this probe fails),
    /// and an absent one is a churned reference. Only an unreadable list
    /// falls back to the element's own position probe — an element that
    /// still answers is a live window, not a stale reference — so an
    /// undeterminable membership never silently hands a live window's
    /// identity away.
    static func heldElementIsStale(
        listedByApp: Bool?, probeAnswers: () -> Bool
    ) -> Bool {
        if let listedByApp { return !listedByApp }
        return !probeAnswers()
    }

    /// The owning app's fresh window list, for CFEqual membership of held
    /// elements. Nil when the app element does not answer; an app that
    /// answers an empty list genuinely lists nothing.
    static func appWindowList(pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
                == .success
        else { return nil }
        return value as? [AXUIElement] ?? []
    }

    /// Whether a held element still answers its own position probe: a
    /// live reference, whatever any window list says.
    private static func elementAnswers(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(
            element, kAXPositionAttribute as CFString, &value) == .success
    }

    /// Bounds every future message to `element` (reads and writes alike)
    /// at `messagingTimeout`. Idempotent per element; elements register
    /// once, so this runs once per window.
    private static func applyMessagingTimeout(_ element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
    }

    /// Focus arrives on its own observer: its element is an application
    /// element, not a registered window, so the window-handle routing
    /// would never match it.
    private static let focusObserverCallback: AXObserverCallback = { _, _, _, _ in
        // The focus changed: the memoized resolution is stale by
        // definition, and the handler redraws from the new answer.
        LiveWindowGateway.active?.focusMemo.clear()
        LiveWindowGateway.active?.focusChangeHandler?()
    }

    /// Routes an AX notification to the registered handler of whichever
    /// handle owns `token` (the AXUIElement's CFHash). Identity is resolved
    /// here so the controller never touches `AXUIElement`; registrations
    /// outlive records, so routing keys on the observation token rather
    /// than a refcon id. A released handle has forgotten its token, and
    /// the notification falls through.
    func handleAXNotification(
        notification: String, token: UInt, pid: pid_t? = nil,
        element: AXUIElement? = nil
    ) {
        if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
            NSLog("Tiled: [DEBUG-obs] notification %@ arrived", notification)
        }
        // A creation notification arrives with the newborn window's
        // element, never the subscribed app element: the callback token
        // hashes that window, so an app-element token map could never
        // route it. The owner must come from the delivered element itself
        // (the live driver's `AXUIElementGetPid`); a test may pass the pid
        // directly. Without an owner the delivery is unroutable and drops.
        // The element itself is the birth's geometry: the direct path
        // reads it once and hands it over for the record.
        if notification == kAXWindowCreatedNotification as String {
            let owner =
                pid
                ?? element.flatMap { LiveAXObserverDriver.creationPid(from: $0) }
            if let owner {
                windowCreated(pid: owner, element: element)
            }
            return
        }
        guard let handle = tokenIndex[token] else {
            if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
                NSLog(
                    "Tiled: [DEBUG-obs] notification %@ matched NO handle (%d observed)",
                    notification, tokenIndex.count)
            }
            return
        }
        if notification == kAXUIElementDestroyedNotification as String {
            if adoptTabGroupSuccessor(for: handle) { return }
            bindings[handle]?.destructionHandler?()
        } else {
            bindings[handle]?.changeHandler?()
        }
    }
    // MARK: Permissions

    /// Fresh trust probe: `AXIsProcessTrusted()` caches per-process, so a
    /// poll built on it returns `false` forever once it has seen `false`:
    /// the grant would never be noticed and the permission window would
    /// linger. The WithOptions variant re-queries the TCC daemon, so the
    /// launch poll sees the flip while running and the window closes.
    private static var isTrusted: Bool {
        AXIsProcessTrustedWithOptions(nil)
    }

    // MARK: Focused window

    /// Where the requester's app element comes from: the system-wide
    /// focused-application read, or — when AX has no focused application
    /// to name — the workspace's frontmost app.
    enum FocusSource: Equatable {
        /// The system-wide read named the frontmost app: authoritative,
        /// and never overridden by a workspace answer that could race it.
        case systemWide
        /// The system-wide read had no answer. The workspace's frontmost
        /// app is the equivalent answer, and its own
        /// `kAXFocusedWindowAttribute` read still works for an app that
        /// never marks one of its windows focused.
        case frontmost(pid_t)
        /// No frontmost app to ask: nothing to tile.
        case none
    }

    /// The one decision behind the fallback, pure so the policy is
    /// testable without an Accessibility grant.
    ///
    /// Chromium/CEF hosts (Spotify is the measured one) leave the
    /// system-wide element with nothing to report: they expose no
    /// focused UI element, so `kAXFocusedApplicationAttribute` answers
    /// `.noValue` and every slot key resolved "no focused window". The
    /// app element still answers `kAXFocusedWindowAttribute`, so a
    /// missing system-wide answer falls back to the workspace's
    /// frontmost app instead of failing the request.
    static func focusSource(systemWideRead: AXError, frontmost: pid_t?) -> FocusSource {
        if systemWideRead == .success { return .systemWide }
        guard let frontmost, frontmost > 0 else { return .none }
        return .frontmost(frontmost)
    }

    private func focusedAXWindow() -> (element: AXUIElement, pid: pid_t)? {
        let systemWide = AXUIElementCreateSystemWide()
        // The system-wide and app elements here are transient (never
        // registered), so the per-element timeout must be applied inline:
        // a hung focused app would otherwise block focus resolution for
        // the default ~6s on every hotkey press.
        Self.applyMessagingTimeout(systemWide)

        var appValue: CFTypeRef?
        let appRead = AXUIElementCopyAttributeValue(
            systemWide, kAXFocusedApplicationAttribute as CFString, &appValue)
        let appElement: AXUIElement
        switch Self.focusSource(systemWideRead: appRead, frontmost: frontmostPID()) {
        case .systemWide:
            guard let rawApp = appValue, CFGetTypeID(rawApp) == AXUIElementGetTypeID()
            else { return nil }
            appElement = rawApp as! AXUIElement
        case .frontmost(let fallbackPID):
            // The measured Chromium/CEF case: name it, so a live session
            // can tell the fallback apart from a system-wide answer.
            if ProcessInfo.processInfo.environment["TILED_DEBUG"] == "1" {
                NSLog(
                    "Tiled: [DEBUG-focus] system-wide read had no app (err=%d); fell back to frontmost pid=%d",
                    appRead.rawValue, fallbackPID)
            }
            appElement = AXUIElementCreateApplication(fallbackPID)
        case .none:
            return nil
        }
        Self.applyMessagingTimeout(appElement)

        var pid: pid_t = 0
        guard AXUIElementGetPid(appElement, &pid) == .success else { return nil }

        var winValue: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                appElement, kAXFocusedWindowAttribute as CFString, &winValue)
                == .success,
            let rawWin = winValue,
            CFGetTypeID(rawWin) == AXUIElementGetTypeID()
        else { return nil }

        // The focused window is a fresh copy, never the registered element
        // that already carries the timeout: bound it here, before
        // `handle(for:)` reads its frame, or one hung app blocks focus
        // resolution for the default ~6 s per attribute.
        let window = rawWin as! AXUIElement
        Self.applyMessagingTimeout(window)
        return (window, pid)
    }

    // MARK: Liveness

    /// Death standard for a failed liveness probe, confirmed against
    /// the app element's window list, pure so it is testable without
    /// AX. A failed window probe is a maybe: live windows fail it all
    /// through a lid close/open (see `liveness(of:)`). Death requires
    /// the app to confirm: the app element itself is stale (the app
    /// quit), the app's process is gone (its AX answers read
    /// `.cannotComplete`, which is not a maybe when there is nobody left
    /// to answer), or the app answers and no listed window matches the
    /// window's last read frame. A frame match, or an undeterminable
    /// check (nil), stays unknown: a maybe never untiles.
    static func liveness(
        probeError: AXError, appWindowsError: AXError, appWindowMatch: Bool?,
        processAlive: Bool
    ) -> Liveness {
        if probeError == .success { return .alive }
        if appWindowsError == .invalidUIElement { return .dead }
        // A window outlives nothing: with the owning process gone, its
        // element cannot be anything but stale. Dead apps answer window
        // probes with `.cannotComplete`, not `.invalidUIElement`, so
        // without this a ghost keeps its slot and the status icon keeps
        // showing it until the pid is recycled.
        if !processAlive { return .dead }
        if appWindowsError == .success, appWindowMatch == false { return .dead }
        return .unknown
    }

    /// The window server's whole window list, as the ids it knows windows
    /// by. `.optionAll` includes the windows the user cannot see right now
    /// (another Space, minimized, an app hidden with `⌘H`), which is what
    /// makes absence here mean gone rather than merely offscreen. Nil when
    /// the server will not answer, which is never taken as absence.
    static func listedWindowNumbers() -> Set<CGWindowID>? {
        guard
            let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
                as? [[String: Any]]
        else { return nil }
        var numbers = Set<CGWindowID>(minimumCapacity: list.count)
        for window in list {
            guard let number = window[kCGWindowNumber as String] as? NSNumber
            else { continue }
            numbers.insert(CGWindowID(truncating: number))
        }
        return numbers
    }

    /// The window's `CGWindowID` — the id the window server lists it under.
    /// It is the only way to tie a window handle to that list, and an
    /// unreadable answer only costs the handle fast death confirmation.
    /// Read at adoption, while the element still answers: at death time
    /// it is already gone.
    ///
    /// Two reads, in order. The `AXWindowNumber` attribute is the
    /// official one, but macOS builds have stopped answering it to every
    /// assistive client — TextEdit and Terminal both return
    /// `.attributeUnsupported` (−25205), which silently degraded the
    /// death oracle to the full confirmation window on every close. The
    /// HIServices entry point `_AXUIElementGetWindow` reads the same id
    /// without the attribute; it is the route yabai-class managers use
    /// and it answers where the attribute does not. An OS that drops the
    /// symbol degrades back to the attribute path instead of crashing.
    /// Like the SkyLight table above, the symbol is looked up with
    /// `dlsym`, never linked.
    static func windowNumber(of element: AXUIElement?) -> CGWindowID? {
        guard let element else { return nil }
        var value: CFTypeRef?
        if
            AXUIElementCopyAttributeValue(
                element, windowNumberAttribute as CFString, &value) == .success,
            let number = value as? NSNumber
        {
            return CGWindowID(truncating: number)
        }
        return privateWindowID(of: element)
    }

    private typealias AXGetWindowFn = @convention(c) (
        AXUIElement, UnsafeMutablePointer<CGWindowID>
    ) -> AXError

    /// The HIServices private symbol, resolved once from the process's
    /// own loaded frameworks (HIServices ships inside
    /// ApplicationServices, which this file already imports and links).
    private static let getWindowSymbol: UnsafeMutableRawPointer? = dlsym(
        dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow")

    private static func privateWindowID(of element: AXUIElement) -> CGWindowID? {
        guard let symbol = getWindowSymbol,
            let getWindow = unsafeBitCast(symbol, to: AXGetWindowFn?.self)
        else { return nil }
        var id = CGWindowID()
        return getWindow(element, &id) == .success && id != 0 ? id : nil
    }

    /// The AXTabGroup child token of a visible Terminal window, or nil for
    /// an app/window with no tab group (a single-tab Terminal window has
    /// none either). Terminal shows one tab window at a time and swaps
    /// which one is listed when a tab opens, closes, or is selected; the
    /// tab group element and its token survive the swap while two or more
    /// tabs remain. Read only when the owning app is Terminal, so apps
    /// with ordinary windows pay no extra AX round trip.
    static func tabGroupToken(of element: AXUIElement?) -> UInt? {
        guard let element else { return nil }
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                element, kAXChildrenAttribute as CFString, &value) == .success,
            let children = value as? [AXUIElement]
        else { return nil }
        for child in children {
            Self.applyMessagingTimeout(child)
            var roleValue: CFTypeRef?
            guard
                AXUIElementCopyAttributeValue(
                    child, kAXRoleAttribute as CFString, &roleValue) == .success,
                let role = roleValue as? String, role == "AXTabGroup"
            else { continue }
            return UInt(CFHash(child))
        }
        return nil
    }

    /// Whether `pid` still exists. `NSRunningApplication` knows every
    /// live process that can own a window; the `kill(pid, 0)` probe
    /// covers the rest, and its errno separates "gone" (ESRCH) from
    /// "exists but not ours to signal" (EPERM), which must not read as
    /// death.
    static func processExists(_ pid: pid_t) -> Bool {
        if NSRunningApplication(processIdentifier: pid) != nil { return true }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    // MARK: Geometry

    /// Frame of a window in AppKit global coordinates (bottom-left origin).
    /// The AX position attribute is the top-left corner in top-left-origin
    /// global coordinates, so the y axis must be converted here; everything
    /// downstream (layout, drag detection, echo suppression) speaks AppKit.
    fileprivate static func frame(of element: AXUIElement) -> CGRect? {
        guard
            let axOrigin = readPoint(element, positionAttribute),
            let size = readSize(element, sizeAttribute),
            let primaryTop = NSScreen.screens.first?.frame.maxY
        else { return nil }
        return appKitFrame(
            axOrigin: axOrigin, size: size, primaryTop: primaryTop)
    }

    /// The frame from a position the caller already read, avoiding a
    /// second position round trip on the liveness probe's success path.
    /// The y-flip needs the primary screen's top edge: with no screen
    /// reported there is no coordinate space to convert into.
    private static func frame(
        of element: AXUIElement, positionValue: CFTypeRef?
    ) -> CGRect? {
        guard
            let axOrigin = point(from: positionValue),
            let size = readSize(element, sizeAttribute),
            let primaryTop = NSScreen.screens.first?.frame.maxY
        else { return nil }
        return appKitFrame(
            axOrigin: axOrigin, size: size, primaryTop: primaryTop)
    }


    // MARK: AX transient failures (pure policy, unit-tested without AX)

    /// Retry policy for AX writes. A write fails either because the app
    /// refused (permanent: retrying changes nothing) or because its main
    /// thread was momentarily unable to service the message (`.cannotComplete`:
    /// busy, beachballing, mid-launch). Only the
    /// transient class retries, with a short backoff, on the calling
    /// thread: hotkey handling already blocks the main runloop on the AX
    /// round-trip itself, and an asynchronous retry would break the
    /// placement's synchronous all-or-nothing writes.
    enum AXWrite {
        /// The error class worth retrying: the app could not complete the
        /// request right now. Everything else (unsupported attribute,
        /// disabled API, invalid element) is a permanent refusal.
        static func isRetryable(_ error: AXError) -> Bool {
            error == .cannotComplete
        }

        /// Total attempts per write: one initial try plus two retries.
        /// More retries would stack multi-second latencies onto a single
        /// hotkey press for an app that is genuinely stuck.
        static let maxAttempts = 3

        /// Backoff before the first retry. Doubles per attempt; the total
        /// added latency across a fully-retried write is 0.3s.
        static let baseDelay: TimeInterval = 0.1

        /// Whether a failed write pair needs the already-landed position
        /// rolled back. The size write is mandatory, so a landed position
        /// plus any failure means the window is half-moved unless the
        /// caller restores the previous origin.
        static func needsPositionRestore(positionLanded: Bool, failed: Bool) -> Bool {
            positionLanded && failed
        }

        /// Wait before retrying after `attempt` (0-indexed) failed.
        static func delay(forAttempt attempt: Int) -> TimeInterval {
            baseDelay * pow(2, Double(attempt))
        }

        /// Runs `operation` up to `maxAttempts` times, retrying only
        /// retryable errors with backoff. Returns nil on success, else
        /// the last error (retryable or not; callers only distinguish
        /// success, but the code is kept for logging and tests).
        /// `sleep` is injectable so tests can observe the backoff without
        /// waiting on real time.
        static func retrying(
            operation: () -> AXError,
            sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
        ) -> AXError? {
            var lastError: AXError?
            for attempt in 0..<maxAttempts {
                let error = operation()
                if error == .success { return nil }
                lastError = error
                guard isRetryable(error), attempt < maxAttempts - 1 else { break }
                sleep(delay(forAttempt: attempt))
            }
            return lastError
        }
    }

    // MARK: AXObserver registration (pure policy, unit-tested without AX)

    /// Bookkeeping for per-window change notifications. The adapter owns
    /// the AX objects; this decides what a registration request needs and
    /// remembers what the objects cannot answer: which element keys are
    /// observed (re-tiling must not double-register) and which processes
    /// own a shared observer (registrations outlive untiled records, so an
    /// observer is created once per pid and reused).
    ///
    /// Only a *landed* registration counts as observed. Remembering an
    /// attempt that failed would lock that window out of drag-resize for
    /// the life of the process: the next `observe` for the same element
    /// would read it as already registered, return without doing anything,
    /// and nothing on screen would say so.
    struct ObservationRegistry {
        /// What the adapter must do for a registration request.
        enum Step: Equatable {
            /// Observed already, or an attempt is still in flight.
            case skip
            /// The pid has no observer yet: create one, then register.
            case createObserver
            /// The pid's shared observer exists: register on it.
            case register
        }

        /// How the AX calls for one attempt turned out.
        enum Outcome: Equatable {
            /// Every notification is in place: remember the key.
            case registered
            /// The observer exists, but at least one notification could not
            /// be registered. Forget the attempt, so a later `observe`
            /// retries, and keep the observer shareable.
            case registrationFailed
            /// There was no observer to register on (creation failed, or the
            /// object was already gone). Forget the attempt and the pid's
            /// observer, so the retry creates one.
            case observerUnavailable
        }

        private var observerPIDs: Set<pid_t> = []
        private var registeredKeys: [UInt: pid_t] = [:]
        private var pendingKeys: Set<UInt> = []

        /// Whether `AXObserverAddNotification` left the notification in
        /// place. `.notificationAlreadyRegistered` counts: the retry after
        /// a partial failure re-adds what the first attempt already landed,
        /// and reading that as failure would retry forever.
        static func addSucceeded(_ status: AXError) -> Bool {
            status == .success || status == .notificationAlreadyRegistered
        }

        /// Decides the step for `key` on `pid` and marks the attempt
        /// pending, so a re-entrant `observe` (the same element requested
        /// twice before the AX calls return) cannot double-register.
        mutating func begin(key: UInt, pid: pid_t) -> Step {
            guard needsWork(key: key) else {
                return .skip
            }
            pendingKeys.insert(key)
            return observerPIDs.contains(pid) ? .register : .createObserver
        }

        /// Records how the attempt ended and releases the key's pending
        /// slot, so a key that failed can be attempted again.
        mutating func finish(key: UInt, pid: pid_t, outcome: Outcome) {
            pendingKeys.remove(key)
            switch outcome {
            case .registered:
                registeredKeys[key] = pid
                observerPIDs.insert(pid)
            case .registrationFailed:
                observerPIDs.insert(pid)
            case .observerUnavailable:
                observerPIDs.remove(pid)
            }
        }

        /// Forgets one released handle's key. The pid's shared observer
        /// stays (its other windows still use it); the key must not, so a
        /// window re-tiled under a fresh handle can register again.
        /// Forgets one element key. The registry is keyed by CFHash, not
        /// pid: a pid's shared observer outlives any one window, and only
        /// `forget(pid:)` drops the observer's own rows.
        mutating func forget(key: UInt) {
            registeredKeys[key] = nil
            pendingKeys.remove(key)
        }

        /// Whether the element's change notifications are registered.
        func isObserved(key: UInt) -> Bool { registeredKeys[key] != nil }

        /// Whether a registration request for `key` has anything to do:
        /// neither registered nor an attempt still in flight.
        func needsWork(key: UInt) -> Bool {
            registeredKeys[key] == nil && !pendingKeys.contains(key)
        }

        /// Forgets a pid's observer and returns the element keys that were
        /// registered on it, so the caller can drop the object they were
        /// served by. Other pids keep their keys and their observer: this
        /// is a process leaving, not a registry reset.
        mutating func forget(pid: pid_t) -> [UInt] {
            observerPIDs.remove(pid)
            let keys = registeredKeys.filter { $0.value == pid }.map(\.key)
            for key in keys { registeredKeys[key] = nil }
            return keys
        }
    }

    // MARK: Geometry (pure conversions, unit-tested without AX)

    /// AppKit global frame (bottom-left origin) for an AX top-left origin
    /// and size. `primaryTop` is the primary screen's top edge in AppKit
    /// coordinates; AX y counts down from that top. Pure so the subtle
    /// y-flip is testable without AX elements or attached displays.
    static func appKitFrame(
        axOrigin: CGPoint, size: CGSize, primaryTop: CGFloat
    ) -> CGRect {
        CGRect(
            x: axOrigin.x,
            y: primaryTop - axOrigin.y - size.height,
            width: size.width,
            height: size.height)
    }

    /// AX top-left point (top-left-origin global coordinates) for an AppKit
    /// global frame. `primaryTop` as in `appKitFrame(axOrigin:size:primaryTop:)`.
    static func axTopLeft(of nsFrame: CGRect, primaryTop: CGFloat) -> CGPoint {
        CGPoint(x: nsFrame.minX, y: primaryTop - nsFrame.maxY)
    }

    // MARK: AXValue plumbing

    private static let positionAttribute = kAXPositionAttribute
    private static let sizeAttribute = kAXSizeAttribute
    /// The private attribute naming the window server's own id for the
    /// window (`CGWindowID`). Undocumented but stable for a decade, and
    /// resolved by read rather than by symbol, so a future OS that drops
    /// it degrades to the timed death confirmation.
    private static let windowNumberAttribute = "AXWindowNumber"
    private static let pointType = AXValueType(rawValue: kAXValueCGPointType)!
    private static let sizeType = AXValueType(rawValue: kAXValueCGSizeType)!

    fileprivate static func pointValue(_ p: CGPoint) -> AXValue? {
        var value = p
        return AXValueCreate(pointType, &value)
    }

    fileprivate static func sizeValue(_ s: CGSize) -> AXValue? {
        var value = s
        return AXValueCreate(sizeType, &value)
    }

    fileprivate static func readPoint(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        guard let axValue = readAXValue(element, attribute) else { return nil }
        var point = CGPoint()
        guard AXValueGetValue(axValue, pointType, &point) else { return nil }
        return point
    }

    /// A point already read from an attribute, without another AX call.
    private static func point(from value: CFTypeRef?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint()
        guard AXValueGetValue(value as! AXValue, pointType, &point) else {
            return nil
        }
        return point
    }

    private static func readSize(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        guard let axValue = readAXValue(element, attribute) else { return nil }
        var size = CGSize()
        guard AXValueGetValue(axValue, sizeType, &size) else { return nil }
        return size
    }

    /// Reads an attribute expected to hold an AXValue, verifying the type
    /// before casting (AX returns whatever the app provides).
    private static func readAXValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        var value: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
            let raw = value,
            CFGetTypeID(raw) == AXValueGetTypeID()
        else { return nil }
        return (raw as! AXValue)
    }
}
