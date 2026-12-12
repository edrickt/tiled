import AppKit
import CoreGraphics

/// The one owner of display + Mission Control Space identity: the canvas
/// table, the stale marks, the last focused canvas, the last display the
/// cursor was seen on, visibility, the withheld-Space fallback, and the
/// one visible-canvas enumeration.
///
/// Every surface that used to answer "which canvas is this display
/// showing" resolved it privately and some disagreed. This type is that
/// one answer: `key(for:)` resolves a display's current canvas,
/// `focusedKey()` the canvas focus acts on, and `visibleKeys()` the ones
/// actions and the manage list enumerate without writing a hidden canvas
/// blind. Canvas records remain the only owner of which canvas a window
/// lives on; this table is keyed by display + Space, never by window.
final class CanvasDirectory {
    private let screens: ScreenProvider
    /// The Mission Control Space shown on a display, or nil when the
    /// window server withholds it.
    private let activeSpace: (CGDirectDisplayID) -> SpaceID?
    /// The focused window and its geometry: focus resolution needs the
    /// live frame, then the pre-tile frame.
    private let focusedWindow: () -> WindowHandle?
    private let frameOf: (WindowHandle) -> CGRect?
    private let preTileFrameOf: (WindowHandle) -> CGRect?
    /// The layout a canvas adopts when first established. Read live so a
    /// Features change reaches canvases created after it without a
    /// directory rebuild; canvases already in the table keep their own.
    private let defaultLayout: () -> LayoutKind
    /// The empty space between tiles, in points, stamped onto a canvas
    /// every time it is mutated so a Features change reaches the next
    /// reassert. Read live for the same reason as `defaultLayout`.
    private let windowGap: () -> CGFloat
    /// Drops the production display memo before a canvas mutation reads
    /// the screen list. A Dock or menu-bar change can post no display
    /// notification, so the memoized provider must be refreshed at action
    /// time; an injected provider is already live and leaves this empty.
    private let refreshScreens: () -> Void
    /// Wall clock for the aged last-known Space. When the window server
    /// cannot name a display's active Space, the last answer is trusted
    /// for this long: long enough to ride out a transient read, short
    /// enough that a display whose Space really changed cannot keep
    /// writing the old canvas indefinitely.
    private let now: () -> Date
    private var lastKnownSpaces: [ScreenID: (space: SpaceID, at: Date)] = [:]

    /// Per-canvas tiling spaces: each display's each Mission Control
    /// Space runs its own occupancy, records, expansion, splitters, undo
    /// chapters, and transient notices.
    private var spaces: [TilingSpaceKey: TilingSpace] = [:]
    /// Known canvases whose geometry was invalidated by a display change
    /// while the Space was hidden. They are re-asserted when shown again:
    /// writing an off-Space window risks moving it to the active Space,
    /// so a hidden canvas waits instead of being corrected in the dark.
    private var staleSpaces: Set<TilingSpaceKey> = []
    /// Last focused canvas (display plus Mission Control Space) observed
    /// through the gateway. The first focus callback always reports; later
    /// moves within one canvas are filtered so an AX event per window
    /// switch never turns into UI work.
    private var lastFocusedSpace: TilingSpaceKey?
    private var hasResolvedFocusedSpace = false
    /// Last display the cursor was resolved on, mirroring the focus pair's
    /// first-report contract. This one value is both the dedupe baseline
    /// and the depicted display.
    private var lastCursorScreen: ScreenID?
    private var hasResolvedCursorScreen = false

    init(
        screens: @escaping ScreenProvider,
        activeSpace: @escaping (CGDirectDisplayID) -> SpaceID?,
        focusedWindow: @escaping () -> WindowHandle?,
        frameOf: @escaping (WindowHandle) -> CGRect?,
        preTileFrameOf: @escaping (WindowHandle) -> CGRect?,
        refreshScreens: @escaping () -> Void = {},
        defaultLayout: @escaping () -> LayoutKind = { .fresh },
        windowGap: @escaping () -> CGFloat = { 0 },
        now: @escaping () -> Date = Date.init
    ) {
        self.screens = screens
        self.activeSpace = activeSpace
        self.focusedWindow = focusedWindow
        self.frameOf = frameOf
        self.preTileFrameOf = preTileFrameOf
        self.refreshScreens = refreshScreens
        self.defaultLayout = defaultLayout
        self.windowGap = windowGap
        self.now = now
    }

    // MARK: Canvas table

    /// The canvas for `space`, for reading: an unknown key yields a fresh
    /// empty canvas rather than nil. Mutations go through `withCanvas` (or
    /// `modifyCanvas` for a canvas that must already exist); anything
    /// written into the returned value is discarded.
    func canvas(for space: TilingSpaceKey) -> TilingSpace {
        spaces[space] ?? makeCanvas()
    }

    func storedCanvas(for space: TilingSpaceKey) -> TilingSpace? {
        spaces[space]
    }

    var allCanvases: [TilingSpaceKey: TilingSpace] { spaces }

    var allKeys: [TilingSpaceKey] { Array(spaces.keys) }

    /// One canvas mutation funnel: the display memo is dropped and the
    /// stored frame is re-resolved from the live display set first, so a
    /// Dock toggle that fired no display-change notification never leaves
    /// an action sized from stale geometry; an existing canvas is then
    /// updated in place, a new one established with its own display's
    /// visible frame. The tile gap is stamped here for the same reason: it
    /// is geometry every rect derives from, and a setting change must
    /// reach the next reassert without a restart. Every state change goes
    /// through here so no surface can write around the stored frame.
    @discardableResult
    func withCanvas<T>(
        _ space: TilingSpaceKey, refresh: Bool = true,
        _ body: (inout TilingSpace) -> T
    ) -> T {
        if refresh { refreshFrames([space]) }
        var value = spaces[space] ?? establishedCanvas(for: space)
        value.windowGap = windowGap()
        let result = body(&value)
        spaces[space] = value
        return result
    }

    /// Updates a canvas that already exists, without establishing one.
    func modifyCanvas(_ space: TilingSpaceKey, _ body: (inout TilingSpace) -> Void) {
        guard var value = spaces[space] else { return }
        body(&value)
        spaces[space] = value
    }

    /// Canvases whose display is attached and whose Space id the window
    /// server no longer lists. A key with no Space (withheld) or a display
    /// the inventory omits is never retired.
    func vanishedCanvases(
        known: [CGDirectDisplayID: Set<SpaceID>]
    ) -> [TilingSpaceKey] {
        guard !known.isEmpty else { return [] }
        let displayIDs = Dictionary(
            uniqueKeysWithValues: screens().map { ($0.id, $0.displayID) })
        return spaces.keys.filter { key in
            guard
                let screen = key.screen,
                let space = key.space,
                let displayID = displayIDs[screen],
                let existing = known[displayID]
            else { return false }
            return !existing.contains(space)
        }.sorted(by: Self.spaceOrder)
    }

    /// Drops a retired canvas and its identity bookkeeping. Ownership is
    /// derived from the canvas table, so the records go with it.
    func dropCanvas(_ space: TilingSpaceKey) {
        spaces[space] = nil
        staleSpaces.remove(space)
        if lastFocusedSpace == space { lastFocusedSpace = nil }
    }

    /// The canvas holding a managed window's record, or nil when untiled.
    /// Ownership is derived here and nowhere else.
    func owner(of id: WindowID) -> TilingSpaceKey? {
        spaces.first(where: { $0.value.record(of: id) != nil })?.key
    }

    // MARK: Display + Space resolution

    /// Canvas key for a display right now. A nil screen falls back to the
    /// main display, then the display-less key; an unknown screen keeps
    /// its own key (callers that must clamp check attachment first).
    func key(for screen: ScreenID?) -> TilingSpaceKey {
        let resolved = screen ?? screens().first?.id
        return TilingSpaceKey(
            screen: resolved, space: readActiveSpaceID(on: resolved))
    }

    /// Canvas for a tiling request: an owned canvas wins (a tiled window
    /// never migrates mid-session) while its display is attached, else the
    /// display showing the live frame, else the pre-tile frame's display,
    /// else the focused canvas. A canvas whose display is absent cannot
    /// be written, and the OS has moved its windows onto an attached
    /// display, so the request re-homes the window by its live frame; the
    /// absent canvas keeps its other state for the display's return.
    func keyForRequester(
        owned: TilingSpaceKey?, frame: CGRect?, preTileFrame: CGRect?
    ) -> TilingSpaceKey {
        if let owned, isDisplayAttached(owned.screen) {
            return healedWithheldCanvas(owned)
        }
        if let frame, let info = screenInfo(for: frame) {
            return key(for: info.id)
        }
        if let preTileFrame, preTileFrame != .zero,
            let info = screenInfo(for: preTileFrame)
        {
            return key(for: info.id)
        }
        return focusedKey()
    }

    /// Re-keys a display's withheld-Space fallback onto the Space the
    /// display now names.
    ///
    /// A window tiled while the window server withheld the Space id lives
    /// on the per-display fallback canvas. Once the display names its
    /// Space, `isVisible` treats that canvas as hidden forever (writing an
    /// off-Space window can pull it onto the visible Space), so every slot
    /// request from its windows committed state and deferred, while the
    /// receipt told the user the Space they were looking at was not
    /// visible. The fallback only ever holds windows that were tiled while
    /// that display's Space id was unreadable, i.e. windows on the Space
    /// now named, so the canvas is simply re-keyed. Its records (and their
    /// pre-tile frames) move with it, and nothing on screen moves.
    ///
    /// Only a named canvas with no content is re-keyed. Stored layout and
    /// splitter positions count as content like a splitter backup: an
    /// empty canvas switched to Sixths or with dragged fractions is still
    /// the user's choice, and silently replacing it would lose that. When
    /// the named canvas holds anything the fallback stays and its requests
    /// keep deferring; that tradeoff is deliberate — a stale canvas the
    /// manage list can still untile is better than silently merging
    /// incompatible occupancy.
    ///
    /// Undo chapters are retagged with the new key while their records
    /// move. Each chapter entry names the canvas its window returns to; an
    /// entry left on the removed key would re-create the withheld canvas
    /// on undo and defer its writes against a Space the display no longer
    /// shows. Other canvases' tags and legacy nil tags are untouched.
    private func healedWithheldCanvas(_ key: TilingSpaceKey) -> TilingSpaceKey {
        guard key.space == nil, let screen = key.screen,
            let space = readActiveSpaceID(on: screen),
            var canvas = spaces[key]
        else { return key }
        let named = TilingSpaceKey(screen: screen, space: space)
        // Only an empty named canvas is replaced: it may already carry a
        // layout choice, splitter positions or a backup, retained deferred
        // work, an expansion, or a notice, and dropping any of those would
        // be a silent loss. Two populated canvases would have to merge
        // occupancy, and a stale canvas the manage list can still untile is
        // the better failure.
        if let existing = spaces[named], !existing.holdsNothing(
            defaultLayout: defaultLayout())
        {
            return key
        }
        canvas.undoStack = canvas.undoStack.map { chapter in
            (snapshot: chapter.snapshot.map { entry in
                guard entry.space == key else { return entry }
                var retagged = entry
                retagged.space = named
                return retagged
            }, requester: chapter.requester)
        }
        spaces[key] = nil
        spaces[named] = canvas
        if staleSpaces.remove(key) != nil { staleSpaces.insert(named) }
        if lastFocusedSpace == key { lastFocusedSpace = named }
        return named
    }

    /// The canvas a hotkey acts on: the focused window's display plus the
    /// Space shown there.
    func focusedKey() -> TilingSpaceKey {
        actionKey(for: focusedScreenID())
    }

    /// The canvas a display-scoped read or action resolves: the named
    /// canvas when it holds anything, else the display's withheld-Space
    /// canvas. Without the fallback, the first successful Space lookup
    /// after a withheld period would strand every window tiled during it.
    func actionKey(for screen: ScreenID?) -> TilingSpaceKey {
        let identified = key(for: screen)
        if let canvas = spaces[identified], canvas.holdsAnything {
            return identified
        }
        return withheldCanvas(on: identified.screen) ?? identified
    }

    /// The focused display: the focused window's live frame's display,
    /// else its pre-tile frame's display, else the main display.
    func focusedScreenID() -> ScreenID? {
        let infos = screens()
        guard !infos.isEmpty else { return nil }
        if let handle = focusedWindow() {
            if let frame = frameOf(handle),
                let info = screenInfo(for: frame)
            { return info.id }
            if let frame = preTileFrameOf(handle), frame != .zero,
                let info = screenInfo(for: frame)
            { return info.id }
        }
        return infos.first?.id
    }

    /// The provider-backed screen showing the largest share of `frame`,
    /// else the screen containing its midpoint; nil when no display owns
    /// the frame. Unlike `screenInfo(for:)` there is no main-screen policy
    /// fallback, so a caller with its own fallback (the birth path's
    /// cursor display) can distinguish "no display owns this frame" from
    /// "the main display by policy".
    func owningScreenInfo(for frame: CGRect) -> ScreenInfo? {
        let infos = screens()
        if let index = Self.owningScreenIndex(frames: infos.map(\.frame), for: frame) {
            return infos[index]
        }
        if let index = Self.midpointScreenIndex(frames: infos.map(\.frame), for: frame) {
            return infos[index]
        }
        return nil
    }

    /// The provider-backed screen owning `frame`, or the main screen when
    /// nothing overlaps (off-screen or inter-Space windows still tile
    /// somewhere sane). Nil only when the provider reports no displays.
    func screenInfo(for frame: CGRect) -> ScreenInfo? {
        owningScreenInfo(for: frame) ?? screens().first
    }

    /// The canvas currently shown on every display, in screen order, plus
    /// each display's withheld-Space canvas when it still holds windows or
    /// chapters. The named canvases come first — the manage list's order —
    /// then the withheld fallbacks, one display at a time. With no
    /// displays, every remembered canvas is enumerated (the manage list's
    /// historical view); with none remembered, the display-less fallback
    /// keeps actions working.
    func visibleKeys() -> [TilingSpaceKey] {
        let infos = screens()
        guard !infos.isEmpty else {
            if spaces.isEmpty { return [key(for: nil)] }
            return spaces.keys.sorted(by: Self.spaceOrder)
        }
        var keys: [TilingSpaceKey] = []
        for info in infos {
            let identified = key(for: info.id)
            if !keys.contains(identified) { keys.append(identified) }
        }
        for info in infos {
            // A withheld-Space canvas stays enumerated even after the
            // display names a Space: it is the same display's fallback,
            // and its windows must stay reachable from the manage list.
            if let fallback = withheldCanvas(on: info.id),
                !keys.contains(fallback)
            {
                keys.append(fallback)
            }
        }
        return keys
    }

    /// Canvases of displays that are no longer attached and still hold
    /// windows or chapters, in stable display + Space order. They are
    /// never written, but the manage list enumerates them so their windows
    /// stay reachable until the display returns or the window is re-homed.
    func absentKeys() -> [TilingSpaceKey] {
        spaces
            .filter { key, canvas in
                key.screen != nil && !isDisplayAttached(key.screen)
                    && canvas.holdsAnything
            }
            .keys.sorted(by: Self.spaceOrder)
    }

    /// Whether `space` is the canvas the user can see right now.
    ///
    /// A key with no display (headless tests, `TilingSpaceKey.displayless`)
    /// is genuinely display-less: there is no hidden canvas to protect, so
    /// it stays visible. A key whose display is no longer attached is never
    /// visible, even when its Space id is withheld: its stored frame may
    /// already belong to another display, so writing it would lay the
    /// window out against the wrong geometry. On an attached display, an
    /// identified canvas is visible when it is the Space shown there. A
    /// withheld canvas is visible only while the window server cannot name
    /// the visible Space at all: the unnameable answer is the same fallback
    /// a withheld id is, so the write proceeds. Once the display names a
    /// Space, its old withheld canvas is a stale fallback kept for the
    /// manage list and defers writes like any hidden canvas. An unnameable
    /// read uses the display's last named Space for a short lifetime; past
    /// it, an identified canvas is unknown and cannot be written blind,
    /// while the withheld fallback stays visible.
    func isVisible(_ space: TilingSpaceKey) -> Bool {
        guard let screen = space.screen else { return true }
        guard screens().contains(where: { $0.id == screen }) else { return false }
        guard let current = readActiveSpaceID(on: screen) else {
            // Unknown current Space: the withheld fallback is the canvas
            // an action writes, so it stays visible. An identified canvas
            // is visible only if it is the last Space the display named,
            // and only while that answer is still fresh; an older or
            // never-known answer cannot confirm it.
            if space.space == nil { return true }
            return activeSpaceID(on: screen) == space.space
        }
        guard let id = space.space else {
            // The display names a Space, so the withheld fallback is not
            // the canvas the user is looking at.
            return false
        }
        return current == id
    }

    /// The visible frame of a canvas's own display: the one geometry every
    /// rect on that canvas derives from. A display-less key, or one whose
    /// display is detached, uses the main screen, then the live main
    /// screen, then zero; `refreshFrames` skips a detached display, so the
    /// fallback is never written back over a returned display's frame.
    func visibleFrame(for space: TilingSpaceKey) -> CGRect {
        if let screen = space.screen,
            let info = screens().first(where: { $0.id == screen })
        {
            return info.visibleFrame
        }
        return screens().first?.visibleFrame
            ?? NSScreen.main?.visibleFrame ?? .zero
    }

    /// The full frame of a canvas's own display, menu bar and Dock
    /// included: the geometry a native fullscreen window covers. The
    /// drag loop compares candidate frames against it so a fullscreen
    /// transition never reads as a user gesture. Same fallback chain as
    /// `visibleFrame(for:)`.
    func screenFrame(for space: TilingSpaceKey) -> CGRect {
        if let screen = space.screen,
            let info = screens().first(where: { $0.id == screen })
        {
            return info.frame
        }
        return screens().first?.frame
            ?? NSScreen.main?.frame ?? .zero
    }

    // MARK: Stale marks and frame refresh

    /// Whether a canvas's own display is currently attached. A key with no
    /// screen is genuinely display-less: it has no display to be absent,
    /// so the main-screen fallback still applies.
    func isDisplayAttached(_ screen: ScreenID?) -> Bool {
        guard let screen else { return true }
        return screens().contains { $0.id == screen }
    }

    /// Re-resolves the stored visible frame of the named canvases: the
    /// refresh half of a display change, a swipe back, and every canvas
    /// mutation. The display list is refreshed first, before any read, so
    /// a Dock or menu-bar change that posted no notification cannot size
    /// an action from the memo's stale geometry. A canvas whose display is
    /// absent keeps the geometry it had; it is re-resolved on replug. Keys
    /// without a canvas yet resolve on first use.
    func refreshFrames(_ keys: [TilingSpaceKey]) {
        refreshScreens()
        for key in keys where spaces[key] != nil {
            guard isDisplayAttached(key.screen) else { continue }
            spaces[key]?.visibleFrame = visibleFrame(for: key)
        }
    }

    func refreshAllFrames() {
        refreshFrames(allKeys)
    }

    func markStale(_ space: TilingSpaceKey) {
        staleSpaces.insert(space)
    }

    func markAllStale() {
        staleSpaces.formUnion(spaces.keys)
    }

    func clearStale(_ space: TilingSpaceKey) {
        staleSpaces.remove(space)
    }

    func isMarkedStale(_ space: TilingSpaceKey) -> Bool {
        staleSpaces.contains(space)
    }

    // MARK: Focus tracking

    /// Records the focused canvas, returning whether it moved from the
    /// last resolved one. The first callback always reports.
    func noteFocusedKey(_ key: TilingSpaceKey) -> Bool {
        guard !hasResolvedFocusedSpace || key != lastFocusedSpace else {
            return false
        }
        hasResolvedFocusedSpace = true
        lastFocusedSpace = key
        return true
    }

    // MARK: Cursor tracking

    /// Records the display the cursor is on, returning whether it moved
    /// from the last resolved one. The first resolution always reports;
    /// a point over no display (a seam gap, Mission Control zoom, a
    /// mid-rearrange) is ignored and never stored.
    func noteCursor(at point: CGPoint) -> Bool {
        let infos = screens()
        guard
            let index = Self.containingScreenIndex(frames: infos.map(\.frame), for: point),
            !hasResolvedCursorScreen || infos[index].id != lastCursorScreen
        else { return false }
        hasResolvedCursorScreen = true
        lastCursorScreen = infos[index].id
        return true
    }

    /// The canvas the status glyph depicts: the stored cursor display
    /// through the same `actionKey` fallback as every display-scoped read,
    /// so the withheld-Space fallback applies identically.
    func cursorKey() -> TilingSpaceKey {
        actionKey(for: isDisplayAttached(lastCursorScreen) ? lastCursorScreen : nil)
    }

    // MARK: Private resolution

    /// How long a display's last successfully-read Space may stand in for
    /// an unreadable one. Longer than a transient AX/SkyLight hiccup and
    /// shorter than a user's Space switch, which posts its own change.
    static let lastKnownSpaceLifetime: TimeInterval = 2.0

    /// The display's current active Space, recorded for the aged
    /// fallback. Key resolution uses this live answer: when the server
    /// withholds it, a request belongs to the withheld fallback, exactly
    /// as before the cache existed.
    private func readActiveSpaceID(on screen: ScreenID?) -> SpaceID? {
        guard let screen,
            let info = screens().first(where: { $0.id == screen })
        else { return nil }
        guard let read = activeSpace(info.displayID) else { return nil }
        lastKnownSpaces[screen] = (read, now())
        return read
    }

    /// The display's current active Space, or the last one it named within
    /// `lastKnownSpaceLifetime` when the current read is unnameable. This
    /// is the visibility answer for an identified canvas: a hiccup keeps
    /// the canvas the user is looking at visible, but an expired answer
    /// cannot confirm it.
    private func activeSpaceID(on screen: ScreenID?) -> SpaceID? {
        if let current = readActiveSpaceID(on: screen) { return current }
        guard let screen, let remembered = lastKnownSpaces[screen],
            now().timeIntervalSince(remembered.at) < Self.lastKnownSpaceLifetime
        else { return nil }
        return remembered.space
    }

    /// A display's withheld-Space canvas, when it still holds windows or
    /// chapters. It stays reachable or its windows vanish from the menu
    /// and bulk actions; once the display names a Space it is a stale
    /// fallback, so writes to it defer like any hidden canvas.
    private func withheldCanvas(on screen: ScreenID?) -> TilingSpaceKey? {
        guard let screen else { return nil }
        let key = TilingSpaceKey(screen: screen, space: nil)
        guard let canvas = spaces[key], canvas.holdsAnything else { return nil }
        return key
    }

    /// Every visible canvas's refusal, in stable display + Space order.
    /// Deliberately not `visibleKeys()`: a canvas whose only trace is an
    /// error (a refused expand leaves an untiled record, no slot and no
    /// chapter behind) still owes the menu its row.
    func visibleErrors() -> [(space: TilingSpaceKey, error: String)] {
        spaces
            .compactMap { key, canvas -> (space: TilingSpaceKey, error: String)? in
                guard let error = canvas.error, isVisible(key) else { return nil }
                return (space: key, error: error)
            }
            .sorted { Self.spaceOrder($0.space, $1.space) }
    }

    /// A brand-new canvas with its visible frame resolved from its own
    /// display. Existing canvases keep their frame until a refresh event.
    private func establishedCanvas(for space: TilingSpaceKey) -> TilingSpace {
        var canvas = makeCanvas()
        canvas.visibleFrame = visibleFrame(for: space)
        return canvas
    }

    /// A canvas that has not adopted anything yet: the stored default
    /// layout, no geometry beyond the caller's resolution. `setLayout` is
    /// safe here because the board is empty by construction.
    private func makeCanvas() -> TilingSpace {
        var canvas = TilingSpace()
        canvas.state.setLayout(defaultLayout())
        return canvas
    }

    /// Stable menu order for canvases: display first, then Space.
    private static func spaceOrder(_ a: TilingSpaceKey, _ b: TilingSpaceKey) -> Bool {
        let left = a.screen?.rawValue ?? -1
        let right = b.screen?.rawValue ?? -1
        if left != right { return left < right }
        return (a.space?.rawValue ?? 0) < (b.space?.rawValue ?? 0)
    }

    // MARK: Pure screen ownership

    /// Index of the screen showing the largest share of `frame`, so
    /// straddles resolve to the mostly-visible side and never jitter on
    /// the midpoint. Compared by intersection *area*, not width:
    /// vertically stacked displays at equal widths produce equal-width
    /// intersections, so a width-only comparison always returns the first
    /// screen. Ties resolve to the first screen; zero-area intersections
    /// and zero-overlap yield nil, and the caller falls back to the
    /// midpoint screen, then main.
    static func owningScreenIndex(frames: [CGRect], for frame: CGRect) -> Int? {
        let areas = frames.map { rect -> CGFloat in
            let overlap = rect.intersection(frame)
            guard !overlap.isNull else { return 0 }
            return overlap.width * overlap.height
        }
        guard
            let largest = areas.enumerated().max(by: { $0.element < $1.element }),
            largest.element > 0
        else { return nil }
        return largest.offset
    }

    /// Index of the screen containing the frame's midpoint, used when no
    /// screen shows a majority share (off-screen or inter-Space windows
    /// still tile somewhere sane). Nil when no screen contains the
    /// midpoint; the caller falls back to the main screen.
    static func midpointScreenIndex(frames: [CGRect], for frame: CGRect) -> Int? {
        let point = CGPoint(x: frame.midX, y: frame.midY)
        return frames.firstIndex { $0.contains(point) }
    }

    /// Index of the screen whose frame contains `point`, for cursor
    /// resolution. Nil when the point is over no display; the caller
    /// holds the last depiction rather than guessing. Ties (an edge
    /// shared by adjacent displays) resolve to the first screen that
    /// contains the point.
    static func containingScreenIndex(frames: [CGRect], for point: CGPoint) -> Int? {
        frames.firstIndex { $0.contains(point) }
    }
}
