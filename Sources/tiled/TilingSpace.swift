import CoreGraphics
import Foundation

/// A managed window's restore record: its gateway handle plus the frame
/// to restore when untiled. Owned by the canvas the window belongs to;
/// the directory derives canvas ownership from these records.
struct WindowRecord {
    let handle: WindowHandle
    var preTileFrame: CGRect
}

/// One window in an undo chapter: it was evicted, moved by a re-house or
/// swap, or grew by reflow. The chapter is a displacement, not necessarily
/// an eviction.
///
/// Records are rebuilt from live handles on undo; dead windows are skipped.
/// `space` tags the tiling canvas the window returns to: undo retiles
/// per display and per Space, so a restored window lands on the canvas
/// it left. Nil = legacy snapshots (pre-per-canvas), restored onto the
/// canvas being undone.
struct EvictedWindow {
    let handle: WindowHandle
    let slot: Slot
    let preTileFrame: CGRect
    var space: TilingSpaceKey? = nil
}

/// One tiling canvas's module: its occupancy, window records, expansion,
/// splitters, undo chapters, notices, and the placement pipeline (plan,
/// commit, settle, reflow) for that canvas.
///
/// The `WindowRegister` keeps handle identity, the death clock, and
/// pending convergence checks; the `CanvasDirectory` keeps display + Space
/// resolution, the canvas table, visibility, stale marks, and the visible
/// frame refresh. Every piece of per-canvas state lives here. Records being
/// canvas-owned is what makes the directory's owner lookup derivable: a
/// window's canvas is the one holding its record, so ownership cannot
/// drift from a second registry.
///
/// `notice`/`error` stay readable on the canvas: the placement writes
/// them as it settles, so the menu surface reads the canvas that acted.
struct TilingSpace {
    /// One eviction's undo chapter: the windows to re-place (each tagged
    /// with the canvas it returns to) and the action's requester, whose
    /// pre-tile frame the controller restores.
    typealias UndoChapter = (snapshot: [EvictedWindow], requester: WindowID?)

    var state = TilingState()
    var undoStack: [UndoChapter] = []
    var splitterBackup: GridLayout?
    /// Whether the stored layout came from an explicit switch/undo rather
    /// than the canvas's establishment default. The withheld-canvas heal
    /// can replace an untouched default; it must not replace a choice.
    var layoutChosen = false
    /// Splitter fractions for this canvas. The tracker moves them through
    /// its `GridProvider`, which reads and writes here.
    var grid = GridLayout()
    /// The one display geometry this canvas tiles against: the visible
    /// frame of the display the canvas lives on. The coordinator resolves
    /// it when the canvas is established and refreshes it on a display
    /// change, a swipe back, and a splitter reset; the canvas only stores
    /// and reads it. Every rect on the canvas derives from this one frame,
    /// so two occupants can never disagree about where their shared edge
    /// is. Never resolved from a window's own frame.
    var visibleFrame: CGRect = .zero
    /// The empty space between this canvas's tiles, in points. Every slot
    /// rect keeps the same strip on every side: half of it towards the
    /// splitter it shares with a neighbour, so two neighbours sit
    /// `windowGap` apart, and the whole of it towards the visible frame, so
    /// a tile beside the screen is exactly as far from it as it is from its
    /// neighbour (see `rect(for:)`). The coordinator stamps it from the
    /// Features setting at the canvas funnel, so a changed gap reaches the
    /// next reassert without a restart; the canvas only stores and reads it.
    /// Not a splitter: the gap never moves a stored fraction, which is why
    /// it lives here and not in `GridLayout`.
    var windowGap: CGFloat = 0
    /// Managed windows: the handle to reach them plus the frame untiling
    /// restores. A window records here when the coordinator hands it
    /// over, and leaves when an action forgets it.
    var records: [WindowID: WindowRecord] = [:]
    /// Windows expanded over the layout by the ⌥⇧⏎ toggle, keyed by id,
    /// holding the frame to restore for windows that had no slot when
    /// expanded (tiled windows retile into their slot instead, so their
    /// entry is unused). Expanded windows keep their slot in `state`:
    /// expanding acts like focusing, covering the layout without erasing
    /// it, but the tracker reads them as untiled (`trackedSlot`), so
    /// echoes of the expand write and hand drags of the covering window
    /// never mutate splitters or trigger drag-out untile.
    var expanded: [WindowID: CGRect] = [:]
    /// Pre-tile restores whose frame write deferred off-Space: the window
    /// is already untiled (record gone, slot released), but writing its
    /// frame blind could pull it onto the visible Space. The deferred
    /// handle lands where it was by the swipe-back reassert, which drops
    /// the entry. Keyed by handle, so re-tiling the window before
    /// reconciliation discards the stale restore; the coordinator clears
    /// it on every canvas, so a retile elsewhere discards this one too.
    var deferredRestores: [WindowHandle: DeferredRestore] = [:]
    var notice: String?
    var error: String?

    /// One deferred off-Space pre-tile restore: the id the write policy
    /// echoes under (the window's record is gone), the frame to land on
    /// when the canvas becomes visible, and the frame the window showed
    /// when the restore was issued. The two frames are the late check's
    /// evidence: a write that reports success while the frame still sits
    /// at `from` never left the tile it no longer owns. Nil is a window
    /// with no tile to be stuck in (a drag-out drop).
    struct DeferredRestore: Equatable {
        let id: WindowID
        let frame: CGRect
        let from: CGRect?
        /// The canvas the write belongs to. Nil is the canvas that stored
        /// it (a same-canvas restore); a cross-display drag-out names the
        /// drop canvas so the origin never writes against its own
        /// visibility.
        var space: TilingSpaceKey? = nil
    }

    /// A tiling request or expand/collapse whose write deferred off-Space:
    /// the user's request is retained and re-issued by the swipe-back
    /// reassert, exactly as a deferred restore lands. Keyed by id (unlike
    /// a deferred restore, whose record is gone): the window is still
    /// owned by this canvas, so it can be reconciled by re-writing its
    /// committed rect. A newer request for the same window replaces the
    /// older one, so the user's last intent wins.
    var deferredRequests: [WindowID: DeferredRequest] = [:]

    /// One retained off-Space request. A slot request re-issues its
    /// committed slot rect on return; an expand/collapse re-issues the
    /// frame the toggle would have written (the screen frame, or the
    /// saved one).
    enum DeferredRequest: Equatable {
        /// A tiling request deferred off-Space. The slot is re-derived
        /// from state on return, not retained here: a stored copy could
        /// silently disagree with a swap committed before the reconcile.
        case slot
        /// An expansion deferred off-Space: the pre-expand frame to
        /// remember (`expanded[id]`) once the expansion lands.
        case expand(saved: CGRect)
        /// A collapse of an untiled expanded window deferred off-Space:
        /// the saved frame to land on.
        case collapse(frame: CGRect)
    }

    /// Depth cap for the per-canvas displacement undo: enough history to
    /// survive a tile-tile-realize rhythm without growing unbounded in a
    /// hotkey-heavy session. The chapters themselves live here, beside
    /// the occupancy they describe.
    static let undoDepth = 5

    /// Where a drag-out's floating frame lands: the drop display's canvas
    /// (display plus Space), that canvas's one visible frame, and the sized
    /// target. The slot release and reflow stay on the canvas the window
    /// left; only the frame's sizing and write use the drop canvas, so a
    /// window dropped on another display stays where the user let go
    /// instead of being pinned back into the origin display.
    struct DragOutPlacement {
        let target: CGRect
        let bounds: CGRect
        let space: TilingSpaceKey
    }

    /// Everything an action needs from the coordinator: the collaborators
    /// that reach back into live state. Records, expansion, splitters, and
    /// undo chapters are this canvas's own; the context never carries them.
    struct Context {
        let gateway: WindowGateway
        let frameWriter: FrameWriter
        let tracker: DragTracker
        /// Whether freed cells grow a survivor. Read per action so a
        /// Features change applies without rebuilding the canvas.
        let reflowEnabled: Bool
        /// Which flank wins when both could grow.
        let reflowDirection: ReflowDirection
        /// The canvas every write without a better owner belongs to: the
        /// canvas this action is running on.
        let space: TilingSpaceKey
        /// Issues a fresh id and hands the window to the coordinator's
        /// register. Called when a record must be rebuilt from a
        /// handle alone (a pruned undo entry, an untile-all re-observation).
        let allocateID: (WindowHandle) -> WindowID
        /// Commits a staged id once its move lands: the register releases
        /// the old canvas and points the handle at this canvas.
        let commitID: (WindowID) -> Void
        /// Drops a staged id after a refused move: the old canvas keeps
        /// its record and the handle still names it.
        let discardID: (WindowID) -> Void
        /// Drops `handle`'s deferred pre-tile restore on every canvas.
        let discardDeferredRestores: (WindowHandle) -> Void
        let log: (String) -> Void

        init(
            gateway: WindowGateway,
            frameWriter: FrameWriter,
            tracker: DragTracker,
            reflowEnabled: Bool,
            reflowDirection: ReflowDirection,
            space: TilingSpaceKey,
            allocateID: @escaping (WindowHandle) -> WindowID,
            commitID: @escaping (WindowID) -> Void = { _ in },
            discardID: @escaping (WindowID) -> Void = { _ in },
            discardDeferredRestores: @escaping (WindowHandle) -> Void,
            log: @escaping (String) -> Void
        ) {
            self.gateway = gateway
            self.frameWriter = frameWriter
            self.tracker = tracker
            self.reflowEnabled = reflowEnabled
            self.reflowDirection = reflowDirection
            self.space = space
            self.allocateID = allocateID
            self.commitID = commitID
            self.discardID = discardID
            self.discardDeferredRestores = discardDeferredRestores
            self.log = log
        }
    }

    /// What one action returns: the typed result the coordinator maps to
    /// its receipt, plus the coordinator effects it applies. `notice` and
    /// `error` are not here: they stay readable on the canvas.
    struct Outcome {
        enum Result: Equatable {
            /// The action committed.
            case placed
            /// The request's write was refused. The name is for the
            /// announcement (nil when the app named nothing).
            case refused(windowName: String?)
            /// The request's write was deferred: its canvas is on a
            /// Mission Control Space the user cannot see, so nothing was
            /// written. Not a failure: the intent stands and reconciles
            /// when the Space becomes visible, and the announcement says
            /// so rather than blaming the app.
            case deferred
            /// The window already occupies the requested slot: strict no-op.
            case alreadyTiled
            /// The evict key found no slot to release.
            case nothingToEvict
            /// A first tiling was refused because the window's live frame
            /// could not be read: with no pre-tile frame recorded, a later
            /// untile would have nowhere to send it. Nothing was written or
            /// displaced, and this is not an app refusal.
            case noFrame
            /// An expand or retile write was refused.
            case expandRefused(windowName: String?)
            /// Expanding was refused because no frame could be read: with
            /// no geometry to return to on collapse, the canvas will not
            /// guess. Nothing was written, and this is not an app refusal.
            case expandNoFrame
            /// Expanding was refused because the window already covering
            /// the layout would not return to its tile: a canvas shows one
            /// full-size window at a time, so the new expansion is written
            /// over no one. The named window stays expanded.
            case expandBlocked(windowName: String?)
            /// An explicit layout switch untiled `untiled` windows. The
            /// layout changed even when a restore was refused.
            case switched(layout: LayoutKind, untiled: Int)
            /// The canvas already shows the requested layout: strict no-op.
            case alreadyInLayout(LayoutKind)
        }
        var result: Result = .placed
        /// Windows the coordinator must now observe (their records landed).
        var observe: [WindowID] = []
        /// Windows the canvas released: the coordinator forgets the id,
        /// death clock, and pending verification for them.
        var forget: [WindowID] = []
        /// Restored windows sit below the arrangement they left.
        var raise: Bool = false
        /// Windows whose convergence must be verified one delay later.
        var verify: [WindowID] = []
        /// Restored windows whose frame write must be verified one delay
        /// later. A restore releases the record, so the late check cannot
        /// roll anything back: it narrates a silent ignore exactly as the
        /// refusal it is, so the menu never claims a clean board over a
        /// window still sitting in its old tile.
        var verifyRestores: [RestoreVerification] = []
        /// Reflow survivors whose growth must be verified one delay
        /// later. Unlike a placement, the survivor stays tiled on screen:
        /// its late check rolls the occupancy back to the slot the window
        /// visibly holds, never discards the record or writes a frame.
        var verifyGrowth: [GrowthVerification] = []
        /// One move event whose participants must be checked one delay
        /// later. A moved window keeps its record and slot, so the check
        /// narrates a silent ignore instead of discarding a window the
        /// user still sees tiled.
        var verifyMovePlan: MovePlanVerification? = nil
        /// Off-Space restores whose target canvas is another canvas. The
        /// controller files each on `restore.space` and marks it stale,
        /// so that canvas's own reassert lands the write; keeping the
        /// entry on the origin would leave it deferred forever.
        var deferredRestoresToFile: [WindowHandle: DeferredRestore] = [:]
    }

    /// One restore write awaiting its late check: the frame the window was
    /// meant to land on, the tile rect it held when the restore was
    /// requested, and the name to say if it never left that tile.
    struct RestoreVerification: Equatable {
        let handle: WindowHandle
        let name: String
        let target: CGRect
        /// The rect the window occupied when the restore was issued. A
        /// window still sitting there did not take the write; a window
        /// anywhere else did, however much its app rounded the target.
        let from: CGRect
    }

    /// One reflow survivor's growth awaiting its late check: the window,
    /// the slot it grew from, and the slot it meant to take. A silent
    /// ignore leaves it on screen in `from`, so the check puts the
    /// occupancy back there: the record and the undo chapter describe
    /// the board the user actually sees.
    struct GrowthVerification: Equatable {
        let window: WindowID
        let from: Slot
        let to: Slot
    }

    /// One window a move plan displaced, with the slot it left and the
    /// slot it meant to take. A move is not a first placement: the window
    /// keeps its record and slot, so a late check must never discard it.
    struct MoveVerification: Equatable, Hashable {
        let window: WindowID
        let from: Slot
        let to: Slot
    }

    /// One move event's late check. Keyed by an anchor participant so a
    /// newer action for that window supersedes the whole plan's check;
    /// the closure then reads every participant at fire time and
    /// narrates whoever ignored its write.
    struct MovePlanVerification: Equatable {
        let anchor: WindowID
        let anchorSlot: Slot
        let moves: [MoveVerification]
    }

    /// What one restore did: whether its write landed (false on a gateway
    /// refusal), and the late check a landed write needs.
    struct RestoreOutcome {
        let landed: Bool
        let verification: RestoreVerification?
    }

    /// What restoring one chapter group onto a canvas did: the windows
    /// now tiled here (the coordinator must observe them), the names of
    /// windows whose frame write was refused, and the windows the canvas
    /// released. No narration: the controller owns the chapter's story,
    /// and the canvas only supplies this primitive.
    struct ChapterRestore {
        struct Failure: Equatable {
            let handle: WindowHandle
            let name: String
        }

        var restored: [WindowID] = []
        /// Windows whose re-place landed and must be verified one delay
        /// later, exactly as a placement is: an app that reported success
        /// and never moved still has the window's record and slot, so the
        /// check rolls it back instead of leaving state and screen apart.
        var verify: [WindowID] = []
        var failures: [Failure] = []
        /// Windows the restore released: a refused re-tile forgets the
        /// record, so the coordinator forgets the id, death clock, and
        /// pending verification for them, exactly as it does for a tiling
        /// request's `forget`.
        var forget: [WindowID] = []
    }

    // MARK: Records

    /// Ensures `id` has a record on this canvas. The coordinator resolves
    /// the register and hands the window over before an action that needs
    /// its restore frame. Returns whether this call created the record.
    @discardableResult
    mutating func attach(_ id: WindowID, handle: WindowHandle) -> Bool {
        if records[id] == nil {
            beginRecord(id, handle: handle, frame: .zero)
            return true
        }
        return false
    }

    /// Creates a window's record and drops any deferred off-Space restore
    /// for its handle: the window is being tiled again, so the stale
    /// restore must never fire on the swipe back and yank it out of its
    /// new slot.
    private mutating func beginRecord(_ id: WindowID, handle: WindowHandle, frame: CGRect) {
        records[id] = WindowRecord(handle: handle, preTileFrame: frame)
        deferredRestores[handle] = nil
        deferredRequests[id] = nil
    }

    /// Drops any deferred pre-tile restore for `handle` on this canvas.
    mutating func discardDeferredRestore(for handle: WindowHandle) {
        deferredRestores[handle] = nil
    }

    /// Records a newly created window: untiled but managed, at the frame
    /// its app opened it at, so a later slot request reads that frame as
    /// its pre-tile frame (see `place`, which refreshes from the live
    /// frame on first tiling). A slot request reuses this record and
    /// drops any deferred restore, so the birth frame never goes stale:
    /// it is the frame, not a pending write.
    mutating func recordBirth(
        _ id: WindowID, handle: WindowHandle, frame: CGRect
    ) {
        beginRecord(id, handle: handle, frame: frame)
    }

    func record(of id: WindowID) -> WindowRecord? { records[id] }

    func handle(of id: WindowID) -> WindowHandle? { records[id]?.handle }

    /// Whether this canvas still holds something a menu or bulk action
    /// must reach: occupants, or undo chapters whose windows can return.
    /// An orphaned record (a refused first placement) is not enough.
    var holdsAnything: Bool { !state.occupants.isEmpty || !undoStack.isEmpty }

    /// Whether the canvas holds nothing that replacing it would lose: no
    /// occupancy, records, history, layout choice, splitter positions,
    /// splitter backup, retained deferred work, expansion, or notice.
    /// Stored layout and splitter fractions are content like a backup: an
    /// empty canvas switched away from the default or with dragged
    /// positions is still the user's choice. The caller passes its default
    /// layout, so an untouched default-layout canvas is not mistaken for a
    /// choice. Used when a withheld-Space canvas is re-keyed onto the Space
    /// its display now names.
    func holdsNothing(defaultLayout: LayoutKind) -> Bool {
        state.occupants.isEmpty && records.isEmpty && undoStack.isEmpty
            && (state.layout == defaultLayout || !layoutChosen)
            && grid == GridLayout()
            && splitterBackup == nil && deferredRestores.isEmpty
            && deferredRequests.isEmpty && expanded.isEmpty
    }

    /// Whether `id` is currently expanded over the layout.
    func isExpanded(_ id: WindowID) -> Bool { expanded[id] != nil }

    /// What the expand toggle would do for `id` on this canvas: expand,
    /// retile into the slot it still holds, or return to its saved frame.
    func expandToggleState(of id: WindowID) -> ExpandToggleState {
        guard expanded[id] != nil else { return .expands }
        return state.slot(of: id).map(ExpandToggleState.returnsToSlot)
            ?? .returnsToPreviousFrame
    }

    /// Drops a window the convergence check judged silently ignored:
    /// occupancy and record go, nothing is written. The coordinator owns
    /// the narration and the death/verification bookkeeping.
    mutating func discard(window id: WindowID, context: Context) {
        forget(id, context: context)
    }

    // MARK: Placement

    /// One tiling request: `slot` for `requester`. Plans, commits,
    /// settles, and reflows; the canvas's own notice/error record what
    /// happened, and the returned `Outcome` carries the coordinator
    /// effects. The coordinator collapses an expanded requester before
    /// calling; a swap's expanded displaced window is collapsed here,
    /// between planning and committing, exactly where it always was.
    mutating func apply(slot: Slot, requester id: WindowID, context: Context) -> Outcome {
        // A new tiling request supersedes any retained expand/collapse
        // for this window: the user's last intent is the slot.
        deferredRequests[id] = nil
        let decision = state.plan(window: id, into: slot)
        guard decision != .noop else {
            return Outcome(result: .alreadyTiled)
        }
        // A first tiling with no readable frame has no pre-tile frame to
        // record, and a later untile would have nowhere to send the
        // window: it would keep the tile it no longer owned while a
        // neighbour reflowed over it. Refuse before anything is
        // displaced, and leave the window exactly where its app has it.
        if placeWouldLoseTheFrame(id, context: context) {
            context.log("place win\(id): no readable frame, left untiled")
            // The menu renders the canvas's own notice, not the receipt's
            // announcement: without this the refusal is spoken once and
            // then vanishes from the board.
            error = nil
            notice = MenuText.tileNoFrameAnnouncement()
            return Outcome(result: .noFrame)
        }
        // Clear this canvas's slate (not the focused one: the requester
        // may tile onto a background display or Space while focus sits
        // elsewhere).
        error = nil
        notice = nil
        if case .swap(let displaced) = decision {
            _ = collapseExpanded(displaced, context: context)
            // The swap's own commit decides the action's story. A refusal
            // to collapse the blocker is superseded by the move that
            // follows: if the swap lands, the old "couldn't move" sentence
            // would name a failure that no longer describes the board. If
            // the swap itself refuses, its placement failure is narrated by
            // settle.
            error = nil
        }
        return execute(decision: decision, requester: id, slot: slot, context: context)
    }

    /// Commits a decided plan for `requester` into `slot`: dispatches to
    /// the per-kind branch, then settles (forget, reflow, narration,
    /// verification, undo chapter). Internal so branch behaviour stays
    /// testable with a directly chosen plan.
    mutating func execute(
        decision: TilePlan, requester id: WindowID, slot: Slot, context: Context
    ) -> Outcome {
        let commit: Commit
        switch decision {
        case .noop:
            // Unreachable: callers guard noop first.
            return Outcome(result: .alreadyTiled)
        case .swap(let displaced):
            commit = applySwap(
                displaced, decision: decision, requester: id, slot: slot,
                context: context)
        case .tile:
            commit = applyTile(
                decision, requester: id, slot: slot, context: context)
        }
        return settle(decision, commit: commit, requester: id, context: context)
    }

    /// The placement half of settle: untiled windows give up their
    /// records (the coordinator forgets its register entries), the cells the
    /// event freed reflow into one survivor, restored windows sit below
    /// the arrangement, and the event is narrated, verified, and made
    /// undoable. No placement moves keyboard focus: the window the user
    /// tiled keeps it, whether it landed in a free slot or traded tiles
    /// with a blocker. One chapter per event, so a single Undo puts back
    /// everything this event displaced.
    private mutating func settle(
        _ decision: TilePlan, commit: Commit, requester id: WindowID,
        context: Context
    ) -> Outcome {
        var commit = commit
        var outcome = Outcome()
        if commit.noFrame {
            // The requester never landed: say so without blaming an app
            // that did nothing, and without the eviction narrative a
            // completed placement would carry. The sentence also has to
            // land on the canvas's notice: `settle` overwrites whatever
            // `apply` wrote before dispatching here.
            outcome.result = .noFrame
            commit.notice = MenuText.tileNoFrameAnnouncement()
        } else if let placement = commit.failures.first(where: { $0.kind == .placement }) {
            // The requester's or displaced window's own write was refused:
            // the outcome names it for the announcement.
            outcome.result = .refused(windowName: placement.windowName)
        } else if commit.failures.contains(where: { $0.kind == .restore }) {
            // A restore-only failure carries no placement name: the
            // outcome stays `.placed` and the canvas's `error` speaks.
            outcome.result = .placed
        } else if commit.deferred {
            outcome.result = .deferred
        }
        // Restored-not-re-housed windows: untiled for good. A re-housed
        // window is the exception: it stayed tiled in the slot the
        // request left free, so its record and observation survive.
        outcome.forget = decision.windowsToRestore()
            .filter { !commit.rehoused.contains($0) }
        // A degraded swap's decision names nobody, but its eviction did
        // untangle a window: report it unless the fallback re-housed it.
        outcome.forget += commit.forgotten.filter { !commit.rehoused.contains($0) }
        // A refused placement releases the requester's record (see
        // `place`). Record presence is the ownership primitive, so the
        // coordinator must clear its handle-table entry too: a later
        // request then re-resolves the window from its live frame,
        // landing on whichever display it is actually on.
        if commit.requesterReleased {
            outcome.forget.append(id)
        }
        // The action's failures: the plan branch's own list plus whatever
        // its reflow pass refused. `commit.clean` stays the branch's
        // placement/restore verdict, so a failed reflow still leaves the
        // settled event's focus and verification rules unchanged.
        var actionFailures = commit.failures
        // Reflow: the cells the event freed (eviction remainders, the
        // requester's vacated tile) flow into the one survivor that
        // merges with them into a whole slot. Skipped when the placement
        // or a restore failed: the screen must agree with state before
        // anyone grows into it. The requester, the evicted, and expanded
        // windows never grow.
        var reflowSnapshot: [EvictedWindow] = []
        var reflowGrowth: [GrowthVerification] = []
        if commit.clean, let freed = commit.reflowFreed, !freed.isEmpty {
            // The re-housed window is the one "evictee" that stayed
            // tiled, so it may grow: it re-houses into the slot the
            // request left free, and the cells the requester vacated
            // reflow into it (a left two-thirds blocker of a left-third
            // request ends up as the right two-thirds, not the bare
            // middle third).
            let skip = Set(
                ([id] + decision.windowsToRestore())
                    .filter { !commit.rehoused.contains($0) })
            let reflow = reflow(freed, excluding: skip, context: context)
            reflowSnapshot = reflow.undoEntries
            reflowGrowth = reflow.growth
            actionFailures += reflow.failures
        }
        // Reflow can grow a re-housed window into a larger slot (the
        // left two-thirds blocker of a left-third request ends up as the
        // right two-thirds), so narrate only after it runs, with the slot
        // each window actually holds now. The chapter's re-housed set —
        // not the decision's restore list — is the source: a degraded swap
        // stays `.swap`, whose restore list is empty, and its fallback
        // still re-houses and still narrates.
        let homes = commit.rehoused.sorted().compactMap { wid -> (name: String?, slot: Slot)? in
            guard let finalSlot = state.slot(of: wid) else { return nil }
            return (name: appName(wid, context: context), slot: finalSlot)
        }
        if !homes.isEmpty {
            commit.notice = Self.rehouseNotice(homes: homes)
        }
        if !commit.untangled.isEmpty {
            let sentence: String
            if commit.untangled.count == 1 {
                sentence = "\(commit.untangled[0]) couldn't stay tiled and went back."
            } else {
                sentence = "\(commit.untangled.count) windows couldn't stay tiled and went back."
            }
            commit.notice = (commit.notice ?? "") + (commit.notice == nil ? "" : " ")
                + sentence + MenuText.undoRecoveryHint
        }
        // Restored windows sit BELOW the arrangement they left: an
        // evictee returns to its pre-tile frame and must never cover the
        // occupants that stayed (or the requester). No focus change.
        outcome.raise = !outcome.forget.isEmpty
        // No placement moves focus, a swap included: the window the user
        // tiled is the one they are looking at, so it keeps keyboard focus
        // where it landed — including in the tile the blocker vacated —
        // and the displaced window takes its place without stealing it.
        self.notice = commit.notice
        if let message = Self.failureMessage(actionFailures) {
            self.error = message
        }
        if commit.clean {
            // Late convergence check: a silent ignore (gateway success,
            // app never moved) is invisible at write time, so verify one
            // verify-delay later via the echo trail; no extra AX traffic
            // on the hot path. Windows that converged, produced any frames,
            // or were re-written since are skipped; only total silence
            // rolls back. Cancelled by the next placement's scheduling
            // (a newer write supersedes) and by forget paths.
            outcome.verify = verificationWindows(
                for: decision, requester: id,
                firstTiling: commit.requesterFirstTiling)
            // A re-housed window is a move, not a first placement: a
            // per-window discard would release its home slot and leave the
            // other side of a mirror/swap stranded. It is not scheduled for
            // a destructive check; a future plan-level rollback can verify
            // the whole event.
            // A reflow survivor's growth is a write like any other, but
            // it cannot use the placement rollback: the survivor stays
            // tiled on screen. Its own check survives scheduling last,
            // so a re-housed window that grew is judged by its growth,
            // not by the stale placement expectation.
            outcome.verifyGrowth = reflowGrowth
            // Every moved participant is checked as one plan: a swap or
            // re-house moves more than one window, and a per-window
            // discard would strand the other side. The anchor is the
            // requester when it moved, else the first victim; that
            // window's newer action cancels the whole plan's check.
            if !commit.moves.isEmpty {
                let anchor = commit.moves.first(where: { $0.window == id })
                    ?? commit.moves[0]
                outcome.verifyMovePlan = MovePlanVerification(
                    anchor: anchor.window, anchorSlot: anchor.to,
                    moves: commit.moves)
            }
        }
        // A restore that left this canvas cannot be rolled back by a late
        // check, but an app that reported success and never moved must
        // still be narrated rather than leaving state and screen apart.
        outcome.verifyRestores = commit.restoreVerifications
        outcome.observe = commit.observed
        // The reflow's survivors share the event's undo chapter: undo
        // restores the pre-event world in one ⌃⇧⌘Z (a move with no
        // eviction has no chapter of its own, so the reflow starts one).
        // A mover whose vacated cells grew a survivor joins too: otherwise
        // undo would shrink the survivor and leave the mover in its new
        // slot, which is not the board the event replaced. A plain move
        // with no reflow still pushes no chapter.
        // A re-housed window that then grew carries two entries: keep
        // the first (its pre-event slot), or undo's last-write-wins
        // would park it in the intermediate re-house slot.
        var chapter = (commit.snapshot ?? []) + reflowSnapshot
        var chapterRequester = commit.requester
        if !reflowSnapshot.isEmpty, let requesterEntry = commit.requesterEntry {
            chapter.append(requesterEntry)
            chapterRequester = id
        }
        var seenHandles = Set<WindowHandle>()
        chapter.removeAll { !seenHandles.insert($0.handle).inserted }
        pushUndo(snapshot: chapter, requester: chapterRequester)
        return outcome
    }

    /// Records a destructive outcome on the undo stack: keeps the
    /// freshest `undoDepth` recoveries, dropping the oldest. A new tiling
    /// action pushes; it never silently invalidates: depth, not amnesia,
    /// bounds the history.
    ///
    /// Every entry a canvas pushes is tagged with that canvas (`context`
    /// is the pushing canvas), so undo restores on the canvas that pushed;
    /// `TilingController.restoreChapter` still groups by tag so a legacy
    /// untagged entry lands on the canvas being undone. Chapters are
    /// in-memory only, so no cross-canvas tag exists today.
    mutating func pushUndo(snapshot: [EvictedWindow]?, requester: WindowID?) {
        guard let snapshot, !snapshot.isEmpty else { return }
        beginUndoChapter()
        undoStack[undoStack.count - 1] = (snapshot: snapshot, requester: requester)
        trimUndoStack()
    }

    /// Keeps the freshest `undoDepth` recoveries, dropping the oldest. The
    /// cap applies to a chapter that holds something: `beginUndoChapter`'s
    /// placeholder may still be dropped (untile-all with no readable
    /// frame), and evicting a real chapter for a placeholder that never
    /// fills would lose a recovery to nothing.
    private mutating func trimUndoStack() {
        if undoStack.count > Self.undoDepth {
            undoStack.removeFirst(undoStack.count - Self.undoDepth)
        }
    }

    /// Opens an undo chapter with an empty placeholder. Untile-all fills
    /// it in only after its windows restored (the snapshot is built from
    /// the frames they land on) and drops it when nothing can be restored,
    /// so the depth cap is applied by `trimUndoStack` once the chapter
    /// holds something: a placeholder that never fills must not have
    /// already evicted the oldest real recovery.
    mutating func beginUndoChapter() {
        undoStack.append((snapshot: [], requester: nil))
    }

    /// The convergence checks one settled plan owns: the placed windows,
    /// plus a re-housed evictee when there is one.
    private func verificationWindows(
        for decision: TilePlan, requester id: WindowID,
        firstTiling: Bool
    ) -> [WindowID] {
        switch decision {
        case .tile: firstTiling ? [id] : []
        case .swap: []
        case .noop: []
        }
    }

    // MARK: Undo

    /// One chapter group's evictees return to this canvas: each survivor
    /// is committed into its slot and its frame written. The controller
    /// owns chapter restoration (it is the only holder of the canvas
    /// table), so this primitive narrates nothing and restores no
    /// requester. A refused re-tile keeps the slot the window visibly
    /// held before the undo (mirroring `place`); a window that was
    /// already untiled is forgotten. Every refusal is named in
    /// `failures`, so a partial failure can surface instead of hiding
    /// behind a success sentence. `retained` names slots a requester
    /// visibly kept after refusing to leave: entries overlapping one, or
    /// contradicting its layout, stay untiled rather than double-book it.
    mutating func restoreEvictees(
        _ group: [EvictedWindow], retained: [Slot] = [], context: Context
    ) -> ChapterRestore {
        var result = ChapterRestore()
        var retained = retained
        for entry in group {
            if retained.contains(where: {
                $0.overlaps(entry.slot) || $0.layout != entry.slot.layout
            }) {
                // The retained requester owns the cells this evictee would
                // return to. The evictee stays untiled, and the chapter's
                // story must name it: a successful requester otherwise
                // makes the undo look complete while this window is still
                // missing from its slot.
                result.failures.append(
                    ChapterRestore.Failure(
                        handle: entry.handle,
                        name: context.gateway.appName(of: entry.handle) ?? "A window"))
                continue
            }
            // Skip confirmed deaths only: an unknown liveness (busy app)
            // still attempts the restore: the write re-probes, and a
            // failed attempt is reported, not silently skipped.
            guard context.gateway.liveness(of: entry.handle) != .dead else { continue }
            // Handles whose records were pruned need fresh ids, issued
            // through the coordinator's table so the window stays
            // resolvable by handle.
            let id: WindowID
            if let existing = records.first(where: { $0.value.handle == entry.handle })?.key {
                id = existing
            } else {
                id = context.allocateID(entry.handle)
                beginRecord(id, handle: entry.handle, frame: .zero)
            }
            guard let record = records[id] else { continue }
            // Capture the transaction before the chapter overwrites the
            // record's pre-tile frame: rollback restores exactly this slot
            // and record when the re-tile is refused.
            var move = MoveAttempt(
                moving: id, into: entry.slot, in: self, space: entry.space)
            var updated = record
            updated.preTileFrame = entry.preTileFrame
            records[id] = updated
            // The shared write policy skips a frame the window already
            // holds (an untile-all chapter still at its pre-tile frames,
            // a settle the gateway applied late) and seeds the drag
            // baseline; a deferred off-Space write stands and reconciles
            // when the canvas becomes visible.
            let landed = move.commit(in: &self, context: context)
            if landed.stands {
                // The re-place landed (or stands deferred): it claims the
                // handle, so every canvas's older deferred restore for it
                // is stale, and a staged cross-canvas id becomes the
                // handle's live identity.
                context.commitID(id)
                discardDeferredRestore(for: entry.handle)
                context.discardDeferredRestores(entry.handle)
                result.restored.append(id)
                // A re-place that reached the gateway is verified exactly
                // as a placement is: the window keeps its record and slot,
                // so a silent ignore rolls back instead of leaving the
                // canvas claiming a tile the screen never took.
                if landed == .written { result.verify.append(id) }
            } else {
                // The re-tile was refused: name the window before any
                // record goes, then let the transaction restore the slot
                // it visibly holds or forget an already-untiled window.
                let name = appName(id, context: context) ?? "A window"
                let previous = move.from
                var reverseFailures: [Failure] = []
                move.rollback(
                    in: &self, context: context, failures: &reverseFailures)
                context.discardID(id)
                if let previous {
                    // The window still owns a slot on this canvas, so an
                    // older deferred restore elsewhere is stale even
                    // though this particular write was refused.
                    discardDeferredRestore(for: entry.handle)
                    context.discardDeferredRestores(entry.handle)
                    retained.append(previous)
                } else {
                    // The window never returned to this canvas. Its
                    // pre-tile restore on the canvas it came from stays
                    // live: do not claim or discard it on this refusal.
                    result.forget.append(id)
                }
                result.failures.append(
                    ChapterRestore.Failure(handle: record.handle, name: name))
                // A refused reverse write is part of the same window's
                // failure: the coordinator dedupes by handle, so the
                // chapter still names the window once.
                for failure in reverseFailures {
                    result.failures.append(
                        ChapterRestore.Failure(
                            handle: record.handle, name: failure.windowName))
                }
            }
        }
        return result
    }

    // MARK: Layout switch

    /// Switches this canvas to `target`, untiling everything first.
    ///
    /// The layout is a canvas choice, not an occupancy side effect. Every
    /// tiled window is restored to the quarter-sized floating frame (an expanded window
    /// included, at the origin of the frame it had before tiling), the board empties,
    /// and the canvas adopts `target`. The footprint is always the quarter size,
    /// never the adopted layout's slot size. The snapshot is taken before the
    /// restores drop the records, in id order, so undo can put the whole
    /// pre-switch world back in one chapter. A zero-window switch pushes no
    /// chapter: the layout change itself is narrated but there is nothing
    /// destructive to reverse.
    mutating func switchLayout(to target: LayoutKind, context: Context) -> Outcome {
        guard target != state.layout else { return Outcome(result: .alreadyInLayout(state.layout)) }
        error = nil
        notice = nil
        let tiled = state.tiledWindows.sorted()
        let snapshot: [EvictedWindow] = tiled.compactMap { id in
            guard let slot = state.slot(of: id) else { return nil }
            return evictedEntry(for: id, slot: slot, space: context.space)
        }
        // Every restore below arms its own write expectation through the
        // shared policy; priming the tracker here only to clear it in
        // `forget` was dead work.
        let restoreBatch = restore(tiled, context: context)
        adoptLayout(target)
        pushUndo(snapshot: snapshot, requester: nil)
        if let message = Self.failureMessage(restoreBatch.failures) {
            error = message
        }
        notice = MenuText.switchedLayoutNotice(
            layout: target, untiled: tiled.count,
            undoable: !snapshot.isEmpty && snapshot.count == tiled.count)
        context.log("switchLayout -> \(target.rawValue) untiled=\(tiled.count)")
        return Outcome(
            result: .switched(layout: target, untiled: tiled.count),
            forget: tiled, verifyRestores: restoreBatch.verifications)
    }

    /// Adopts a layout on this canvas. Callers empty the board first:
    /// `TilingState.setLayout` is the only writer and refuses a non-empty
    /// board, so two layouts can never coexist.
    mutating func adoptLayout(_ new: LayoutKind) {
        state.setLayout(new)
        layoutChosen = true
    }

    // MARK: Plan branches

    /// The swap branch: both windows stay tiled, the displaced one taking
    /// the tile the requester vacates. The displaced window moves first, so
    /// a refusal anywhere leaves every window where it started.
    private mutating func applySwap(
        _ displaced: WindowID, decision: TilePlan, requester id: WindowID, slot: Slot,
        context: Context
    ) -> Commit {
        var commit = Commit()
        guard let previous = state.slot(of: id),
            let displacedOriginal = state.slot(of: displaced),
            records[id] != nil, records[displaced] != nil
        else {
            // Degenerate plan (untiled requester or a window that
            // vanished): degrade to the ordinary eviction path, with the
            // real closure set. The live expansion map would let a
            // re-house pick up an expanded evictee, which the documented
            // rule forbids: an expanded window comes back to earth by
            // untangling, never by moving into the freed slot while it
            // still covers the layout.
            context.log("swap DEGENERATE win\(id) -> \(slot.rawValue); falling back to tile")
            var fallback = applyTile(
                .tile(evicting: [displaced]), requester: id,
                slot: slot, context: context)
            fallback.forgotten.append(displaced)
            return fallback
        }
        // Snapshot before any commit: each entry carries its window's
        // own former tile, so undo replays the swap backwards.
        let snapshot = [(displaced, displacedOriginal), (id, previous)].compactMap {
            (entryID, formerSlot) in
            snapshotEntry(for: entryID, fallback: formerSlot, space: context.space)
        }
        // Both windows move: any retained request each carried is
        // superseded by the swap.
        deferredRequests[displaced] = nil
        deferredRequests[id] = nil
        var displacedMove = MoveAttempt(
            moving: displaced, into: previous, in: self, space: context.space)
        // Capture the requester's attempt before the displaced window
        // occupies the requester's vacated tile: the swap deliberately
        // double-books that slot for one write, so reading its slot after
        // the displaced commit would find nil.
        var requesterMove = MoveAttempt(
            moving: id, into: slot, in: self, space: context.space)
        let displacedWrite = displacedMove.commit(in: &self, context: context)
        commit.observed.append(displaced)
        if displacedWrite == .refused {
            // The refused write moved nothing on screen: both attempts roll
            // back, and any refused reverse write joins the displaced
            // window's refusal. The displaced commit had already taken the
            // requester's vacated tile in state, so the requester's
            // occupancy must be restored alongside it.
            var failures = [
                placementFailure(for: displaced, slot: previous, context: context)
            ]
            displacedMove.rollback(in: &self, context: context, failures: &failures)
            requesterMove.rollback(in: &self, context: context, failures: &failures)
            context.log("swap FAILED displaced win\(displaced) -> \(previous.rawValue)")
            commit.failures = failures
            return commit
        }
        if displacedWrite == .deferredOffSpace { commit.deferred = true }
        let requesterWrite = requesterMove.commit(in: &self, context: context)
        commit.observed.append(id)
        if requesterWrite == .refused {
            // Roll the whole swap back: every reverse write the transaction
            // runs appends its own refusal, so the requester's refusal and
            // a failed home write are both named by the action's one
            // composed sentence.
            var failures = [
                placementFailure(for: id, slot: slot, context: context)
            ]
            requesterMove.rollback(in: &self, context: context, failures: &failures)
            displacedMove.rollback(in: &self, context: context, failures: &failures)
            commit.failures = failures
            context.log("place FAILED win\(id) -> \(slot.rawValue); swap rolled back")
            return commit
        }
        if requesterWrite == .deferredOffSpace { commit.deferred = true }
        // Both moves reached the gateway: the plan's late check narrates
        // an app that reported success and never moved either window. No
        // per-window check is armed, because discarding one side of a
        // swap would strand the other in the tile it just left.
        commit.moves = [
            MoveVerification(window: displaced, from: displacedOriginal, to: previous),
            MoveVerification(window: id, from: previous, to: slot),
        ]
        // A swap untiles nobody, but it does move a window the user
        // didn't touch: the notice names it and its landing tile.
        let displacedName = appName(displaced, context: context) ?? "That window"
        commit.notice =
            "\(displacedName) moved to \(SlotPresentation.title(of: previous))"
                + " to make room." + MenuText.undoRecoveryHint
        commit.snapshot = snapshot
        commit.requester = id
        context.log(
            "swap win\(id) -> \(slot.rawValue), win\(displaced) -> \(previous.rawValue)")
        return commit
    }

    /// The tile branch: evict whoever overlaps, place the requester, and
    /// keep the windows in the way tiled — a lone evictee re-houses into
    /// the one whole slot the request left free, and a group of two or
    /// more mirrors to the other side. Hands the freed cells to settle,
    /// which owns the one reflow applier.
    private mutating func applyTile(
        _ decision: TilePlan, requester id: WindowID, slot: Slot, context: Context
    ) -> Commit {
        var commit = Commit()
        let evicted = decision.windowsToRestore()
        // The eviction notice names the displaced app when known: the
        // user's first question after a surprise eviction is "where did
        // Safari go?"; a count answers bookkeeping, not memory. One
        // named app reads alone; more read as first-plus-count.
        // Names resolve BEFORE the restore deletes the records:
        // `restore` nils each record as it frees the slot, so
        // naming after would degrade every eviction to a count.
        let evictedNames = evicted.compactMap { appName($0, context: context) }
        // Slots leave the state before reflow sees them: the evicted
        // slots and the requester's vacated tile together form the
        // freed region the survivors may absorb.
        let evictedSlots = evicted.compactMap { state.slot(of: $0) }
        let previous = state.slot(of: id)
        commit.requesterFirstTiling = previous == nil
        // Re-house: a lone evictee need not lose its tiling. If the
        // cells the request leaves free form exactly one whole slot,
        // the victim re-tiles into it instead of untangling (the
        // middle third evicted by the right two-thirds moves into
        // the free top-left sixth). Expanded windows skip it: they
        // come back to earth by untangling, not by moving. A group of two
        // or more reflects instead: every window in the way keeps its own
        // shape on the other side, so the request displaces nobody.
        var rehouse: [WindowID: Slot] = [:]
        if evicted.count == 1, !isExpanded(evicted[0]),
            let home = state.rehousingHome(
                evicting: evicted[0], for: slot, vacating: previous)
        {
            rehouse = [evicted[0]: home]
        } else if !evicted.contains(where: { isExpanded($0) }),
            let homes = state.mirroredHomes(evicting: evicted, for: slot, requester: id)
        {
            rehouse = homes
        }
        var snapshot = evicted.compactMap { evictedID in
            snapshotEntry(for: evictedID, fallback: slot, space: context.space)
        }
        // A tiled requester's vacated tile joins the chapter, exactly as
        // in a swap chapter: undo returns the requester to the slot it
        // vacated instead of releasing a window that was tiled before
        // the request. A fresh requester adds no entry: its undo is the
        // pre-tile restore. Capture the entry before the write, but add
        // it only if the requester actually moved; a refused move keeps
        // its old slot, so it displaced nobody.
        let requesterEntry = previous.flatMap {
            snapshotEntry(for: id, fallback: $0, space: context.space)
        }
        let restoreBatch = restore(
            evicted.filter { rehouse[$0] == nil }, context: context)
        commit.requesterEntry = requesterEntry
        let placement = place(
            window: id, into: slot, context: context, observed: &commit.observed)
        switch placement {
        case .noRecord:
            break
        case .noFrame:
            commit.noFrame = true
        case .refused(let failures, let released):
            commit.failures += failures
            commit.requesterReleased = released
        case .placed(let deferred):
            commit.deferred = deferred
            // A requester that already held a tile moved like any other
            // occupant: the plan's late check narrates a silent ignore
            // instead of discarding a window with a home to return to.
            if let previous {
                commit.moves.append(
                    MoveVerification(window: id, from: previous, to: slot))
            }
        }
        // A restore refusal is its own failure now: it names the window
        // beside a refused placement instead of being dropped by
        // precedence.
        commit.failures += restoreBatch.failures
        commit.restoreVerifications += restoreBatch.verifications
        let clean = commit.clean
        if clean, let requesterEntry {
            snapshot.append(requesterEntry)
        }
        // Re-house commit: once the requester sits, each window that
        // stayed tiled moves into its home. The move only happens
        // when the requester's own placement landed: making room for a
        // request that failed would move a window for nothing, report
        // no destruction to undo, and promise an undo that cannot exist.
        // A refused re-house write falls back to the plain eviction for
        // that one window — its neighbours keep the halls they reached.
        // A refused fallback restore is a real failure: count it, and
        // keep the "went back" notice off the board.
        var restorationFailed = false
        for wid in evicted {
            guard let home = rehouse[wid] else { continue }
            guard clean else {
                let batch = restore([wid], context: context)
                commit.failures += batch.failures
                commit.restoreVerifications += batch.verifications
                if !batch.failures.isEmpty { restorationFailed = true }
                context.log("rehouse SKIPPED win\(wid): requester placement failed")
                continue
            }
            deferredRequests[wid] = nil
            let rehouseFrom = state.slot(of: wid)
            state.commit(window: wid, into: home)
            let write = applyLayout(for: wid, context: context, on: context.space)
            if write.stands {
                // A deferred off-Space write stands: the window keeps the
                // freed slot and reconciles when the canvas is visible.
                if write == .deferredOffSpace { commit.deferred = true }
                commit.rehoused.insert(wid)
                if let rehouseFrom {
                    commit.moves.append(
                        MoveVerification(window: wid, from: rehouseFrom, to: home))
                }
            } else {
                let name = appName(wid, context: context) ?? "A window"
                let batch = restore([wid], context: context)
                commit.failures += batch.failures
                commit.restoreVerifications += batch.verifications
                // Sticky: a later window's landed restore must not turn
                // an earlier refusal back off and let the board claim
                // every window went back.
                if !batch.failures.isEmpty {
                    restorationFailed = true
                } else {
                    // The re-house failed but the fallback restore landed:
                    // the window really did untangle, and the notice must
                    // name it instead of claiming only the survivors moved.
                    commit.untangled.append(name)
                }
                context.log(
                    "rehouse FAILED win\(wid) -> \(home.rawValue); falling back to eviction")
            }
        }
        // One refused restore leaves the board half torn down. A window
        // whose own fallback did land must not be narrated as "went back"
        // while its neighbour could not: the sentence would claim more of
        // the board than the screen shows.
        if restorationFailed {
            commit.untangled.removeAll()
        }
        if clean {
            // Hand the freed region to settle: it owns the one reflow
            // applier, which drops the cells the requester covers again
            // (they are occupied, so only true remainders reach the
            // survivors) and grows the one mergeable survivor, folding
            // its undo entries into this chapter.
            var freed = Set(evictedSlots.flatMap { $0.cells })
            if let previous {
                freed.formUnion(previous.cells)
            }
            commit.reflowFreed = freed
        }
        if !evicted.isEmpty {
            // Ordinary eviction gets the same narrative as a layout
            // switch: a notice naming the displaced app plus the shared
            // one-step undo. The switch was never special; it was
            // just the first destruction anyone bothered to narrate.
            // A re-house narrates itself in settle, after reflow can move
            // the victim again. The chapter is pushed even when the
            // requester's own write or one evictee's restore was refused:
            // the evictions that did happen must stay recoverable, and
            // dropping the whole chapter because one window refused would
            // make the others silent and unrecoverable. The failure list
            // still narrates the refused window, and no success notice is
            // written for it.
            commit.snapshot = snapshot
            commit.requester = clean ? id : nil
            if !restorationFailed, commit.notice == nil, commit.rehoused.isEmpty,
                restoreBatch.failures.isEmpty
            {
                commit.notice = Self.evictionNotice(names: evictedNames, count: evicted.count)
            }
        }
        return commit
    }

    /// One refused write in an action: which window, what the action was
    /// trying to do, and the frame it meant to put there. The push layer
    /// appends every refusal to the action's list; `failureMessage`
    /// composes the canvas's one sentence, so no branch has to decide
    /// whether its failure outranks another.
    struct Failure: Equatable {
        enum Kind: Hashable {
            /// A named placement or swap write: "X couldn't be tiled".
            case placement
            /// A reflow or reassert batch write, counted rather than named.
            case move
            /// A pre-tile restore or a rollback's reverse write: the
            /// window may still sit in its old tile.
            case restore
            /// A write the gateway accepted that the app never applied.
            /// The window keeps its record and slot, so the sentence
            /// narrates the disagreement instead of claiming a refusal.
            case ignored
        }

        /// The window that refused. One window counts once per kind even
        /// when a corrective pass rewrites it and is refused again: the
        /// menu's count must name windows, not write attempts.
        let window: WindowID
        let windowName: String
        let kind: Kind
        let frame: CGRect
    }

    /// The pair a plan branch commits and hands back: the canvas folds
    /// `error`/`notice` into its own readable state, `snapshot`/
    /// `requester`/`rehoused` into the undo chapter and verification, and
    /// `observed` into the coordinator effects.
    private struct Commit {
        var failures: [Failure] = []
        var notice: String?
        var snapshot: [EvictedWindow]?
        var requester: WindowID?
        /// The mover's vacated-slot entry, captured before its write. A
        /// move to a free slot has no eviction snapshot, but when its
        /// freed cells reflow into a survivor, settle appends this entry
        /// and names the requester so one undo returns the pre-event
        /// board.
        var requesterEntry: EvictedWindow?
        var reflowFreed: Set<TileCell>?
        /// Windows that stayed tiled by re-housing: the request made room
        /// for them, so they keep their record and are never restored.
        var rehoused: Set<WindowID> = []
        /// Names of re-housed windows whose home write was refused and
        /// whose fallback restore landed. They are not in `rehoused`, so
        /// the re-house notice would otherwise omit them.
        var untangled: [String] = []
        /// The requester had no slot before this action: only then is
        /// discarding its record the correct late-check rollback. A moved
        /// requester or a swap participant has a prior tile to return to,
        /// and the per-window discard would strand it.
        var requesterFirstTiling = false
        /// Restore writes that landed and need their late check: an app
        /// can report success and never move, and the evicted window is
        /// already out of the canvas, so the check narrates instead of
        /// rolling back.
        var restoreVerifications: [RestoreVerification] = []
        var observed: [WindowID] = []
        /// A placement or re-house write was deferred off-Space: its
        /// state stands, so the event narrates the deferral rather than
        /// an app refusal.
        var deferred = false
        /// A refused first placement released the requester's record, so
        /// the coordinator must clear its handle-table entry too. The
        /// transaction reports this instead of making `settle` re-probe
        /// record presence.
        var requesterReleased = false
        /// The requester was never placed because its live frame could
        /// not be read (`.noFrame`). Nothing was committed for it, so the
        /// branch is not clean even though no write failed.
        var noFrame = false
        /// Windows this branch untangled on a degraded path whose original
        /// decision (a swap) would not name them for forgetting.
        var forgotten: [WindowID] = []
        /// Every window this event moved from one slot to another (a
        /// moved requester, both swap sides, re-housed victims). Each
        /// carries the slot it left, so the plan's late check can name a
        /// silent ignore without guessing the pre-event board.
        var moves: [MoveVerification] = []

        /// True when nothing failed: neither a placement write nor any
        /// restore or reflow write, and the requester actually landed.
        var clean: Bool { failures.isEmpty && !noFrame }
    }

    /// One bulk restore's two answers: the refused writes for the action's
    /// failure list, and the late checks the landed ones need.
    private struct RestoreBatch {
        var failures: [Failure] = []
        var verifications: [RestoreVerification] = []
    }

    /// What `place` did: the occupancy committed and the write landed (or
    /// deferred off-Space), the write was refused and rolled back, or the
    /// window had no record to place. `released` says a refused first
    /// tiling dropped the requester's record, so the coordinator learns it
    /// from the branch instead of re-reading record presence.
    private enum PlacementResult {
        case placed(deferred: Bool)
        case refused([Failure], released: Bool)
        case noRecord
        /// No readable pre-tile frame: nothing was committed.
        case noFrame
    }

    /// One window's move in an action: the slot it leaves, the slot it
    /// takes, and the record to put back if the move is rolled back.
    /// `commit` owns the occupancy change and the forward write through the
    /// one policy; `rollback` owns the reverse write and appends its
    /// refusal to the action's failure list. Callers never write the
    /// reverse frame themselves and cannot drop its outcome.
    private struct MoveAttempt {
        let id: WindowID
        let from: Slot?
        let to: Slot
        let previousRecord: WindowRecord?
        /// The expansion the window wore before the move, if any. A move
        /// that commits re-places the window onto a tile, so the canvas
        /// stops calling it expanded; a rolled-back move never happened
        /// and puts the entry back.
        let previousExpanded: CGRect?
        /// The canvas the write targets. Nil is the display-less fallback
        /// of a legacy undo snapshot; everything else passes the action's
        /// canvas.
        let space: TilingSpaceKey?
        private var landing: FrameWriter.Result?

        init(
            moving id: WindowID, into to: Slot, in canvas: TilingSpace,
            space: TilingSpaceKey? = nil
        ) {
            self.id = id
            self.from = canvas.state.slot(of: id)
            self.to = to
            self.previousRecord = canvas.records[id]
            self.previousExpanded = canvas.expanded[id]
            self.space = space
        }

        /// Commits the target occupancy and writes it through the shared
        /// policy. A window with no record still moves in state (the
        /// reflow batch's defensive case) but has no frame to write.
        @discardableResult
        mutating func commit(
            in canvas: inout TilingSpace, context: TilingSpace.Context
        ) -> FrameWriter.Result {
            canvas.state.commit(window: id, into: to)
            // A window moved into a slot is no longer covering the
            // layout: leaving a stale entry here would make the next
            // reassert (or a display change) re-fill it to the screen
            // and cover the neighbour it was just placed beside.
            canvas.expanded[id] = nil
            guard canvas.records[id] != nil else {
                landing = .skippedNoOp
                return .skippedNoOp
            }
            let result = canvas.applyLayout(
                for: id, context: context, on: space ?? context.space)
            landing = result
            return result
        }

        /// Restores the captured slot and record, then writes the reverse
        /// frame home when the forward write reached the gateway: a
        /// refusal can still be a partial write the app left behind, so
        /// the old frame is reasserted rather than trusted. A deferred
        /// write never touched the screen and needs no reverse. A refused
        /// reverse write appends itself to `failures`; the caller cannot
        /// discard it.
        mutating func rollback(
            in canvas: inout TilingSpace, context: TilingSpace.Context,
            failures: inout [Failure]
        ) {
            let reachedGateway = landing != nil && landing != .deferredOffSpace
            guard let from else {
                // A refused first tiling has no slot to return to: the
                // record goes with the occupancy.
                canvas.forget(id, context: context)
                return
            }
            canvas.state.commit(window: id, into: from)
            canvas.records[id] = previousRecord
            canvas.expanded[id] = previousExpanded
            guard reachedGateway, canvas.records[id] != nil else { return }
            guard canvas.applyLayout(
                for: id, context: context, on: space ?? context.space) == .refused
            else { return }
            failures.append(
                Failure(
                    window: id,
                    windowName: canvas.appName(id, context: context) ?? "A window",
                    kind: .restore,
                    frame: canvas.rect(for: from)))
        }
    }

    // MARK: Eviction narrative

    /// The re-house notice: the windows stayed tiled, so the notice names
    /// where they moved. Composed in `settle` after reflow, when every
    /// final slot is known. One window keeps its own sentence; two named
    /// windows each get a verb and a slot; anything else — a third window,
    /// or a name AX could not answer — falls back to a count, because a
    /// sentence with "That window" twice tells nobody where anything went.
    static func rehouseNotice(homes: [(name: String?, slot: Slot)]) -> String {
        guard let first = homes.first else { return "" }
        let head: String
        switch homes.count {
        case 1:
            let name = first.name ?? "That window"
            head = "\(name) moved to \(SlotPresentation.title(of: first.slot)) to make room."
        case 2 where homes.allSatisfy({ $0.name != nil }):
            head =
                "\(first.name!) moved to \(SlotPresentation.title(of: first.slot))"
                + " and \(homes[1].name!) moved to \(SlotPresentation.title(of: homes[1].slot))"
                + " to make room."
        case 2:
            head = "2 windows moved to the other side to make room."
        default:
            head = first.name.map {
                "\($0) and \(homes.count - 1) other windows moved to the other side to make room."
            } ?? "\(homes.count) windows moved to the other side to make room."
        }
        return head + MenuText.undoRecoveryHint
    }

    /// One snapshot entry per displaced window, captured before the
    /// restore deletes its record: the handle to find it again, the slot
    /// to return it to, the frame it held before tiling. `fallback` is
    /// the branch's requested slot, used when occupancy is already gone by
    /// capture time.
    private func snapshotEntry(
        for evictedID: WindowID, fallback: Slot, space: TilingSpaceKey?
    ) -> EvictedWindow? {
        evictedEntry(
            for: evictedID, slot: state.slot(of: evictedID) ?? fallback, space: space)
    }

    /// One undo entry for `id`'s `slot`: the handle to find it again, the
    /// slot to return it to, the quarter-sized frame it floats at. The chapter
    /// stores the sized frame, not the raw pre-tile frame, so a later undo
    /// re-place and a later untile agree on where the window sits. A zero
    /// record writes nothing on untile, so it stays zero here too. Nil when
    /// the record is gone. The footprint is always quarter size.
    private func evictedEntry(
        for id: WindowID, slot: Slot, space: TilingSpaceKey?
    ) -> EvictedWindow? {
        records[id].map { record in
            let raw = record.preTileFrame
            let sized = raw == .zero ? raw : grid.sizedUntileFrame(
                keepingTopOf: raw, in: visibleFrame)
            return EvictedWindow(
                handle: record.handle, slot: slot, preTileFrame: sized, space: space)
        }
    }

    /// The eviction notice: names the displaced app when known ("where
    /// did Safari go?" beats "1 window moved"), plus the shared
    /// one-step undo with its global reach. Falls back to the real
    /// evicted count when the gateway names nothing: never a hardcoded
    /// "1 window" for N unnamed windows.
    private static func evictionNotice(names: [String], count: Int) -> String {
        let head: String
        switch names.count {
        case 0:
            head = count == 1
                ? "1 window went back to where it was."
                : "\(count) windows went back to where they were."
        case 1:
            head = "\(names[0]) went back to where it was."
        case 2:
            head = "\(names[0]) and \(names[1]) went back to where they were."
        default:
            head = "\(names[0]) and \(names.count - 1) more went back to where they were."
        }
        return head + MenuText.undoRecoveryHint
    }

    /// A refused placement or swap write, named for the announcement and
    /// carrying the frame the branch meant to write.
    private func placementFailure(
        for id: WindowID, slot: Slot, context: Context
    ) -> Failure {
        Failure(
            window: id,
            windowName: appName(id, context: context) ?? "That window",
            kind: .placement,
            frame: rect(for: slot))
    }

    /// One failure per window per kind. A refused window an achieved-edge
    /// pass rewrites and is refused again is one refusal, not two; two
    /// windows of the same app stay two.
    static func deduplicated(_ failures: [Failure]) -> [Failure] {
        struct Key: Hashable {
            let window: WindowID
            let kind: Failure.Kind
        }
        var seen = Set<Key>()
        return failures.filter {
            seen.insert(Key(window: $0.window, kind: $0.kind)).inserted
        }
    }

    /// The one canvas sentence for an action's failures. Each kind speaks
    /// once: named placement refusals, counted batch moves, and named
    /// restores keep their own wording, and a second refusal cannot
    /// overwrite the first.
    static func failureMessage(_ failures: [Failure]) -> String? {
        let failures = deduplicated(failures)
        guard !failures.isEmpty else { return nil }
        var sentences: [String] = []
        let placements = failures.filter { $0.kind == .placement }
        if !placements.isEmpty {
            sentences.append(
                placements.count == 1
                    ? refusalMessage(windowName: placements[0].windowName)
                    : refusalMessage(count: placements.count))
        }
        let moves = failures.filter { $0.kind == .move }
        if !moves.isEmpty {
            sentences.append(refusalMessage(count: moves.count))
        }
        let restores = failures.filter { $0.kind == .restore }
        if !restores.isEmpty {
            sentences.append(
                MenuText.restoreFailureMessage(restores.map(\.windowName)))
        }
        let ignores = failures.filter { $0.kind == .ignored }
        if !ignores.isEmpty {
            sentences.append(
                ignores.count == 1
                    ? MenuText.moveIgnoredAnnouncement(
                        windowName: ignores[0].windowName)
                    : MenuText.moveIgnoredAnnouncement(count: ignores.count))
        }
        return sentences.joined(separator: " ")
    }

    // MARK: Placement helpers

    /// The rect `slot` occupies on this canvas: the one place an occupant's
    /// frame is derived, so the tile gap cannot be applied on one path and
    /// forgotten on another.
    func rect(for slot: Slot) -> CGRect {
        grid.rect(for: slot, in: visibleFrame, gap: windowGap)
    }

    /// Places `id` into `slot`. A refusal rolls the occupancy back through
    /// the move transaction; a deferred off-Space write stands and is
    /// returned as such so the event narrates the deferral.
    /// Whether placing `id` would have no pre-tile frame to record: a
    /// first tiling whose live frame reads nil or the `.zero` sentinel and
    /// whose record carries no frame yet. `.zero` means "no frame
    /// recorded", not a real geometry: `restore` refuses to write it, so
    /// accepting it here would strand the window on a later untile. The
    /// only window this can strand, so the refusal check and `place` share
    /// one predicate.
    private func placeWouldLoseTheFrame(_ id: WindowID, context: Context) -> Bool {
        guard state.slot(of: id) == nil, let record = records[id],
            record.preTileFrame == .zero
        else { return false }
        guard let live = context.gateway.frame(of: record.handle) else { return true }
        return live == .zero
    }

    private mutating func place(
        window id: WindowID, into slot: Slot,
        context: Context, observed: inout [WindowID]
    ) -> PlacementResult {
        guard var record = records[id] else { return .noRecord }
        var move = MoveAttempt(moving: id, into: slot, in: self)
        if move.from == nil {
            // First tiling: remember where to restore when untiled.
            // A window moving between overlapping slots (e.g. Left -> BottomLeft)
            // keeps its original pre-tile frame. A `.zero` live frame is
            // the "no frame recorded" sentinel, not a geometry `restore`
            // can ever write back, so it reads as unreadable and the
            // stored frame (when there is one) answers instead.
            let live = context.gateway.frame(of: record.handle)
            let readable = live == .zero ? nil : live
            guard let preTile = readable
                ?? (record.preTileFrame == .zero ? nil : record.preTileFrame)
            else {
                // Defensive: `apply` refused before anything was
                // displaced. A caller that reaches `execute` directly gets
                // the same refusal rather than a zero pre-tile frame.
                return .noFrame
            }
            record.preTileFrame = preTile
            records[id] = record
        }
        let result = move.commit(in: &self, context: context)
        observed.append(id)
        if result == .refused {
            // Name the window before the record (the only source of its
            // app name) can go, then let the move restore the slot or
            // forget a first tiling's record. A refused reverse write
            // joins the same action's list.
            var failures = [
                placementFailure(for: id, slot: slot, context: context)
            ]
            let released = move.from == nil
            move.rollback(in: &self, context: context, failures: &failures)
            if let previous = move.from {
                context.log(
                    "place FAILED win\(id) -> \(slot.rawValue); kept \(previous.rawValue)")
            } else {
                context.log("place FAILED win\(id) -> \(slot.rawValue)")
            }
            return .refused(failures, released: released)
        }
        // A deferred off-Space write is not a failure: the occupancy
        // stands and reconciles when the canvas becomes visible. Retain
        // the requested slot so the swipe-back reassert re-issues it,
        // exactly as a deferred reflow reconciles.
        if result == .deferredOffSpace {
            deferredRequests[id] = .slot
        }
        context.log("place win\(id) -> \(slot.rawValue)")
        return .placed(deferred: result == .deferredOffSpace)
    }

    /// Drops the window's record, expansion, tracker entries, and
    /// occupancy. Callers perform any frame write first; this only
    /// forgets. Shared by untiling, silent-ignore rollback, and untile-all.
    private mutating func forget(_ id: WindowID, context: Context) {
        records[id] = nil
        expanded[id] = nil
        deferredRequests[id] = nil
        context.tracker.forget(id)
        state.remove(window: id)
    }

    /// Restores the window's slot-sized floating frame and releases its slot,
    /// going through the one write policy every other push shares: the sized
    /// target keeps the pre-tile frame's origin and takes the quarter
    /// footprint, kept inside the visible frame. A target the
    /// window already holds is skipped, and a canvas the user cannot see
    /// defers rather than writing blind. `landed` is false only when the
    /// gateway refused the write, so the caller can say so instead of
    /// silently leaving a stray window behind; a landed write also reports
    /// the late check that reads its frame back, because an app can report
    /// success and never move. A refused write normally
    /// releases the slot too; undo's fresh requester passes
    /// `keepingOccupancyOnRefusal` so the window stays the owner of the
    /// slot it visibly holds, mirroring `place`'s rollback. The footprint is
    /// always quarter size. The coordinator's undo reuses this for the
    /// chapter's requester.
    @discardableResult
    mutating func restore(
        window id: WindowID, context: Context, keepingOccupancyOnRefusal: Bool = false
    ) -> RestoreOutcome {
        var restored = true
        var refused = false
        var verification: RestoreVerification?
        if let record = records[id], record.preTileFrame != .zero {
            let target = grid.sizedUntileFrame(
                keepingTopOf: record.preTileFrame, in: visibleFrame)
            // The frame the window must leave is where it actually is: an
            // expanded window keeps its slot while it covers the canvas, so
            // the slot rect would never match its live frame and its silent
            // ignore would go unreported.
            let from = expanded[id] != nil
                ? visibleFrame
                : state.slot(of: id).map { rect(for: $0) }
            let result = context.frameWriter.write(
                id, handle: record.handle, to: target,
                bounds: visibleFrame, on: context.space, check: .none)
            if result == .deferredOffSpace {
                // Deferred: nothing was written. Retain the sized restore so the
                // swipe-back reassert lands it once the canvas is visible.
                // `from` is the frame the late check reads back: an app
                // that ignores the landing write leaves the window here.
                deferredRestores[record.handle] = DeferredRestore(
                    id: id, frame: target, from: from, space: context.space)
            }
            if result == .written, let from {
                // Only a window leaving a tile can end up stranded in it;
                // a record with no slot has no tile to be stuck in.
                verification = RestoreVerification(
                    handle: record.handle,
                    name: appName(id, context: context) ?? "A window",
                    target: target, from: from)
            }
            restored = result.stands
            refused = result == .refused
        }
        if refused, keepingOccupancyOnRefusal {
            return RestoreOutcome(landed: false, verification: nil)
        }
        forget(id, context: context)
        return RestoreOutcome(landed: restored, verification: verification)
    }

    /// Restores every window in `ids`, returning one failure per refused
    /// quarter-sized write and one late check per write that landed. The
    /// sized frame is captured before the restore releases the record, so
    /// the failure carries the intent that did not land and the check can
    /// name the frame the window was meant to reach.
    private mutating func restore(
        _ ids: [WindowID], context: Context
    ) -> RestoreBatch {
        var batch = RestoreBatch()
        for evicted in ids {
            let name = appName(evicted, context: context) ?? "A window"
            let raw = records[evicted]?.preTileFrame ?? .zero
            let frame = raw == .zero ? raw : grid.sizedUntileFrame(
                keepingTopOf: raw, in: visibleFrame)
            let result = restore(
                window: evicted, context: context)
            if let verification = result.verification {
                batch.verifications.append(verification)
            }
            if !result.landed {
                batch.failures.append(
                    Failure(
                        window: evicted, windowName: name, kind: .restore,
                        frame: frame))
            }
        }
        return batch
    }

    /// One reconcile pass over a map of deferred work: attempt every
    /// entry through `write` and keep only the ones still held off-Space,
    /// dropping the rest. A landed write is done; a refused one is
    /// recorded by the `write` closure (which owns the message). The one
    /// skeleton shared by the deferred-restore and deferred-request
    /// reconciles, so neither can drift on what a deferral retains.
    private static func reconcile<Key: Hashable, Value>(
        _ pending: [Key: Value],
        write: (Key, Value) -> FrameWriter.Result
    ) -> [Key: Value] {
        var remaining: [Key: Value] = [:]
        for (key, value) in pending where write(key, value) == .deferredOffSpace {
            remaining[key] = value
        }
        return remaining
    }

    /// Writes every deferred off-Space pre-tile restore now that the
    /// canvas is visible, then drops it: the restore's intent stands and
    /// lands here, exactly as a deferred reflow lands on the reassert. A
    /// canvas still hidden defers it again; a genuine refusal is returned
    /// for the reassert's one sentence, so this pass's named failure can
    /// never be replaced by the request pass's generic count. A write the
    /// app answers with success but leaves at the frame it was deferred
    /// from is the same silent ignore the visible restore's late check
    /// narrates: the window never left the tile it no longer owns. The
    /// window is already untiled, so its tracker entry is cleared after
    /// the write (no phantom expectation).
    private mutating func reconcileDeferredRestores(context: Context) -> [Failure] {
        guard !deferredRestores.isEmpty else { return [] }
        var failures: [Failure] = []
        // A window that died while parked can never land its restore:
        // writing against its released handle reads as an app refusal and
        // the notice would name a window the user closed. Drop it here,
        // where the death becomes visible, instead of narrating a ghost.
        let pending = deferredRestores.filter {
            context.gateway.liveness(of: $0.key) != .dead
        }
        deferredRestores = Self.reconcile(pending) { handle, restore in
            // A cross-display drag-out names the drop canvas. The origin
            // canvas must not write it against its own visibility; keep
            // the entry for the destination's own pass.
            if let target = restore.space, target != context.space {
                return .deferredOffSpace
            }
            let report = context.frameWriter.writeReportingApplied(
                restore.id, handle: handle, to: restore.frame,
                bounds: visibleFrame, on: context.space, check: .none)
            context.tracker.forget(restore.id)
            let name = context.gateway.appName(of: handle) ?? "A window"
            if report.result == .refused {
                failures.append(
                    Failure(
                        window: restore.id, windowName: name,
                        kind: .restore, frame: restore.frame))
            } else if report.result == .written,
                let from = restore.from,
                let applied = report.applied,
                DragTracker.framesClose(
                    applied, from, tolerance: DragTracker.echoTolerance),
                !DragTracker.framesClose(
                    applied, restore.frame, tolerance: DragTracker.echoTolerance)
            {
                // The write "succeeded" and the frame never moved: the
                // app ignored it, exactly as the visible restore's late
                // check would find. Narrate the restore as failed.
                failures.append(
                    Failure(
                        window: restore.id, windowName: name,
                        kind: .restore, frame: restore.frame))
            }
            return report.result
        }
        return failures
    }

    /// Re-issues every retained slot/expand request now that the canvas is
    /// visible, dropping each as it lands: the deferred-intent half of the
    /// swipe-back reassert, mirroring `reconcileDeferredRestores`. A
    /// canvas still hidden defers the request again; a genuine refusal
    /// narrates the shared message. An expand lands by writing the screen
    /// frame and recording `expanded[id]`, so the plan that follows leaves
    /// the covering window where it is. The one-full-size rule holds here
    /// too: a landing expansion returns any current coverer to its tile,
    /// and gives the screen back (as a refusal) when that return is
    /// refused. The reassert plan runs after this pass, so a rolled-back
    /// window is re-derived into its slot there.
    @discardableResult
    mutating func reconcileDeferredRequests(context: Context) -> [Failure] {
        guard !deferredRequests.isEmpty else { return [] }
        // The record is the ownership primitive: a request whose window
        // left this canvas is stale and simply dropped.
        let pending = deferredRequests.filter { records[$0.key] != nil }
        // A request issued while this loop runs (a collapse an expansion
        // had to park) wins over an older retained one for the same
        // window, so an empty table is rebuilt as the loop goes.
        deferredRequests = [:]
        var failures: [Failure] = []
        for (id, request) in pending {
            func noteRefusal() {
                failures.append(
                    Failure(
                        window: id,
                        windowName: appName(id, context: context) ?? "A window",
                        kind: .move, frame: visibleFrame))
            }
            /// The write reported success but the app left the window at
            /// `from`: the same silent ignore a visible write's late
            /// check narrates. A deferred request has no destructive
            /// check of its own, so read the applied frame back now.
            func noteIgnored(from: CGRect?, target: CGRect, applied: CGRect?) {
                guard let from, let applied,
                    DragTracker.framesClose(
                        applied, from, tolerance: DragTracker.echoTolerance),
                    !DragTracker.framesClose(
                        applied, target, tolerance: DragTracker.echoTolerance)
                else { return }
                failures.append(
                    Failure(
                        window: id,
                        windowName: appName(id, context: context) ?? "A window",
                        kind: .ignored, frame: target))
            }
            let result: FrameWriter.Result
            switch request {
            case .slot:
                let from = records[id].flatMap {
                    context.gateway.frame(of: $0.handle)
                }
                let report = applyLayoutReporting(
                    for: id, context: context, on: context.space)
                result = report.result
                if result == .written,
                    let target = state.slot(of: id).map({ rect(for: $0) })
                {
                    noteIgnored(from: from, target: target, applied: report.applied)
                }
            case .expand(let saved):
                let from = records[id].flatMap {
                    context.gateway.frame(of: $0.handle)
                }
                let report = writeExpandedFrameReporting(
                    id, to: visibleFrame, context: context)
                result = report.result
                var ignored = false
                if result == .written {
                    let before = failures.count
                    noteIgnored(
                        from: from, target: visibleFrame, applied: report.applied)
                    ignored = failures.count > before
                }
                if !ignored, result == .written || result == .skippedNoOp {
                    expanded[id] = saved
                    if returnOtherExpandedToTile(besides: id, context: context) != nil {
                        // The coverer would not return to its tile, so
                        // this expansion cannot land without breaking the
                        // rule: give the screen back.
                        let restored = writeExpandedFrame(id, to: saved, context: context)
                        if restored == .written || restored == .skippedNoOp {
                            expanded[id] = nil
                        }
                        noteRefusal()
                    }
                }
                if result == .refused { noteRefusal() }
            case .collapse(let frame):
                let from = records[id].flatMap {
                    context.gateway.frame(of: $0.handle)
                }
                let report = writeExpandedFrameReporting(
                    id, to: frame, context: context)
                result = report.result
                if result == .written {
                    noteIgnored(from: from, target: frame, applied: report.applied)
                }
                if result == .refused { noteRefusal() }
            }
            if result == .deferredOffSpace {
                // A newer request issued during this pass for the same
                // window (a collapse an earlier expansion parked) stays:
                // it is the user's last intent.
                if deferredRequests[id] == nil { deferredRequests[id] = request }
            }
        }
        return failures
    }

    /// Applies `id`'s slot rect on `space` (nil selects the display-less
    /// fallback for legacy/headless snapshots). Returns the shared write
    /// policy's result; the tracker bookkeeps the write for echo
    /// suppression. Every caller reads it through `Result.stands`: only a
    /// gateway refusal is a failure. A deferred off-Space write stands —
    /// the canvas is not written blind, and the committed state reconciles
    /// when the canvas becomes visible — exactly as `writeRects` treats a
    /// deferred reflow.
    @discardableResult
    private func applyLayout(
        for id: WindowID, context: Context, on space: TilingSpaceKey?
    ) -> FrameWriter.Result {
        applyLayoutReporting(for: id, context: context, on: space).result
    }

    /// `applyLayout`, plus the frame the app showed after the write. The
    /// deferred-request pass reads it back to narrate a silent ignore at
    /// the swipe back; every other caller needs only the result.
    private func applyLayoutReporting(
        for id: WindowID, context: Context, on space: TilingSpaceKey?
    ) -> (result: FrameWriter.Result, applied: CGRect?) {
        guard let record = records[id], let slot = state.slot(of: id) else {
            return (.refused, nil)
        }
        let bounds = visibleFrame
        let target = rect(for: slot)
        // The shared write policy: a no-op target counts as success
        // without a write, and a hidden canvas defers. The check is
        // `.none`: settle schedules the plan's convergence check, so a
        // per-write check would double-schedule. No canvas
        // (legacy/headless snapshots) resolves to the display-less
        // fallback, which the visibility policy treats as visible.
        let canvas = space ?? .displayless
        let report = context.frameWriter.writeReportingApplied(
            id, handle: record.handle, to: target, bounds: bounds,
            on: canvas, check: .none)
        context.log(
            "applyLayout win\(id) slot=\(slot.rawValue) bounds=\(bounds) "
                + "target=\(target) result=\(report.result)")
        return (report.result, report.applied)
    }

    private func appName(_ id: WindowID, context: Context) -> String? {
        records[id].flatMap { context.gateway.appName(of: $0.handle) }
    }

    // MARK: Reflow

    /// What one reflow pass produced: the undo entries for survivors that
    /// moved, plus every refused write in the batch. A failed pass rolls
    /// all survivors back and returns no undo entries; its failures still
    /// travel to the action that triggered it.
    struct ReflowResult {
        var undoEntries: [EvictedWindow] = []
        /// The survivors this pass grew, with the slot each left and
        /// took: the settled event verifies each one, because a survivor
        /// that reports success and never moves would leave state
        /// claiming a slot the screen never took.
        var growth: [GrowthVerification] = []
        var failures: [Failure] = []
    }

    /// Applies reflow on this canvas after a tiled window left it or
    /// freed cells by moving: the one survivor whose cells merge with
    /// the freed cells into a whole slot moves into it, with the
    /// preferred side from the context winning when both flanks could
    /// grow (see `TilingState.reflow`). Callers have already removed the
    /// leaving window; the requester, evicted, and expanded windows never
    /// grow (the expanded exclusion lives here now, not with the pure
    /// rule). A hole no survivor merges into exactly stays empty. A
    /// Feature setting can turn the pass off: the cells then stay empty
    /// and the event's other displacement rules are unchanged. Refused
    /// writes roll every survivor back through the move transaction and
    /// return their failures, so state and screen never disagree about
    /// who holds the freed cells.
    ///
    /// Returns the undo entries for the survivors that moved: callers
    /// fold them into the triggering event's undo chapter, or start one
    /// when the reflow stands alone.
    @discardableResult
    mutating func reflow(
        _ freed: Set<TileCell>, excluding: Set<WindowID> = [], context: Context
    ) -> ReflowResult {
        guard context.reflowEnabled, !freed.isEmpty else { return ReflowResult() }
        // Expanded windows keep covering the layout; they never grow.
        let skip = excluding.union(
            Set(state.occupants.filter { expanded[$0.value] != nil }.map(\.value)))
        let placements = state.reflow(
            freed: freed, excluding: skip, direction: context.reflowDirection)
        guard !placements.isEmpty else { return ReflowResult() }
        // One transaction per survivor: commit writes the grown slot, and
        // rollback owns the old rect when the batch must return to its
        // pre-reflow state.
        var moves: [MoveAttempt] = []
        for (wid, target) in placements.sorted(by: { $0.key < $1.key }) {
            guard state.slot(of: wid) != nil else { continue }
            moves.append(
                MoveAttempt(
                    moving: wid, into: target, in: self, space: context.space))
        }
        guard !moves.isEmpty else { return ReflowResult() }
        // A hidden canvas's survivors grow in state now but are written
        // when the user swipes back: sizing an off-Space window can move
        // it onto the visible Space, which would break the independence
        // the layout exists to provide. The FrameWriter defers those
        // writes and marks the canvas stale for the swipe back.
        var failures: [Failure] = []
        for index in moves.indices {
            guard moves[index].commit(in: &self, context: context) == .refused
            else { continue }
            failures.append(
                Failure(
                    window: moves[index].id,
                    windowName: appName(moves[index].id, context: context) ?? "A window",
                    kind: .move,
                    frame: rect(for: moves[index].to)))
        }
        if !failures.isEmpty {
            // The batch is all-or-nothing: every survivor returns to the
            // slot it held, and every forward write that reached the
            // gateway is reversed. A refused reverse write joins the same
            // list instead of being discarded.
            for index in moves.indices {
                moves[index].rollback(
                    in: &self, context: context, failures: &failures)
            }
            return ReflowResult(failures: failures)
        }
        context.log("reflow \(moves.map { "win\($0.id)->\($0.to.rawValue)" }.joined(separator: ", "))")
        return ReflowResult(
            undoEntries: moves.compactMap { move in
                move.from.flatMap {
                    evictedEntry(for: move.id, slot: $0, space: context.space)
                }
            },
            growth: moves.compactMap { move in
                move.from.map {
                    GrowthVerification(window: move.id, from: $0, to: move.to)
                }
            })
    }

    /// Rolls a reflow survivor's occupancy back after its growth write was
    /// silently ignored. The screen never moved, so nothing is written
    /// here: the window keeps its record and its slot and stays exactly
    /// where the app left it. The controller owns the tracker reset and
    /// the narration; this is only the occupancy put back.
    mutating func rollbackGrowth(_ growth: GrowthVerification) {
        guard state.slot(of: growth.window) == growth.to else { return }
        state.commit(window: growth.window, into: growth.from)
    }

    /// One push pass through the shared write policy: the pairs the
    /// gateway actually wrote, which the reassert reads back as achieved
    /// frames, plus every refused write for the action's failure list. A
    /// deferred (off-Space) write is not a failure: the FrameWriter has
    /// already marked the canvas stale and the pushed state stands for
    /// reconciliation when the canvas becomes visible — the placement
    /// path's contract, read through the same `Result.stands`.
    private struct WritePass {
        /// Each landed write with the frame the app showed afterwards
        /// (`nil` when the policy's post-write read failed). The achieved
        /// edge is read from here, not from a third gateway read.
        var written: [(id: WindowID, target: CGRect, applied: CGRect?)] = []
        var failures: [Failure] = []
    }

    /// Performs one push through the shared write policy, collecting each
    /// refusal with the frame it meant to write. The caller composes the
    /// canvas error once for the action. `check` is each write's
    /// convergence declaration: a placement's pass rolls back when the app
    /// ignores it, while a self-resize repair declares none, because
    /// nothing was placed and a silent ignore leaves the window where it
    /// stands.
    private func writeRects(
        _ rects: [WindowID: CGRect], check: FrameWriter.Check = .none,
        context: Context
    ) -> WritePass {
        var pass = WritePass()
        for (id, target) in rects {
            guard let record = records[id] else { continue }
            let report = context.frameWriter.writeReportingApplied(
                id, handle: record.handle, to: target, bounds: visibleFrame,
                on: context.space, check: check)
            switch report.result {
            case .written:
                pass.written.append(
                    (id: id, target: target, applied: report.applied))
            case .refused:
                pass.failures.append(
                    Failure(
                        window: id,
                        windowName: appName(id, context: context) ?? "A window",
                        kind: .move, frame: target))
            case .skippedNoOp, .deferredOffSpace: break
            }
        }
        return pass
    }

    static func refusalMessage(count: Int) -> String {
        count == 1
            ? "Couldn't move that window: the app refused to resize it."
            : "Couldn't move \(count) windows: an app refused to resize."
    }

    /// The standard refusal sentence for a window whose resize its app
    /// refused. One declaration, so the placement branch and the late
    /// convergence rollback cannot drift apart.
    static func refusalMessage(windowName name: String) -> String {
        "\(name) couldn't be tiled: the app refused to resize it."
    }

    // MARK: Untile / evict / release

    /// Leaves one window in the slot-sized floating frame at its pre-tile
    /// origin and releases its slot, then lets the freed cells reflow
    /// (when `reflowing`). The freed cells' survivor moves into them and
    /// shares the leave's undo chapter; the restore itself keeps no
    /// chapter (the frame IS the recovery).
    mutating func untile(window id: WindowID, reflowing: Bool, context: Context) -> Outcome {
        error = nil
        notice = nil
        let slot = state.slot(of: id)
        let name = appName(id, context: context) ?? "A window"
        // A user-facing untile keeps the slot when the app refuses the
        // pre-tile write: the window is visibly still in that tile, so
        // releasing the slot and growing a survivor over it would make
        // state and screen disagree. Undo's preparatory untiles still
        // release the slot on refusal: their purpose is to make room for
        // the chapter's restoration, and the caller records the failure.
        let restore = restore(
            window: id, context: context,
            keepingOccupancyOnRefusal: reflowing)
        if !restore.landed {
            error = MenuText.restoreFailureMessage([name])
            if reflowing {
                // The window never left its tile. Keep the record and the
                // slot; do not reflow the cells it still occupies.
                return Outcome(result: .refused(windowName: name))
            }
        }
        var outcome: Outcome
        if reflowing {
            outcome = leave(window: id, from: slot, context: context)
        } else {
            outcome = Outcome(forget: [id])
        }
        if let verification = restore.verification {
            outcome.verifyRestores.append(verification)
        }
        return outcome
    }

    /// Evicts one window: the untile path, refusing early when the
    /// window holds no slot. The coordinator answers `.nothingToEvict`.
    mutating func evict(window id: WindowID, context: Context) -> Outcome {
        guard state.slot(of: id) != nil else {
            // No slot: not tiled, so any record the window still wears is
            // stale ownership. Drop it: a record exists only while the
            // window is tiled, and the coordinator clears its handle
            // table through the outcome.
            forget(id, context: context)
            return Outcome(result: .nothingToEvict, forget: [id])
        }
        return untile(window: id, reflowing: true, context: context)
    }

    /// Releases a window with no frame write: the untile path without the
    /// restore (the window is gone or is leaving this canvas), reflowing
    /// its freed cells and pushing the survivor chapter. The coordinator's
    /// prune and destroy paths call this once the death standard agrees;
    /// it also releases a live record another canvas is about to claim, so
    /// a handle never resolves to two canvases at once.
    mutating func release(window id: WindowID, context: Context) -> Outcome {
        // No restored window stays on this canvas (the window is gone or
        // moving canvases), so nothing must be put below the survivors:
        // raising here would only bury unrelated floating windows the
        // user is using in front of the layout.
        var outcome = leave(window: id, from: state.slot(of: id), context: context)
        outcome.raise = false
        return outcome
    }

    /// Releases a set of windows with no frame writes: the death/termination
    /// batch. Every record leaves, the union of their slots reflows once,
    /// and one chapter covers the survivors' growth. Releasing one window
    /// at a time would let a survivor grow into the first freed cells and
    /// then block the next release's reflow, so a multi-window quit could
    /// settle into a different board than one event.
    mutating func releaseAll(_ ids: [WindowID], context: Context) -> Outcome {
        var freed: Set<TileCell> = []
        var forgotten: [WindowID] = []
        for id in ids {
            if let slot = state.slot(of: id) {
                freed.formUnion(slot.cells)
            }
            guard records[id] != nil || state.slot(of: id) != nil else { continue }
            forget(id, context: context)
            forgotten.append(id)
        }
        guard !forgotten.isEmpty else { return Outcome() }
        let reflowResult = reflow(freed, context: context)
        pushUndo(snapshot: reflowResult.undoEntries, requester: nil)
        if let message = Self.failureMessage(reflowResult.failures) {
            error = message
        }
        return Outcome(
            forget: forgotten, raise: false,
            verifyGrowth: reflowResult.growth)
    }

    /// Drag-out untile: the drop IS the placement, so the pre-tile frame
    /// is never restored — but the drop takes the quarter footprint at the
    /// drop origin, written through the one write policy every other exit
    /// shares. The freed cells still reflow and the survivor is raised,
    /// chapter and all. `placement` names the drop display's canvas and
    /// visible frame when the window was dropped on another display (the
    /// coordinator resolves it the way a birth resolves its display);
    /// nil sizes and writes against this canvas, as every single-display
    /// exit does.
    mutating func untileFromDrag(
        window id: WindowID, context: Context,
        placement: DragOutPlacement? = nil
    ) -> Outcome {
        error = nil
        notice = nil
        var dropRefused = false
        var crossCanvasRestores: [WindowHandle: DeferredRestore] = [:]
        if let record = records[id] {
            // The live drop frame owns the origin; an unreadable drop
            // falls back to the pre-tile origin, and a zero record writes
            // nothing, exactly like a zero restore. An explicit placement
            // already carries the readable drop frame's sized target.
            let drop: DragOutPlacement?
            if let placement {
                drop = placement
            } else if let source = context.gateway.frame(of: record.handle)
                ?? (record.preTileFrame == .zero ? nil : record.preTileFrame)
            {
                drop = DragOutPlacement(
                    target: grid.sizedUntileFrame(
                        keepingTopOf: source, in: visibleFrame),
                    bounds: visibleFrame, space: context.space)
            } else {
                drop = nil
            }
            if let drop {
                let result = context.frameWriter.write(
                    id, handle: record.handle, to: drop.target,
                    bounds: drop.bounds, on: drop.space, check: .none)
                if result == .deferredOffSpace {
                    // A drag-out drop writes the frame the user already
                    // dropped the window at; there is no old tile for a
                    // late check to find it stuck in. A drop on another
                    // display files the entry on the drop canvas, whose
                    // reassert owns that canvas's visibility.
                    let restore = DeferredRestore(
                        id: id, frame: drop.target, from: nil, space: drop.space)
                    if drop.space == context.space {
                        deferredRestores[record.handle] = restore
                    } else {
                        crossCanvasRestores[record.handle] = restore
                    }
                } else if result == .refused {
                    // The app refused the drop write. The slot still
                    // releases (the drag left it), but no survivor may
                    // grow into the cells: the window is physically where
                    // the user dropped it, not in its old tile.
                    error = MenuText.restoreFailureMessage(
                        [appName(id, context: context) ?? "A window"])
                    dropRefused = true
                }
            }
        }
        var outcome = leave(
            window: id, from: state.slot(of: id),
            reflowing: !dropRefused, context: context)
        outcome.deferredRestoresToFile = crossCanvasRestores
        guard dropRefused else { return outcome }
        return Outcome(
            result: .refused(windowName: appName(id, context: context)),
            forget: outcome.forget, raise: outcome.raise,
            verifyRestores: outcome.verifyRestores,
            deferredRestoresToFile: crossCanvasRestores)
    }

    /// The shared tail of every leave: drop the record, reflow the freed
    /// cells into the mergeable survivor, and make the survivor's growth
    /// undoable. The caller performs any frame write first, and gets the
    /// survivor raise back when a restored window stays behind to put
    /// below the arrangement. An untiled birth leaves no slot and no
    /// restored window, so raising would only bury unrelated floating
    /// windows the user is using in front of the layout.
    private mutating func leave(
        window id: WindowID, from slot: Slot?, reflowing: Bool = true,
        context: Context
    ) -> Outcome {
        forget(id, context: context)
        let reflowResult = reflowing
            ? reflow(slot?.cells ?? [], context: context)
            : ReflowResult()
        pushUndo(snapshot: reflowResult.undoEntries, requester: nil)
        if let message = Self.failureMessage(reflowResult.failures) {
            error = message
        }
        return Outcome(
            forget: [id], raise: slot != nil, verifyGrowth: reflowResult.growth)
    }

    /// Dissolves every window on this canvas in one undo chapter. The
    /// chapter lists each dissolved (slot, pre-tile frame) pair, and undo
    /// re-applies the slot rect on top of the sized frame: the window
    /// visibly returns to the arrangement, not just to its slot-sized
    /// floating frame. Fresh ids are issued for the re-observed windows
    /// (their records were released).
    mutating func untileAll(context: Context) -> Outcome {
        error = nil
        notice = nil
        var outcome = Outcome()
        let chapter = state.occupants
        let noun = chapter.count == 1 ? "1 window" : "\(chapter.count) windows"
        if !chapter.isEmpty {
            beginUndoChapter()
            notice = "Untiled \(noun)." + MenuText.undoRecoveryHint
        }
        // Handles first: the restore clears each record, so resolve every
        // handle while the canvas still knows them.
        var handles: [WindowID: WindowHandle] = [:]
        for id in state.tiledWindows {
            handles[id] = records[id]?.handle
        }
        var failures: [String] = []
        for id in state.tiledWindows {
            let name = appName(id, context: context) ?? "A window"
            let restored = restore(window: id, context: context)
            if !restored.landed {
                failures.append(name)
            }
            if let verification = restored.verification {
                outcome.verifyRestores.append(verification)
            }
        }
        if !failures.isEmpty {
            error = MenuText.restoreFailureMessage(failures)
        }
        // Rebuild the chapter from the frames untile-all just sized:
        // each window now sits at its slot-sized floating frame with no
        // record, so re-observe it there and pair it with its dissolved
        // slot. The undo then retiles the live window back into place.
        // Ids the re-observation kept: the register still names them for
        // their handle (see below), so the coordinator must not forget them.
        var reobserved: Set<WindowID> = []
        if !chapter.isEmpty {
            var snapshot: [EvictedWindow] = []
            for (slot, id) in chapter {
                guard let handle = handles[id],
                      let frame = context.gateway.frame(of: handle)
                else { continue }
                // The register answers from the canvas table, which still
                // holds this action's pre-dissolve records (the canvas under
                // edit is a copy), so it may hand back the id the handle
                // already wears. That id stays registered: forgetting it
                // would leave a record here with no handle mapping.
                let fresh = context.allocateID(handle)
                if fresh == id { reobserved.insert(id) }
                // Re-observed for the undo chapter, not re-tiled: keep any
                // deferred off-Space restore so the swipe back still lands it.
                records[fresh] = WindowRecord(handle: handle, preTileFrame: frame)
                context.commitID(fresh)
                outcome.observe.append(fresh)
                snapshot.append(EvictedWindow(
                    handle: handle, slot: slot, preTileFrame: frame, space: context.space))
            }
            if snapshot.isEmpty {
                // Every frame read failed (the AX-unreadable
                // transient): nothing can be restored, so the
                // placeholder chapter goes. A "Restore 0 Windows"
                // row would offer an undo that can only report
                // failure.
                _ = undoStack.popLast()
                // The sticky notice must not offer a key that no
                // longer has a chapter behind it.
                notice = "Untiled \(noun)."
            } else {
                undoStack[undoStack.count - 1] = (snapshot: snapshot, requester: nil)
                trimUndoStack()
            }
        }
        outcome.forget = chapter.values.filter { !reobserved.contains($0) }
        return outcome
    }

    // MARK: Expand toggle

    /// Expands the window to fill its screen; a second toggle retiles it
    /// to its previous tile (or restores its previous frame when it
    /// wasn't tiled). Layout state is untouched: a tiled window keeps its
    /// slot while expanded, exactly like focusing it.
    ///
    /// One window per canvas is expanded at a time: once the new window
    /// covers the layout, the window that was covering it returns to its
    /// tile (see `returnOtherExpandedToTile`).
    mutating func expandToggle(window id: WindowID, context: Context) -> Outcome {
        if expanded[id] != nil {
            return collapseExpanded(id, context: context)
        }
        return expand(id, context: context)
    }

    private mutating func expand(_ id: WindowID, context: Context) -> Outcome {
        // No record and no live frame: the window has no sane geometry to
        // return to on collapse, so refuse to guess. A distinct result
        // keeps the receipt from reporting an expansion that never
        // happened (and from blaming an app that did nothing). The
        // sentence belongs on the canvas notice too: the menu renders
        // that, not the one-shot receipt.
        guard let record = records[id] else {
            error = nil
            notice = MenuText.expandNoFrameAnnouncement()
            return Outcome(result: .expandNoFrame)
        }
        let current = context.gateway.frame(of: record.handle) ?? record.preTileFrame
        // No readable frame anywhere: same refusal, for the same reason.
        // A `.zero` frame is the "no frame recorded" sentinel; collapsing
        // back to it would strand the window with no geometry.
        guard current != .zero else {
            error = nil
            notice = MenuText.expandNoFrameAnnouncement()
            return Outcome(result: .expandNoFrame)
        }
        let target = visibleFrame
        error = nil
        notice = nil
        // A fresh toggle supersedes any request already retained for this
        // window.
        deferredRequests[id] = nil
        let result = writeExpandedFrame(id, to: target, context: context)
        switch result {
        case .written, .skippedNoOp:
            // The expansion landed: an edge drag that never reached
            // mouse-up is stale, and its release must not reconcile the
            // splitters from the screen-sized frame.
            context.tracker.clearPendingReassert(id)
            expanded[id] = current
            // One full-size window per canvas: the window that was
            // covering the layout returns to its tile now that this one
            // covers instead. An app that refuses the return gets the
            // screen back: an action that reports a refusal must not have
            // moved another window.
            if let blocked = returnOtherExpandedToTile(besides: id, context: context) {
                let restored = writeExpandedFrame(id, to: current, context: context)
                if restored == .written || restored == .skippedNoOp {
                    expanded[id] = nil
                    context.log("expand win\(id) BLOCKED by \(blocked); rolled back")
                    return Outcome(
                        result: .expandBlocked(windowName: blocked),
                        observe: [id])
                }
                // Both refusals at once: keep the state truthful (this
                // window covers the layout, the old one still covers
                // under it) and leave the refusal notice standing.
                context.log("expand win\(id): coverer and rollback both refused")
                return Outcome(observe: [id])
            }
            // A retained expansion for another window is superseded only
            // once this expansion actually won the canvas: the newest
            // request is the one that lands on the swipe back.
            supersedeOtherPendingExpansions(besides: id)
            context.log("expand win\(id) -> \(target)")
            return Outcome(observe: [id])
        case .deferredOffSpace:
            // The canvas is not visible: retain the expansion so the
            // swipe-back reassert issues it, and narrate the deferral —
            // never an app refusal (the app did nothing wrong). The
            // retained request is the newest, so it supersedes older ones;
            // the coverer is returned only when this one actually lands.
            deferredRequests[id] = .expand(saved: current)
            supersedeOtherPendingExpansions(besides: id)
            return Outcome(result: .deferred, observe: [id])
        case .refused:
            error = Self.refusalMessage(count: 1)
            return Outcome(result: .expandRefused(windowName: appName(id, context: context)))
        }
    }

    /// Returns every other expanded window on this canvas to its tile (or
    /// its saved pre-expand frame): a canvas shows one full-size window at
    /// a time. Returns the app name of the first window whose return its
    /// app refused; that window stays expanded, truthfully covering the
    /// layout, and the caller refuses the new expansion rather than stage
    /// two full-size windows.
    private mutating func returnOtherExpandedToTile(
        besides id: WindowID, context: Context
    ) -> String? {
        var refused: String?
        let others = expanded.keys.sorted().filter { $0 != id }
        for other in others {
            let outcome = collapseExpanded(other, context: context)
            guard case .expandRefused(let name) = outcome.result,
                refused == nil
            else { continue }
            refused = name ?? appName(other, context: context) ?? "A window"
        }
        return refused
    }

    /// Drops retained expansions for other windows on this canvas: the
    /// newest expansion is the one that lands when the Space returns, and
    /// an older request must never land first only to be collapsed.
    private mutating func supersedeOtherPendingExpansions(besides id: WindowID) {
        let pending = deferredRequests.compactMap { key, request -> WindowID? in
            guard case .expand = request, key != id else { return nil }
            return key
        }
        for key in pending { deferredRequests[key] = nil }
    }

    /// Unexpands `id`, recording the refusal on this canvas and returning
    /// it through the outcome. The coordinator announces the refusal for
    /// a pressed toggle; `apply` folds it in at its own precedence
    /// (a tiling request's refusal overwrites it, exactly as before).
    @discardableResult
    mutating func collapseExpanded(_ id: WindowID, context: Context) -> Outcome {
        guard let saved = expanded[id] else { return Outcome() }
        error = nil
        notice = nil
        // A fresh toggle supersedes any request already retained for this
        // window.
        deferredRequests[id] = nil
        var result: FrameWriter.Result?
        let tiled = state.slot(of: id) != nil
        if tiled {
            result = retileExpanded(id, context: context)
        } else if records[id] != nil {
            result = writeExpandedFrame(id, to: saved, context: context)
        }
        guard let result else { return Outcome() }
        switch result {
        case .written, .skippedNoOp:
            expanded[id] = nil
            // A landed collapse supersedes a stale edge drag exactly as an
            // expansion does.
            context.tracker.clearPendingReassert(id)
            if !tiled {
                context.log("collapse win\(id) -> saved \(saved)")
            }
            return Outcome()
        case .deferredOffSpace:
            // The canvas is not visible: retain the collapse so the
            // swipe-back reassert issues it. A tiled collapse re-tiles
            // into its committed slot; an untiled one returns to the
            // saved frame. The retained request owns the saved frame, so
            // the expansion is over in state now.
            expanded[id] = nil
            if state.slot(of: id) != nil {
                deferredRequests[id] = .slot
            } else {
                deferredRequests[id] = .collapse(frame: saved)
            }
            return Outcome(result: .deferred)
        case .refused:
            // The window still covers the screen: keep it expanded with
            // its saved frame, or the next press would read it as an
            // ordinary tile and have nowhere to return it.
            error = Self.refusalMessage(count: 1)
            return Outcome(result: .expandRefused(windowName: appName(id, context: context)))
        }
    }

    /// Re-applies an expanded window's slot rect after collapse; the
    /// write result comes back for the caller to fold. Nil when the
    /// window's record or slot is already gone: nothing was written.
    /// Uses the canvas's own grid directly, not plan execution: the
    /// window never left its slot, so there is nothing to restore or
    /// evict.
    private func retileExpanded(_ id: WindowID, context: Context) -> FrameWriter.Result? {
        guard records[id] != nil, let slot = state.slot(of: id) else { return nil }
        let target = rect(for: slot)
        let result = writeExpandedFrame(id, to: target, context: context)
        context.log("retile expanded win\(id) -> \(slot.rawValue) target=\(target)")
        return result
    }

    /// One expected frame write via the gateway: the shared shape of the
    /// expand, collapse, and retile writes. Expansion has no rollback
    /// path of its own, so it declares no convergence check. Returns the
    /// shared write policy's result, so expand, collapse, and the
    /// swipe-back reconcile read a deferral and a refusal exactly as
    /// `applyLayout` and the reflow push do.
    private func writeExpandedFrame(
        _ id: WindowID, to target: CGRect, context: Context
    ) -> FrameWriter.Result {
        writeExpandedFrameReporting(id, to: target, context: context).result
    }

    /// `writeExpandedFrame`, plus the frame the app showed after the
    /// write. The deferred-request pass reads it back to narrate a silent
    /// ignore at the swipe back.
    private func writeExpandedFrameReporting(
        _ id: WindowID, to target: CGRect, context: Context
    ) -> (result: FrameWriter.Result, applied: CGRect?) {
        // Every caller holds the record. A missing one is not a deferral
        // (there is no canvas to wait for), so refuse rather than claim an
        // intent that stands; `.refused` rolls back instead of parking a
        // request that would reconcile forever.
        guard let record = records[id] else { return (.refused, nil) }
        // The shared write policy: the off-Space guard defers a hidden
        // canvas (the caller retains the toggle for the swipe-back
        // reassert), and a no-op target counts as success without a write.
        let report = context.frameWriter.writeReportingApplied(
            id, handle: record.handle, to: target, bounds: visibleFrame,
            on: context.space, check: .none)
        return (report.result, report.applied)
    }

    // MARK: App self-resize

    /// Re-holds one tiled window on its slot rect after its app changed the
    /// window's frame on its own: Terminal drops a line when a tab bar goes
    /// away, a content-driven resize shrinks a window, a zoom the app
    /// performs moves it. The slot still owns the frame, but nobody dragged
    /// an edge — so only that window is written. No splitter is reconciled
    /// from the app's geometry and no neighbour is re-derived, which is what
    /// keeps an app's own rounding from creeping the grid; and no
    /// convergence check either, because nothing was placed: a silent ignore
    /// leaves the window where it stands instead of rolling a placement
    /// back. An expanded window covers the canvas rather than holding a
    /// tile, and an untiled one owns its own frame: both are left alone.
    @discardableResult
    mutating func holdOccupant(_ id: WindowID, context: Context) -> Outcome {
        guard records[id] != nil else { return Outcome() }
        if expanded[id] != nil {
            // An expanded window is re-filled to the canvas's visible
            // frame. An app that sizes itself while covering the screen
            // must not leave a gap around the presentation.
            let pass = writeRects(
                [id: visibleFrame], check: .none, context: context)
            if let message = Self.failureMessage(pass.failures) {
                error = message
            }
            context.log("hold expanded win\(id) -> \(visibleFrame)")
            return Outcome()
        }
        guard let slot = state.slot(of: id) else { return Outcome() }
        let target = rect(for: slot)
        let pass = writeRects([id: target], check: .none, context: context)
        if let message = Self.failureMessage(pass.failures) {
            error = message
        }
        context.log("hold win\(id) slot=\(slot.rawValue) target=\(target)")
        return Outcome()
    }

    // MARK: Splitter reset / restore

    /// Snaps all splitters back to defaults and re-tiles everyone. The
    /// displaced fractions are kept as a one-step restore (same pattern
    /// as the shortcuts reset backup), so the app's "destruction is
    /// always reversible" ethic holds for drag positions too.
    mutating func resetSplitters(context: Context) -> Outcome {
        splitterBackup = grid
        grid = GridLayout()
        error = nil
        notice = nil
        return reassert(.grid, context: context)
    }

    /// Restores the splitter fractions parked by the last reset. Nil
    /// backup (fresh install, or already restored once) is a no-op, and
    /// the coordinator answers false.
    @discardableResult
    mutating func restoreSplitters(context: Context) -> Outcome {
        guard let backup = splitterBackup else { return Outcome() }
        grid = backup
        splitterBackup = nil
        error = nil
        notice = MenuText.splittersRestoredAnnouncement()
        return reassert(.grid, context: context)
    }

    /// The number of tiled windows on this canvas: the scope the
    /// focused-canvas menu rows act on.
    var tiledCount: Int { state.occupants.count }

    /// Whether a splitter backup is parked: drives the menu row title
    /// ("Reset Splitters" vs "Restore Previous Splitters").
    var hasSplitterBackup: Bool { splitterBackup != nil }

    /// Count for the undo menu title: the freshest chapter's displaced
    /// windows, or 0 when no chapter is parked. Named for the undo model,
    /// not eviction: a swap chapter displaces without untiling anyone.
    var displacedCount: Int { undoStack.last?.snapshot.count ?? 0 }

    /// Whether the last chapter has anything to restore. Menu visibility
    /// and the row's count are one fact, so an empty placeholder chapter
    /// can never show a "Restore 0 Displaced Windows" row.
    var canUndoDisplacement: Bool { displacedCount > 0 }

    // MARK: Reassert

    /// The trigger for one reassert. A small sum type, not a request
    /// object: `.resize` is an edge drag's reassert (the app's achieved
    /// frame is authoritative), `.grid` is every path that already knows
    /// its splitters are right (display change, swipe back, splitter
    /// reset, title-bar snapback). No scope set and no convergence knob:
    /// the coordinator's mouse-up wires `.resize`, and a
    /// future overlay-handle gesture would add its own case, not a
    /// speculative one now.
    enum ReassertSource: Equatable {
        /// An edge resize settled: reconcile the dragged window's
        /// splitters back to the edge the app actually achieved, then map
        /// every rect under the reconciled grid. A nil achieved frame is
        /// the unreadable transient: keep the splitters as stored and
        /// still map every rect, so neighbours never go stale.
        case resize(dragged: WindowID, achieved: CGRect?)
        /// The splitters are already right: map every rect as they stand.
        case grid
    }

    /// A reassert's pure result: the reconciled splitters plus every
    /// in-scope occupant's target rect. No gateway, clock, or scheduler
    /// touched it; the effectful wrapper stores and writes it.
    struct ReassertPlan: Equatable {
        var grid: GridLayout
        var rects: [WindowID: CGRect]
    }

    /// The pure half of a reassert: reconcile the splitters for a resize
    /// (leave them alone otherwise), then derive every tiled,
    /// non-expanded occupant's rect under this canvas's one visible
    /// frame. The dragged window's achieved edge is reconciled into the
    /// splitters BEFORE any rect is mapped, so neighbours keep their half
    /// gap from the window itself rather than from a splitter the app
    /// could not reach.
    func reassertPlan(_ source: ReassertSource) -> ReassertPlan {
        let reconciled = reconciledGrid(source)
        var rects: [WindowID: CGRect] = [:]
        for (slot, occupant) in state.occupants where expanded[occupant] == nil {
            rects[occupant] = reconciled.rect(for: slot, in: visibleFrame, gap: windowGap)
        }
        return ReassertPlan(grid: reconciled, rects: rects)
    }

    /// The slots the splitter symmetry reads: occupied by windows on the
    /// grid. An expanded window covers the layout but keeps its slot, so
    /// it is not one of them; the live drag loop's `trackedOccupants`
    /// applies the same exclusion. One definition, so the reassert's two
    /// occupant reads cannot drift from the live loop about which hidden
    /// splitter follows an edge.
    private var unexpandedOccupiedSlots: Set<Slot> {
        Set(state.occupants.filter { expanded[$0.value] == nil }.keys)
    }

    /// The grid a reassert maps against. `.grid` leaves the splitters
    /// alone; `.resize` moves each of the dragged window's movable edges
    /// back to the achieved frame's edge, so the splitter sits where the
    /// window actually landed. An expanded dragged window is excluded:
    /// its achieved frame covers the screen by definition, and a stale
    /// edge drag that survived an Expand must never reconcile the
    /// splitters (or the neighbours) from that frame. The two-thirds
    /// hidden-splitter rule is the grid's own, shared with the live drag
    /// loop.
    private func reconciledGrid(_ source: ReassertSource) -> GridLayout {
        guard case .resize(let dragged, let achieved) = source,
            let achieved,
            expanded[dragged] == nil,
            let slot = state.slot(of: dragged)
        else { return grid }
        let occupied = unexpandedOccupiedSlots
        var reconciled = grid
        for edge in TileEdge.allCases {
            reconciled.update(
                edge: edge, of: slot, toPosition: edge.position(in: achieved),
                in: visibleFrame, occupants: occupied, gap: windowGap)
        }
        return reconciled
    }

    /// The effectful half: store the reconciled splitters, write every
    /// rect through the one write policy (which seeds the drag loop's
    /// diff baseline for any write it cannot arm an echo for), then
    /// reconcile each *written* occupant's achieved edge back onto the
    /// splitter it rides. A
    /// degenerate visible frame has no rects to derive, so nothing is
    /// stored or written.
    @discardableResult
    mutating func reassert(_ source: ReassertSource, context: Context) -> Outcome {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else {
            context.log("reassert skipped: degenerate visibleFrame \(visibleFrame)")
            return Outcome()
        }
        // A deferred pre-tile restore lands here, on the swipe back that
        // reasserts this canvas: the deferred window was never written
        // blind, and its frame is restored now that the canvas is visible.
        // A deferred placement or expand/collapse lands here too: its
        // intent was retained, and re-issuing it now that the canvas is
        // visible is what makes the swipe back honour the request. Both
        // passes return their refusals: composing one sentence keeps a
        // named restore failure from being replaced by a request count in
        // the same reassert.
        var failures = reconcileDeferredRestores(context: context)
        failures += reconcileDeferredRequests(context: context)
        var plan = reassertPlan(source)
        grid = plan.grid
        // An expanded window covers the canvas, so it is not on the grid and
        // `reassertPlan` leaves it out — but its one job is to fill *this*
        // canvas's screen, and a reassert is exactly when that screen's
        // geometry is (re)established: a display change, a swipe back, or a
        // splitter reset re-derives every tiled occupant under the one
        // visible frame, and the expanded window must follow it too or it
        // keeps a frame sized for a screen that no longer exists. It stays
        // expanded (the plan's exclusion is untouched); only its target is
        // re-derived.
        for id in expanded.keys.sorted() where records[id] != nil {
            if writeExpandedFrame(id, to: visibleFrame, context: context) == .refused {
                failures.append(
                    Failure(
                        window: id,
                        windowName: appName(id, context: context) ?? "A window",
                        kind: .move, frame: visibleFrame))
            }
        }
        var pass = writeRects(plan.rects, check: .none, context: context)
        failures += pass.failures
        // A neighbour whose app rounds or insets the frame it is written
        // falls short of its target and widens the gap on that side. Read
        // every written occupant's achieved frame back; a diverged splitter
        // edge moves its splitter to the achieved position, then the
        // layout is re-planned and re-written. Bounded: the reported
        // row-rounding case converges in one extra pass, and the cap
        // stops two neighbours that each pull the shared splitter their
        // way from oscillating forever. Only written occupants are read
        // back: a skipped no-op write has no new achieved frame.
        for _ in 0..<Self.maxAchievedEdgePasses {
            guard reconcileAchievedEdges(pass.written, context: context) else { break }
            plan = reassertPlan(.grid)
            pass = writeRects(plan.rects, check: .none, context: context)
            failures += pass.failures
        }
        // Refusals land on the canvas whose windows refused, not on
        // whatever happens to be focused when the menu is next read.
        if let message = Self.failureMessage(failures) {
            error = message
        }
        return Outcome()
    }

    /// How many achieved-edge corrective passes one reassert may run.
    /// The reported row-rounding case converges in one extra pass (the
    /// neighbour pulls the splitter to its achieved edge, and the second
    /// readback finds the geometry already flush); the small cap stops
    /// two neighbours that each pull the shared splitter their way from
    /// oscillating forever.
    private static let maxAchievedEdgePasses = 2

    /// Reconciles every written occupant's achieved edge back onto the
    /// splitter that edge rides, returning whether any splitter moved.
    /// An app that rounds or insets a programmatically-written frame can
    /// leave a neighbour short of its target and widen the tile gap on
    /// that side; the achieved edge is authoritative, exactly as the
    /// dragged window's is, so the splitter follows it and the gap is even
    /// again. An edge on a screen edge has no boundary (fixed) and is left
    /// alone: the residual an app cannot remove lands there, never between
    /// tiles.
    /// A window whose app *floor* refused the requested shrink grew past
    /// its target instead of falling short; it keeps its floor where it
    /// stands and the splitter stays where the drag put it, so the two
    /// windows overlap rather than the drag being pulled back by a size
    /// the neighbour cannot give up. The readback is the one effect the
    /// pure plan cannot perform, so it lives here, in the effectful half.
    private mutating func reconcileAchievedEdges(
        _ written: [(id: WindowID, target: CGRect, applied: CGRect?)], context: Context
    ) -> Bool {
        var reconciled = grid
        let occupied = unexpandedOccupiedSlots
        var changed = false
        for entry in written {
            // The applied frame rides with the write. A policy read that
            // failed is a can't-judge for this window: re-reading would
            // pay the same timeout again for the same silence.
            guard let slot = state.slot(of: entry.id),
                records[entry.id] != nil,
                let achieved = entry.applied
            else { continue }
            // The clamp signature is a size the app grew past the target
            // on that axis: only a floor refuses a shrink. A window that
            // landed smaller fell short (rounded or inset) and its edge
            // still owns the splitter.
            let floorClampedWidth =
                achieved.width - entry.target.width > DragTracker.noOpWriteTolerance
            let floorClampedHeight =
                achieved.height - entry.target.height > DragTracker.noOpWriteTolerance
            for edge in TileEdge.allCases {
                let floorClamped =
                    edge == .left || edge == .right ? floorClampedWidth : floorClampedHeight
                guard !floorClamped else { continue }
                let target = edge.position(in: entry.target)
                let landed = edge.position(in: achieved)
                guard abs(landed - target) > DragTracker.noOpWriteTolerance
                else { continue }
                if reconciled.update(
                    edge: edge, of: slot, toPosition: landed,
                    in: visibleFrame, occupants: occupied, gap: windowGap)
                {
                    changed = true
                }
            }
        }
        grid = reconciled
        return changed
    }

}
