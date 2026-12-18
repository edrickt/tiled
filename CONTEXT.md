# Tiled

A native macOS window manager: tile windows into quarters or sixths with global hotkeys or the menu bar, with live drag-resize of shared edges.

## Language

**Slot**:
A named tile a window can occupy (Top Left, Left Third, …), defined by its set of cells.
_Avoid_: tile, zone, region

**Layout**:
One of two mutually exclusive geometries per tiling space: quarters (2×2 plus halves) or sixths (3×2 grid plus thirds and two-thirds). Each display's each Space runs its own, stored on the canvas and kept when the board empties. Fresh canvases start in the default layout: Quarters unless the Features setting chooses Sixths. The default applies to canvases established after the change and to the next launch; an existing canvas keeps its stored layout. `⌥⇧\` switches it explicitly: every tiled window on that canvas is restored to its quarter-sized floating frame hung from the pre-tile top edge, and one undo returns the windows and the previous layout. A slot request never switches; a key with no slot in the active layout is inert and names the layout that owns the position. Two layouts never coexist on one canvas.
_Avoid_: mode, grid

**Slot key**:
One of the eleven physical ⌥⇧ keys (U I O M , . J K L H ;) that selects the matching position in the canvas's active layout. The same key means Top Left in both layouts; the mapping from key to slot lives in `SlotGeometry.key`, and `SlotKey.slot(in:)` resolves it. A key with no slot in the active layout is inert. Its persisted identity is the sixths slot's raw value; the six retired quarter names are deleted at launch.
_Avoid_: slot shortcut, layout shortcut, quarter key, sixths key (the key is shared)
_Code_: `SlotKey`, `SlotGeometry.key`

**Space**:
A macOS Mission Control desktop, identified by its window-server id. A window belongs to one Space on one display; Spaces exist independently per display when "Displays have separate Spaces" is on.
_Avoid_: desktop, workspace, virtual desktop

**Tiling space (canvas)**:
One display's one Mission Control Space: its occupancy, layout, splitters, undo chapters, and notices. The display half of its identity is the display's persistent CoreGraphics UUID, not its transient display number: a display that returns from sleep/wake, a dock change, or a replug under a new number keeps its canvas, and a number the OS reuses for another display never inherits it. Tiling acts on the requesting window's canvas; menus aggregate the visible canvases (the manage list groups per display), while the undo, untile-all, and splitter rows and their counts follow the focused canvas. A canvas whose Space id the OS withholds falls back to per-display state: while the display's active Space is unknown that fallback is the visible canvas, and once the display names a Space it stays listed in the menu but defers writes like a hidden canvas.
_Avoid_: monitor space (prose for the display dimension only), screen (AppKit type), desktop
_Code_: `TilingSpace` (one canvas's occupancy, records, splitters, expansion, visible frame, placement pipeline, and undo chapters), `TilingSpaceKey` (display + Space identity), `ScreenID` (persistent display UUID identity; the display number orders and names it); `TilingController` restores chapters across canvases.

**Canvas directory**:
The one owner of display plus Space identity: the canvas table, stale marks, the last focused canvas, the last display the cursor was seen on, visibility, the withheld-Space fallback, and the single visible-canvas enumeration. A display action resolves the identified canvas when it holds anything, else that display's withheld canvas; the manage list enumerates both so a withheld canvas's windows stay reachable. The status glyph's canvas resolves from the cursor's display; the Switch Layout hotkey acts on the cursor's display too; every other menu row and action resolves from the focused one.
_Avoid_: monitor table, space registry
_Code_: `CanvasDirectory`

**Window register**:
The controller's identity and lifetime bookkeeping for window handles: which id a handle wears, the id allocator, the death-confirmation clock, and any pending convergence check. Ownership stays derived from the canvas records; the register reads through them and keeps no id-to-canvas map.
_Avoid_: handle table, ownership map (the canvas records own canvases)
_Code_: `WindowRegister`

**Receipt**:
The user-visible truth of one app action: whether it performed, the canvas that owns the outcome, the menu's sticky notice, and exactly one spoken sentence. The controller builds it at the action's commit point; the delegate only presents it.
_Avoid_: result, feedback, notification (one channel, not the whole truth)
_Code_: `ActionReceipt`

**Cell**:
An atomic unit of the shared 4×2 refinement both layouts are built from; overlap is cell-set intersection.
_Avoid_: sub-tile, block

**Splitter**:
A movable divider between tiles whose fraction the drag-resize loop updates, while shared-edge resizing is enabled; screen edges are fixed, not splitters. Off commits no fraction and the mouse-up reassert puts every tile back under the stored splits, while Reset Splitters still works. Dragging an edge that sits on a screen edge moves no splitter, yet the mouse-up still reasserts: the screen edge snaps back to the visible frame — free mid-drag, snapped back on release, one window gap inside that frame when a gap is set.
_Avoid_: divider, separator, boundary (the code name is GridBoundary)

**Visible frame**:
The one display geometry a canvas tiles against: the visible frame of the display that canvas lives on, menu bar and Dock excluded. The canvas owns it, resolved once when the canvas is established and refreshed on a display change, a swipe back, and a splitter reset; an absent display's canvas keeps the frame it had until the display returns. Every rect on the canvas derives from this one frame, so two occupants can never disagree about where their shared edge is.
_Avoid_: screen bounds, monitor frame, working area (one step of the screen-resolution chain, not the canvas's stored geometry)
_Code_: `TilingSpace.visibleFrame` (replaces the per-window `Context.boundsOf`)

**Window gap**:
The empty space a canvas keeps around its tiles, in points, set in Settings → Features → Window gap (0–24; 0 is the default and leaves the tiles flush). Every slot rect keeps the same strip on every side of the tile: half the gap towards a splitter it shares with a neighbour, so two neighbours sit one whole gap apart, and the whole gap towards the visible frame, so a tile beside the screen is exactly as far from it as it is from its neighbour. The gap is drawn *around* the splitters and never moves one: a stored fraction still names the same line, and a splitter-riding window's edge sits exactly half a gap inside it — an offset the live drag commit and the reassert's achieved-edge reconcile undo before they read a splitter, so a gapped drag cannot creep the grid. A screen edge has no splitter to invert, so it keeps the wider inset. The gap is canvas geometry like the visible frame, so changing it re-derives every canvas at once and a hidden canvas takes it on the swipe back. An expanded window covers the visible frame with no gap, and an untiled window keeps its ungapped quarter-sized floating frame.
_Avoid_: margin, padding, spacing, border (the gap is one setting drawn per side, not a second one)
_Code_: `TilingSpace.windowGap` (stamped at the canvas funnel from `FeaturePolicy.windowGap`), `GridLayout.rect(for:in:gap:)`, `GridLayout.update(edge:of:toPosition:in:occupants:gap:)`

**Reassert**:
Putting the screen back on the grid after a drag: the canvas reconciles any app-clamped edge back to the dragged window's achieved frame, re-derives every non-expanded tiled occupant's rect under its one visible frame, re-fills every expanded window to that same frame (an expanded window covers the screen, so it follows a changed visible frame but never moves into its slot), and writes them — the dragged window included, unlike a resize mid-drag. One reassert covers an edge drag's mouse-up, a title-bar snapback, a display change, a swipe back, and a splitter reset. Expanding supersedes a pending edge drag, and an expanded dragged window's screen-sized frame never reconciles a splitter.
_Avoid_: settle (the placement pipeline's own step), reflow (reflow merges freed cells into a survivor; reassert changes no slot), refresh
_Code_: `TilingSpace.reassert(_:context:)`, over the pure core `TilingSpace.reassertPlan(_:)`

**Achieved frame**:
Where an app actually left the window, which an app's minimum-size floor can hold short of the splitter the cursor moved. The reassert trusts the achieved frame over the splitter, so the splitter follows the window itself and never one it could not reach; with a window gap set, the neighbour keeps its half gap from the window. A frame that lands *smaller* than its target fell short by rounding or an inset, and its achieved edge wins the splitter, so the space between the tiles stays the width the gap names. A frame that lands *larger* than its target is a floor clamp (see Floor clamp): the window keeps its floor and the splitter keeps the position the drag gave it.
_Avoid_: actual frame, clamped frame (a clamp is one cause), intent (the drag loop's pushed target, which is where we aimed, not where the app landed)
_Code_: the dragged window's live frame, read at reassert

**Floor clamp**:
A written frame an app answered larger than its target because the size it was given was below its own minimum: the app keeps the target's origin and grows away from it, so a floor-clamped frame can escape the visible frame, and the write policy repins it to hold the screen edge it already hugged. The window keeps its floor exactly where it stands — its minimum size and the screen edge it held — and the reassert moves no splitter for it: the expanding window keeps the edge the drag reached and covers over the floor-width neighbour, the two overlapping instead of the drag being pulled back by a size the neighbour cannot give up. A later grid reassert re-clamps the neighbour in place, so the overlap is the stable answer, not a transient; dragging the splitter back past the neighbour's achieved edge makes the two flush again.
_Avoid_: minimum-size clamp (the write policy's repin step, one part of this), clamped frame (unqualified: a rounding shortfall is not a floor), pinned window (the frame is pinned, not the window)
_Code_: `FrameWriter.repinnedInsideBounds` (the repin); the grown-axis test in `TilingSpace.reconcileAchievedEdges` (no splitter moves)

**Self-resize**:
An app changing its own tiled window's frame with no hand on it: Terminal
dropping the tab bar and a line with it when one of two tabs closes, a player
sizing itself, an app growing or shrinking a window to its content. The slot
still owns the frame, so the canvas re-holds the window on its slot rect once
the app's frames go quiet — one occupant's write, never a reassert: nobody
dragged an edge, so no splitter is reconciled from the app's frame and no
neighbour is re-derived, and an app's own geometry can never narrow a tile. An
element replacement does not lose the resize: a tab bar appearing grows the
window in the same gesture that Terminal replaces its window element, and the
new element inherits the handle by the window-server id (or, when Terminal
swaps the visible tab window itself and the id changes with it, by the
tab-bar shape: the same screen top-left and a tab-bar-sized height change)
and reports its first frame once, which is what lets the growth reach this
repair. When the tab bar is already showing, another tab swap keeps the same
frame but changes the window-server id; the shared `AXTabGroup` token carries
the handle onto the new visible tab window. Closing a selected tab destroys
that tab window while a sibling tab window becomes visible: the surviving
sibling inherits the handle the same way (by tab group token, or by tab-bar
shape when only one tab remains), reports its frame, and the self-resize
repair re-holds the slot if the tab bar went away.
The app's answer to that write is its floor: a window whose app rounds to a
character grid or holds a minimum size keeps the size it can reach and is not
written to on every frame it emits, so a self-resize cannot become a write loop.
An expanded window keeps covering the screen, an untiled window owns its own
frame, and a fullscreen presentation is left alone until it ends. A
self-resize is what a handless *move* already got: that one snaps back through
the drag loop's short-drag rule.
_Avoid_: app resize (every tiling action resizes an app's window), auto-resize,
drift, snap-back (the snapback is a drag's, under its own splitters)
_Code_: `DragTracker.scheduleSelfResizeRepair` (the debounce and the accepted
answer), `DragTracker.DragDecision.selfResize` (the decision),
`TilingSpace.holdOccupant` (the one occupant's write)

**Eviction**:
Untiling a window to make room, restoring it to its quarter-sized floating frame hung from its pre-tile top edge; what `plan` returns when another window overlaps the requested slot.
_Avoid_: displacement (the undo chapter, not the eviction), removal

**Swap**:
A tiled requester trading tiles with the single window blocking its target: the blocker lands in the tile the requester vacated, nobody is untiled. The vacated tile must be disjoint from the target, or the request falls back to eviction. A blocker whose leftover (its slot minus the target) is exactly one whole free slot never swaps — it steps aside instead (see Re-house), keeping its own strip. A swap moves no keyboard focus: the requester keeps it in the tile it moved to, because that is the window the user was looking at, and attention never follows a tile. No placement moves focus — an eviction, a re-house, and a mirror leave it alone too.
_Avoid_: exchange, trade, tile swap (in prose; the code name is `swap`)

**Reflow**:
Absorbing freed cells, when the Features setting leaves reflow on: when a tiled window leaves the layout (eviction, untile, drag-out, close) or moves, its freed cells merge with exactly one adjacent survivor into a whole slot, and that survivor grows into it — the preferred side wins when both flanks could grow (Rightmost by default, Leftmost when Features chooses it). Off leaves the freed cells empty and changes no eviction, step-aside, swap, or mirror rule. A hole no survivor merges into exactly stays empty; the requester and expanded windows never grow. One undo chapter covers the event and its reflow together.
_Avoid_: growth, backfill, gap-filling (the code name is `reflow`)

**Re-house**:
Keeping an evictee tiled instead of untangling it. Two rules, step-aside checked first, both exact-or-nil: when the evictee's slot overlaps the requested slot and its leftover — its slot minus the request — is exactly one whole unoccupied slot, the blocker steps aside into that leftover (the left third requested at its top sixth steps down into the bottom-left sixth, the left half into the bottom-left quad, a two-thirds into the third its request leaves clean; the one overlap that is not a containment — a left two-thirds blocking a right two-thirds request — steps aside into the left third); otherwise, when the cells left free after the request form exactly one whole slot, the evicted window re-tiles into that slot (with the bottom-left sixth occupied, the middle third making room for the right two-thirds moves into the free top-left sixth). A region or leftover that is not exactly one slot falls back to untile-and-restore, and expanded windows never re-house — they untangle (see Expand). A group of two or more windows in the way re-houses as a mirror (see Mirror), or not at all. The step-aside covers tiled requesters too: it wins over a swap, because the blocker keeps its own strip instead of teleporting to the requester's vacated tile, whose cells then reflow to a neighbor or to the re-housed blocker itself. Undo puts the whole chapter back: each moved window returns to the slot it was evicted from, which for a step-aside is its original full slot, and a tiled requester returns to the slot it vacated.
_Avoid_: relocation, re-assignment, re-seat, displacement (the undo chapter, not the move)

**Mirror**:
The group re-house: each window in the way of a request reflects into its own
slot in the same layout, column `c` ↔ `3 − c` with the row unchanged, so the
left half's two right quads take the two left quads and a right third's two
corner sixths take the left third. Applies with two or more windows in the
way, whether or not the requester held the other side, and never with one
(the swap and re-house rules own that case). Exact-or-nil per group: one
missing home — the middle third and the middle sixths mirror onto
themselves, which always overlaps the target — evicts every window in the
way. There is no vertical mirror: every slot tall enough to hold two stacked
windows is a full-height column.
_Avoid_: flip, mirror swap (nobody trades tiles; a swap is one blocker taking
the requester's vacated slot), mirroring (the noun is the mirror)
_Code_: `Slot.mirror`, `TilingState.mirroredHomes`

**Displacement (undo chapter)**:
The undo model's whole destructive event: the windows it evicted, moved (a re-house or swap), or grew by reflow, plus a requester that left its slot when the event displaced another window. A requester that moves to a free tile with no displacement leaves no chapter. A swap displaces without untiling anyone, so the chapter and its undo copy say "displaced", never "evicted". A chapter stores no layout: undo derives the restored layout from the chapter's slots, so a switch chapter puts back the previous layout with its windows.
_Avoid_: switch (undo covers swaps and evictions too), eviction (one cause and one kind of chapter entry)
_Code_: `TilingSpace.UndoChapter`, `TilingSpace.displacedCount`

**Expand**:
Covering the layout: the ⌥⇧⏎ toggle resizes one window to fill its screen without releasing its slot; a second press retiles it into that slot, or restores its pre-expand frame when it had none. A double-click on a title bar is the same toggle for the window under the pointer, and Tiled consumes the click so the app's own title-bar double-click action never runs — while the Features title-bar switch is on. Off installs no tap, consumes no click, and hands the gesture back to the app and macOS; the Expand to Fill Screen shortcut is unaffected. A click on content is never a title-bar gesture. The gesture needs the hit test and the geometry to agree: the point must land in the window's title-bar strip, and the whole strip answers it — background, tabs, toolbar, title text — whatever role the hit test names (tabbed windows answer a different role for the same strip point across runs); below the strip is content, whatever the role. An app whose accessibility tree is built on demand answers the window role for any point in the window until the tree warms up, and a window-role answer below the strip is that fallback, not a title bar. Only a crisp double-click counts: the completing click must land within two tenths of a second of the click that opened it, so two deliberate single clicks never expand by accident. A canvas shows one expanded window at a time: expanding a second fills the screen and returns the coverer to its tile, and a coverer whose app refuses that return rolls the new expansion back and refuses it. An expanded window never grows (see Reflow) and never re-houses or steps aside (see Re-house); on eviction it untangles.
_Avoid_: maximize, zoom, fullscreen

**Drag-out**:
Untiling by dragging, while the Features drag-out switch is on: a title-bar drag past the untile distance releases the slot and leaves the window where dropped: the drop is the placement, never a pre-tile restore. Off snaps every title-bar drag back into its slot; the Evict hotkey is a separate action and still untiles. The drop decides the drag (a move-silence debounce is the fallback when the mouse-up is missed). A shorter drag snaps back into the tile. A single far tick is a hand drag only when a recent hand press landed on that window and mouse movement kept it live; an unrelated press elsewhere cannot turn a programmatic move into a drag-out. A fast hand drag's whole movement can coalesce into one frame tick that Accessibility delivers just after the release; the release just made is that tick's hand press, so the tick still counts as the drop. A hand drag still short of the distance at the release waits a short beat for the final frame its fast finish left in flight, so a slow start and a fast finish untiles where dropped instead of reading the stale start. The release that ends an edge drag is that gesture's, never a drag-out's.
_Avoid_: drag-to-untile, fling

**Requester**:
The window asking to be tiled in the current `handle` call; never evicts itself.
A Chromium/CEF host can leave AX with no focused application to name (it
exposes no focused UI element), so a requester AX cannot name is resolved
from the workspace's frontmost app; that fallback never overrides an answer
AX gave.
_Avoid_: focused window (focus is how it's usually found, not what it is)
_Code_: `LiveWindowGateway.focusSource`

**Window handle**:
The controller's opaque reference to a managed window, issued by the window gateway.
_Avoid_: window id (that's the pure-state key), element

**Parked combo**:
A hotkey binding the Shortcuts tab holds so a later action can restore it. Disable all parks the eleven slot keys' current combos and Enable all restores them; app actions disable one at a time. Reset Shortcuts parks one whole pre-reset snapshot instead, and Restore Previous Shortcuts applies it as one state, keeping a clash-skipped entry for a retry. The two namespaces never share a key.
_Avoid_: saved shortcut, stored combo
_Code_: `ShortcutPark` (both namespaces and the footer's two-state answer), `BulkRestorePlan`, `SnapshotRestorePlan`

**Feature settings**:
The Features tab's settings over Tiled's optional behaviors: the title-bar double-click expand gesture, reflow and its preferred side (Rightmost or Leftmost), drag-out untile, shared-edge resizing, the default layout for new canvases, and the window gap. Every one is global and persists in UserDefaults. The window gap is the one immediate choice: it re-derives the tiles already on screen, because every rect derives from it. The switches take effect on the next action without a restart. The default layout is the one delayed choice: it seeds canvases established after the change and the next launch, never rewriting a canvas already on screen. The switches never disable the matching hotkey (Expand, Evict, Reset Splitters); they only change the gesture or the canvas's starting layout, and the gap changes no splitter.
_Avoid_: preferences, options (the tab is Features; the stored values are feature settings)
_Code_: `AppSettings`, `FeaturePolicy`, `SettingsFeaturesTab`

**Plan execution**:
Committing a decided plan (tile or swap): snapshot, restore, place, rollback, and notice logic. Owned by the tiling space's placement pipeline; the controller keeps focus, pruning, and dispatch. The layout switch is a separate canvas action, not a `TilePlan` branch.
_Code_: `TilingSpace.execute(decision:)`
_Avoid_: placement (which is only the place step), commit

**Expected write**:
One frame the canvas intends to put on a window, taken through the one shared write policy: expected (written), already correct (a no-op skip), refused by the app, or deferred off-Space.
_Avoid_: push, setFrame (the gateway call, one policy outcome), placement (a whole plan)

**Deferral (deferred off-Space write)**:
A write the policy skipped because the window's canvas is on a Mission Control Space the user cannot see; writing blind could pull the window onto the visible Space. A deferral is **never a failure anywhere**: the write's intent stands — a committed slot, a pre-tile restore, an expansion, or a collapse — and reconciles when the Space becomes visible (swipe back), exactly as a deferred reflow does — unless a newer slot request, undo re-place, or expand claims the same window first: retiling or expanding it discards its pre-tile restore on every canvas, so the canvas it left can never write the old frame over the new slot or expanded frame. A deferral is narrated as a deferral ("That Space isn't visible yet"), never as an app refusal. Only a genuine refusal rolls a placement back.
_Code_: `FrameWriter.Result.stands` (the one read every push path shares); `MenuText.deferredOffSpaceAnnouncement()`
_Avoid_: refused, ignored write, hidden-canvas failure, rollback

**Birth**:
A window the OS has just created. Tiled adopts it as an untiled managed window at the frame its app opened it at: it never resizes a birth and never auto-tiles it, so the size and position the app chose are what the user sees. The creation notification names the newborn window itself, and its frame is read once on delivery and handed over with the birth, so the record needs no second look at the window. The gateway still adopts a churned identity (a Terminal tab switch replaces its window element) instead of birthing it, and an unreadable or dead-on-arrival delivery claims nothing. A churn is resolved by the window server's id first, so a fresh element that found the window under a new frame still keeps the tile; when Terminal swaps the visible tab window and the id changes with it, the shared `AXTabGroup` token identifies a same-frame swap and the tab-bar shape (the same screen top-left and a tab-bar-sized height change) identifies one that adds or drops the tab bar. Opening another tab while the tab bar is already showing is therefore adoption, never a second birth. The adoption reports one frame read so the resize reaches the self-resize repair.
_Avoid_: auto-tile, new-window tiling, new-window resizing, quarter-sized birth
_Code_: `TilingController.handleWindowCreated(_:at:)`, `LiveWindowGateway.BirthRoute`

**Close confirmation**:
How Tiled decides a tiled window is gone and its slot may be released. Accessibility supplies a verdict, never a guess: `.dead` only when the owning app answers a complete window list with no matching window, its app element is stale, or its process is gone. On top of that, the window server's own window list is the one oracle a display teardown cannot fake — a teardown relocates and rescales a live window's Accessibility element, but only a close removes the window from the server's list. So a window the window server no longer lists frees its slot at once: on the destroy report, or on the prune sweep's first dead reading. The destroy report is not taken as a close while a Terminal tab group survives in a sibling tab window: the surviving window inherits the handle and reports its frame, so closing a selected tab keeps its tile and only closing the last tab reaches the death check. A dead reading the window server cannot corroborate (it still lists the window, or the app never named the window's server id) waits out a confirmation window of at least `deathConfirmation` on the awake clock, so a lid close or display teardown cannot untangle the board, and a sleeping machine is not awake time. The corroborated branches are why closing a window reflows its neighbours immediately.
_Avoid_: close detection (the OS report is the signal, not the decision), timeout (the confirmation is a second observation, not a delay), liveness (the probe's verdict, one input)
_Code_: `TilingController.windowDestroyed`, `TilingController.pruneDeadWindows`, `LiveWindowGateway.adoptTabGroupSuccessor(for:)`, `WindowGateway.windowServerListing(of:)` (the cached `AXWindowNumber` plus `CGWindowListCopyWindowInfo` in `LiveWindowGateway`)
