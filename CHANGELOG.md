# Changelog

All notable changes to Tiled are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project
uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.7.7] - 2026-12-18

### Fixed

- Closing a tab in a multi-tab Terminal window keeps the window in its tile.
  Terminal destroys the selected tab's window and reveals a sibling tab
  window; the adapter adopts the surviving tab window on the same handle
  instead of reporting a close, using the shared `AXTabGroup` token, or the
  tab-bar shape when only one tab remains. The self-resize repair re-holds
  the slot if the tab bar disappeared.
- Opening another tab while Terminal's tab bar is already showing keeps the
  window's handle instead of adopting the new tab window as a second birth
  at the same frame: the shared `AXTabGroup` token identifies the swap.

## [1.7.6] - 2026-12-13

### Fixed

- Opening a tab in a one-tab Terminal window no longer leaves the window
  grown outside its tile. Terminal swaps the visible tab window and grows it
  for the tab bar; the adapter recognizes that tab-bar shape, keeps the
  tile, and the self-resize repair re-holds the slot once the app's frames
  settle.
- A window element replaced under a moved frame keeps its handle by the
  cached window-server id, including when the first adoption read the id
  before it answered. A different window at the same frame is still a new
  window, so the Firefox tab tear-out guard is unchanged.

## [1.7.5] - 2026-12-12

### Fixed

- A refused restore no longer grows a neighbour over the window whose app
  refused to move it. Untile, evict, and drag-out keep the slot or skipped
  reflow that matches what is actually on screen.
- A window claimed onto another canvas commits its new home only after the
  placement stands. A refused request leaves the old canvas and its undo
  history intact.
- Late convergence checks now match the write they were armed for. An
  expansion or repair cannot untile a window the user still sees tiled; a
  swap or re-house narrates a silent ignore for the whole event instead of
  discarding one side; a deferred landing narrates an ignored frame.
- Expanded windows stay tracked: an app that resizes itself is refilled, and
  a title-bar drag cannot move a window that is covering the layout.
- Closing several tiled windows at once, or an app quitting, releases the
  whole set in one reflow and one undo chapter instead of fragmenting it.
- A window on a disconnected display answers honestly instead of deferring
  forever. A deferred drag-out dropped on another display is reconciled on
  that display's canvas.
- An unnameable Mission Control Space read uses the display's last named
  Space for a short grace period, then refuses to write an identified canvas
  blind; the withheld fallback remains the safe target.
- Withheld-Space canvases heal over transient notices and errors and over an
  untouched default layout, while a real layout choice or splitter position
  still blocks the heal.
- Menu sections derive their layout from their rows; untagged rows are
  listed once; the Switch Layout hint and the expand row no longer borrow
  another display's canvas.
- Stored shortcuts that cannot be registered as global hotkeys (no ⌃, ⌥, or
  ⌘) or that belong to the system are refused on load, record, and restore;
  the previous binding stays in place.
- AX work is bounded: a successful liveness answer is cached briefly, the
  action path probes only its own canvas, the probe budget stops one hung app
  from stalling the sweep, and a successful probe reads the frame's position
  once.
- Smaller fixes: the status icon recovers after a hidden-icon launch, a held
  pause no longer ends a drag, zero achieved frames normalize, an empty
  splitter reset is a no-op, partial mirror narration stays truthful, and a
  refused swap-collapse clears its error.

### Changed

- Changing Default layout now reaches canvases that are empty and have never
  had a layout chosen. A canvas the user filled or switched keeps its layout.
- The Features tab emits one `FeatureSettings` snapshot; the title-bar tap,
  tile gap, and untouched-canvas default layout follow it immediately.

## [1.7.4] - 2026-12-11

### Fixed

- Closing a tiled window reflows its neighbour within about a tenth of a
  second again on the macOS builds that stopped answering the private
  `AXWindowNumber` attribute (−25205 to every assistive client), where the
  close confirmation oracle had silently died and every close paid the full
  3.5-second wait. The window-server id is now also read through the
  HIServices `_AXUIElementGetWindow` entry point; the destroy report
  re-asks the window server's list while the removal catches up with the
  report; and an app that quits frees its tiled slots on the termination
  notification instead of the next prune sweep.

## [1.7.3] - 2026-12-10

### Fixed

- Closing a tiled window reflows its neighbour at once. The close released
  the slot only after the death confirmation window had run (3.5 seconds of
  an empty cell before the neighbour grew into it), because Accessibility
  can report a live window dead during a display teardown. The window
  server's own window list never lies about that: a teardown relocates the
  window, a close removes it. A close the server confirms now frees its
  slot on the destroy report, and the confirmation window covers only the
  readings the server cannot corroborate.

## [1.7.2] - 2026-12-10

### Fixed

- The window gap is the same on every side of a tile. A gapped canvas used
  to inset each side by half the gap, so two neighbours sat one whole gap
  apart while a tile beside the screen's edge kept only half of it: the
  outer strip was half the inner one. The gap setting now names the empty
  strip itself, so neighbours keep one gap between them and a tile at the
  screen's edge keeps that same gap from it. Tiles already on screen move
  to the new inset as you step the value, and no splitter moves.

## [1.7.1] - 2026-12-10

### Changed

- Focus stays on the window you tile. A swap used to hand keyboard focus to
  the displaced window that took the vacated tile; now the window you tiled
  keeps focus where it landed, and no tiling action moves focus — evicting,
  re-housing, and mirroring already left it alone.

## [1.7.0] - 2026-12-10

### Added

- A configurable window gap in Settings → Features (0–24 points, off by
  default). Every tile keeps half the gap on every side, so neighbours sit
  one gap apart and the screen's edges keep half. Tiles already on screen
  move as you step the value. The gap is drawn around the splitters, never
  by moving one: a dragged edge is mapped back to the line behind its half
  gap, so resizing on a gapped canvas leaves the grid exactly where it was.

### Fixed

- A tiled window that an app resizes on its own is put back in its slot.
  Closing one of two Terminal tabs drops the tab bar and a line with it;
  a player or an app sizing itself to its content does the same shape of
  change. The slot now owns the frame again once the app's frames go quiet
  (about half a second), writing that one window and never a splitter, and
  the app's answer is accepted, so an app that rounds to a character grid
  or holds a minimum size keeps the size it can reach instead of being
  written to on every frame it emits.

## [1.6.1] - 2026-12-08

### Fixed

- Untile All followed by Undo left the restored windows unregistered, so
  they no longer tiled or responded to shortcuts. Undo now re-registers them.
- Windows on an unplugged display's canvas were unreachable. They now
  re-home through slot keys, and the manage list shows them under
  "Disconnected display".
- The window-creation subscription now retries (0.25s, 1s, 3s) and
  re-subscribes when an app activates, so new windows are no longer missed
  when an app registers late.
- The title-bar tap, focus tracking, and creation observers re-arm after
  Accessibility is revoked and granted again, instead of staying dead until
  relaunch.

## [1.6.0] - 2026-12-01

### Added

- A Features tab in Settings turns five optional behaviors on or off: the
  title-bar double-click expand gesture, reflow and which neighbour wins when
  both flanks could grow, drag-out untile, shared-edge resizing, and the
  default layout for new canvases. Every switch persists and defaults to the
  shipped behavior.

### Changed

- Fresh canvases start in the layout chosen in Settings → Features (Quarters
  by default). Canvases already on screen keep their stored layout; the next
  launch starts every canvas in the default.

## [1.5.5] - 2026-11-30

### Fixed

- Reserved shortcuts are enforced when bindings load, not only when they are
  recorded: a ⌘Q or ⌘W stored by an earlier version falls back to the action's
  default instead of registering at launch. Capture judges the printed key
  rather than its ANSI position, so a non-QWERTY layout cannot hide ⌘Q or turn
  ⌘A into a reserved combo, ⌘, and ⌘H are reserved with the app menu's other
  key equivalents, and holding a reserved combo keeps its repeats acting.
- Closing the Accessibility explainer no longer strands a later grant: coming
  back to Tiled after granting starts tiling, global hotkeys, birth adoption,
  and the title-bar gesture without a relaunch.
- Launch at login can be turned off while the system is waiting for the user
  to approve the login item.
- One Accessibility trust flip produces one VoiceOver announcement, from the
  Settings tab in view.
- Tile Here follows the row's window when naming a withheld Space re-keys its
  canvas, and its "no longer tiled" answer reaches the menu instead of being
  discarded.
- Naming a withheld Space no longer overwrites an empty canvas's stored layout
  or splitter positions, and its undo chapters move with the re-keyed canvas,
  so undo lands windows on the Space the display now names.
- A restore's late check follows a re-keyed canvas, so an app that ignores the
  write is still reported instead of vanishing with the old key.
- A restore that reports success but leaves the window in its old tile is
  caught after Untile All and after an off-Space swipe back. A reflow growth
  the app ignores returns the occupancy to the slot the window visibly holds
  instead of untiling a window still on screen.
- A window whose frame reads as zero is refused like an unreadable one, and a
  no-frame refusal from either tiling or expand leaves its sentence in the
  menu.
- A move whose freed cells grow a neighbour is one undo, requester included,
  so undo returns the whole pre-event board.
- Collapsing a window whose saved frame straddles displays keeps that frame
  even when its app rounds the size.
- Accessibility reads during a liveness probe are bounded per fresh element,
  closed windows' notifications leave the shared observer, a creation
  baseline retries after an unreadable window list, and display geometry is
  refreshed before each action so a Dock or menu-bar change applies without a
  display notification.

## [1.5.4] - 2026-11-24

### Fixed

- Undo and a swap end a window's stale expansion. A window expanded after its
  undo chapter was pushed kept the expanded entry when the chapter re-placed
  it, so the canvas called it full-screen while it sat on a tile, and the next
  display change, swipe back, or splitter reset re-filled it over the window
  placed beside it. A refused move restores the expansion.
- Losing activation ends an armed shortcut recorder. Arming retires all
  seventeen registrations and the local monitor only sees keys while Tiled is
  active, so clicking another app left every global shortcut retired with no
  visible cause.
- A failed liveness probe bounds its frame reads by a time budget, and an
  identity-listed window is read only for its own frame. An app with many
  windows could previously stop the main thread for a second per window.
- The recorder passes system-standard combos through instead of binding them;
  ⌘Q, ⌘W, ⌘Tab and ⌘Space keep acting while a recording is armed.
- The destroyed notification starts the death clock and confirms, instead of
  releasing the slot on one dead reading that may be the lid-close transient the
  confirmation window exists for.
- A first tiling whose live frame cannot be read is refused before anything is
  displaced. It used to record a zero pre-tile frame, so untiling wrote nothing
  and left the window in its tile.
- An Accessibility revoke reaches an open Settings window, so it and the menu
  agree again.
- A hidden menu-bar icon on an untrusted first run opens Settings. That
  combination could leave no surface at all.
- Reset/Restore Splitters prunes first and applies its outcome, so a
  not-yet-pruned dead window is no longer reported as an app refusal.
- A slot request for a window on a withheld canvas migrates to the canvas the
  display names when that canvas holds nothing, instead of deferring every
  write. The both-canvases-occupied merge remains open.
- A refusal is counted once per window rather than once per corrective pass; a
  named deferred-restore failure survives the request pass; an empty untile-all
  placeholder cannot evict the oldest real undo chapter.
- Restores, reflows and undo re-places verify their writes, so an app that
  silently ignores one is reported instead of leaving the screen and the canvas
  disagreeing.

### Changed

- Slot actions probe liveness for tiled records only, once per action. Untile
  All and Tile Here no longer sweep twice.
- The display list and the Space inventory are cached and invalidated on the
  events that change them, instead of re-enumerated per mouse-move event, per
  menu row, and per action.
- The reassert reuses the write policy's frame read rather than reading every
  written window a third time.
- Accessibility trust is read once per invalidated pass, not once per drag tick.
- With the icon hidden, a refresh returns before rasterizing the glyph.
- Re-subscribing to an already-observed app no longer re-reads its window list.

## [1.5.3] - 2026-11-21

### Fixed

- Double-clicking anywhere in a window's top strip now runs the expand
  toggle, including over tabs. The gesture used to answer only the title
  bar's background, an empty unified toolbar, and the window's title text,
  but tabbed windows (Firefox) answer a different accessibility role for
  the same strip point across runs, so most of the strip fell through to
  the app and the gesture only worked near the strip's top-left. The strip
  geometry still decides — a double-click below it stays with the app —
  but the role no longer does.
- A slow second click no longer expands the window by accident. The gesture
  used to follow the system's click count alone, so two deliberate single
  clicks inside the system's double-click interval ran the expand toggle.
  The completing click must now land within two tenths of a second of the
  click that opened it; a slower second click stays with the app.

## [1.5.2] - 2026-11-21

### Fixed

- Floating windows no longer sink behind the tiled layout while they are
  in use. Closing a window (or a window dying where Tiled can see it)
  used to raise every tiled window above all other windows, so a floating
  app opened alongside the layout — a new Terminal or AppCleaner window,
  for example — could end up buried behind the tiles it was floating over.
  Releasing a window that leaves no restored frame on the canvas now
  raises nothing; only evicting, untiling, or dragging a tiled window out
  — where the restored window stays on the canvas and belongs below the
  survivors — still raises the arrangement above it.

## [1.5.1] - 2026-11-12

### Fixed

- An expanded window now follows a changed screen. A display change
  (resolution, Dock or menu bar, a replug or sleep/wake, a swipe back)
  re-asserts the canvas, and the reassert re-fills the expanded window to
  the new visible frame; it used to keep the frame it had when the toggle
  ran, so it no longer covered the screen while the canvas still called it
  expanded. The reassert never moves an expanded window into its slot;
  only the toggle does that.
- Documentation truth: the user guide now names the persistent display UUID
  as the canvas identity key (not the transient display number), and stale
  comments describing a refused birth are gone.

## [1.5.0] - 2026-11-12

### Changed

- New windows keep the size and position their app opens them at. Tiled
  used to resize every new window to the quarter footprint — since 1.4.1
  as the creation notification's first effect — so a new window opened at
  quarter size instead of the size its app chose. That resize is gone:
  Tiled still adopts the window as an untiled, floating window on its own
  display's canvas, so slot hotkeys act on it exactly as before, but it
  never resizes or auto-tiles it. The mid-drag parking and the off-Space
  birth deferral existed only to serve that resize, so they are gone too:
  a window born during a drag stays where the app drops it, and a birth
  on a hidden Space writes nothing.

## [1.4.2] - 2026-11-12

### Fixed

- Double-clicking anywhere in a window's content no longer runs the expand
  toggle. The title-bar gesture required the AX hit test at the point to
  report the window role, but apps whose accessibility tree is built on
  demand (Firefox) answer the window role for any point in the window until
  the tree warms up, so the first double-clicks after idle expanded the
  window no matter where they landed. The point must also land in the
  window's title-bar strip, the standard title-bar height, measured from the
  window's own top edge — where real title bars answer.
- The expand gesture covers the whole title bar a double-click lands on: its
  background, an empty unified toolbar, and the window's centered title
  text. A hit on the title text — the usual double-click target — or on an
  empty unified toolbar used to fall through to the app's own Zoom/Minimize
  action instead of expanding.

## [1.4.1] - 2026-11-10

### Fixed

- A new window's quarter write is now the birth's first effect, so the
  window stops being shown at the app's own size and then resized. The
  window-creation notification names the new window itself, so Tiled reads
  that window's frame once and hands it over with the birth, and the write
  follows immediately; the reads that used to sit before the write (the
  app's window list, a liveness probe, a second frame read) now follow it
  or are skipped. On the live harness the write lands about a display
  refresh earlier (orderFront to quarter footprint: 29.5 ms median before,
  16.3 ms after), so the app's own window-opening animation retargets to
  the quarter footprint almost immediately instead of the window sitting
  at the app's size for several animation steps and then snapping. The
  app's window list is still read when the delivered window could be a
  churned identity (a Terminal tab switch), so tab switches keep adopting
  instead of resizing a tiled window. The untile exits were already a
  single direct write to the quarter footprint and are unchanged.

## [1.4.0] - 2026-11-10

### Added

- Double-clicking a window's title bar now runs the `⌥⇧⏎` expand toggle for
  that window, focused or not. Tiled consumes the click through a session
  event tap, so the macOS title-bar double-click action (Zoom, Minimize, or
  Do Nothing per System Settings) never runs for a recognized title bar. The
  AX hit test at the point must report the window role: a double-click on
  content keeps the app's own behavior, and Tiled's own Settings window is
  never expanded by the gesture.

### Changed

- A display and Space shows one expanded window at a time. Expanding a
  second window returns the covering window to its tile (or to its
  pre-expand frame when it had none) and fills the screen with the new
  window; if that return is refused, the new expansion is rolled back and
  refused too, since two full-size windows would cover each other. A
  retained off-Space expansion is superseded by a newer request, so the
  newest expansion wins when the Space returns.

## [1.3.5] - 2026-11-08

### Fixed

- A fast drag out of a tile no longer snaps back. Accessibility can
  coalesce the whole drag into a single frame tick delivered a few
  milliseconds after the physical mouse-up; with no drag in flight to
  decide, that tick read as a one-frame programmatic move, and the
  release's move-silence debounce snapped the window back into its tile.
  The release now keeps its hand evidence for a quarter second so a
  trailing tick claims it as the drop, and a hand drag still short of the
  untile distance at the release waits one short beat for the final frame
  its fast finish left in flight, instead of deciding from a frame that
  trailed the hand. Past the distance the window untiles where it was
  released; a shorter drag still snaps back. A release that ends an edge
  drag arms neither, and a slow drag whose frames streamed under the held
  button decides at the mouse-up as before.

## [1.3.4] - 2026-11-08

### Fixed

- Displays are identified by their persistent CoreGraphics UUID instead of
  the transient display number. A display that returns from sleep/wake, a
  dock change, or a cable replug under a new number keeps its canvas, its
  windows, splitters, undo chapters, and registered records. A number the
  OS reuses for another display never adopts the old canvas, and a renumber
  that also recreates the Mission Control Space retires the old canvas and
  tiles afresh on the new one.
- Tiled no longer treats its own Settings and Welcome windows as new app
  windows, so they open at their designed size instead of the quarter-screen
  footprint. Other apps' new windows are still sized at birth.
- The shortcut recorder now suspends global registrations while armed, so a
  combo that is currently in use can be recorded and reported as a conflict
  instead of firing behind Settings. Space no longer re-arms the recorder,
  and a failed Carbon event tap is reported as a global-shortcut backend
  failure instead of leaving every hotkey silently dead.
- Pending edge reasserts no longer erase another window's live drag-out, and
  a drag-out dropped on another display keeps that display's origin and
  quarter footprint instead of being pinned back to the origin display.
- Focus-only Accessibility bindings for closed windows are released, and an
  app termination clears its bindings and token index, so long sessions no
  longer accumulate stale window bindings.
- A withheld-Space canvas stops writing once its display names a Space, so
  hidden-Space windows are not pulled onto the visible Space. It stays
  listed in the menu and defers like any hidden canvas.
- Menu, undo, and receipt fixes: a late rollback's notice and spoken
  sentence agree; a layout-only undo says only the layout returned;
  background-canvas refusals appear in the menu with their display;
  mixed-layout display headers no longer assert one layout; the status glyph
  seeds the pointer before refreshing; and "Tile Focused Window Here" on a
  window that lives on another canvas answers honestly instead of tiling the
  focused window on the wrong canvas.
- Settings and permissions fixes: granting Accessibility refreshes the open
  Shortcuts and Welcome content; the Guide raises a visible Settings window;
  a hidden-icon grant restores a visible surface; a login item awaiting
  approval reads as checked; the permission poll stops when the explainer
  closes; and a Shortcuts rebuild after a resize uses the live window size.
- Resize and expand fixes: an expanded two-thirds window no longer moves the
  hidden splitter on mouse-up; a refused collapse keeps the expanded state
  and its saved frame; a no-op write cancels a stale convergence
  expectation; an unreadable-frame expand reports not performed; and a
  birth whose frame overlaps no display falls back to the cursor display.
- The build is warning-free again, and the README, developing guide, and
  glossary now state the shipped behavior and test counts.

## [1.3.3] - 2026-11-04
### Fixed

- Fullscreening a tiled window (e.g. presenting a PowerPoint from
  Firefox) no longer untiles it or corrupts the canvas's tile sizes.
  The transition's frames arrive while the clicked button's press
  evidence is fresh, or stream as an animation with the button up: a
  translation-shaped frame started a title-bar drag the click's
  mouse-up decided as a drag-out, and a resize-shaped frame committed
  fullscreen geometry into the splitters and armed a reassert
  reconciled from the fullscreen achieved frame. A frame covering the
  display's full frame is now swallowed on arrival (baseline only, no
  commit, no track, no decision), a drag landing fullscreen drops
  silently, resize commits require the button down, and a drag-end
  whose window is fullscreen is dropped instead of reasserting or
  untiling. The window keeps its slot throughout; exiting fullscreen
  lands back on its tile with the splitters untouched.

## [1.3.2] - 2026-11-02

### Fixed

- New windows now size on their own display. Births were sized from
  the cursor display's canvas, so a window opening on another display
  was pinned into the wrong screen (and a hidden-Space birth could
  write blind through the cursor's visible canvas, bypassing the
  off-Space deferral). The birth and drop canvases resolve from the
  window's frame, falling back to the cursor only when the frame
  resolves to no display. Churn adoption between same-frame candidates
  is deterministic: closest frame wins, ties break to the smallest
  handle id.

- Opening or switching Terminal tabs no longer resizes the tiled
  window. Terminal replaces its window element on every tab switch
  while still reporting one window, and the birth pipeline read that
  churned identity as a newborn window and quarter-sized the tile on
  every switch. A newborn whose frame matches an observed window of
  the same app, and whose held element the app no longer lists, now
  adopts that window's handle instead of birthing: genuine new
  windows (the app still lists the old one, as in a Firefox tab
  tear-off) still size at birth.

- Churn matches within two points instead of one. Rounding plus the
  nudge a display change or Dock shift lands between the baseline read
  and the newborn read is still the same window; a genuinely different
  window differs by tens of points, so the extra point buys jitter
  tolerance without buying false adoptions.

- Every canvas action re-resolves its stored frame from the live
  display set first. A Dock toggle that fires no display-change
  notification no longer leaves births and untiles sized from stale
  geometry; detached displays keep their frame as before.

## [1.3.1] - 2026-10-31

### Fixed

- New windows are sized at birth again. Two silent drops, both in the
  birth pipeline: creation notifications arrive with the newborn
  window's element, never the subscribed app element, so the app
  element's hash could never route them — the owner is now read off
  the delivered element (`AXUIElementGetPid`), with the token map as
  fallback. And a focus read adopts a window before its creation
  notification is processed, so that focus-only binding shadowed the
  birth — only observed bindings shadow one now, and the newborn loop
  reuses the focus-first handle instead of forking a second identity.
- Windows born mid-drag (tearing a tab off Firefox into a new window)
  no longer resize mid-gesture: the birth parks unsized and lands at the
  quarter footprint at the drop point on mouse-up. Tiling the window
  mid-drag supersedes the parked size.

## [1.3.0] - 2026-10-31

### Changed

- Every floating window lands at quarter size regardless of layout: new
  windows, manual untile, eviction, untile-all, layout switch, and drag-out
  all float at the quarter footprint (top edge kept, kept inside the
  visible frame) instead of the canvas layout's slot size.

## [1.2.0] - 2026-10-30

### Changed

- Fresh canvases start in Quarters instead of Sixths: the first slot key
  on a new display or Space tiles a quarter, and the no-arg layout switch
  from a fresh canvas goes to Sixths.
- Drag-out untile distance halved again: ~25pt of title-bar drag (was
  ~50pt) releases the tile; a shorter drag still snaps back.

## [1.1.0] - 2026-10-30

### Changed

- Every exit from tiling leaves the window floating at the layout's slot
  footprint — quarter size on a Quarters canvas, sixth size on a Sixths
  canvas — instead of snapping back to its pre-tile frame. Manual untile,
  eviction, untile-all, layout switch, and drag-out all resize in place
  (top edge kept, the bottom edge pulled up to the grid's size, repinned inside
  the visible frame), and undo chapters
  store the sized frame. The footprint is always the regular even-split
  size, ignoring any drag-edited splitters. The footprint hangs from the
  window's top edge: the top stays where it was and the bottom edge rises
  to the grid's size.
- New windows open at the cursor display's canvas footprint instead of
  keeping whatever size their app gave them, and stay floating: Tiled
  never auto-tiles.

## [1.0.3] - 2026-10-29

### Changed

- Tiling into a slot blocked by two windows no longer sends both home: they
  mirror to the other side and stay tiled (two right quads move to the two
  left quads when a left half becomes the right half). If the other side
  can't hold them all, or a middle third is in the way, both untangle as
  before.

## [1.0.2] - 2026-10-29

### Fixed

- Dragging a shared edge to expand over a neighbour at its app's minimum
  size no longer snaps the drag back at mouse-up. The floor-clamped
  neighbour keeps its minimum size pinned to the screen edge it already
  held, and the expanding window keeps the edge the drag reached; the two
  overlap, the expanded window in front, until the splitter is dragged
  back past the neighbour's achieved edge. A neighbour that lands a few
  pixels *short* of its target by rounding still pulls the splitter, so
  no gap reopens. (A frame the app answered *larger* than its target is a
  floor clamp; only that case leaves the splitter alone. See ADR 0004.)

## [1.0.1] - 2026-10-29

### Fixed

- An app that never marks a window AX-focused can be tiled again. A
  Chromium/CEF host (Spotify is the measured one) exposes no focused UI
  element, so the system-wide `kAXFocusedApplicationAttribute` read
  answers `.noValue` and every slot key resolved "no focused window":
  the window never moved and no notice named why. The requester now
  falls back to the workspace's frontmost app, whose own
  `kAXFocusedWindowAttribute` read answers for such an app — and only
  when AX named no app, so an answer AX gave is never overridden.
  Verified live on macOS 26 (Spotify 1.3.3, `TILED_DEBUG=1`: the read
  logged err=-25212 with Spotify frontmost and err=0 with Firefox
  frontmost, milliseconds apart; the fallback then tiled Spotify into
  the requested slot).

## [1.0.0] - 2026-10-29

First stable release. No code changes since 0.3.2: the audited 0.3.x
foundation — atomic frame writes, canvas retirement for deleted
Spaces, truthful menus and undo, the warning-free build — is now the
1.0 behavior the README documents, held by the standing gates (959
unit tests, the 149-mutant table, the exhaustive undo replay).

## [0.3.2] - 2026-10-28

### Fixed

- The debug build is warning-free again: a dead `slot` binding in the
  collapse-expansion deferral now reads as the boolean test it is, and
  the cursor-seed calls discard their result explicitly. No behavior
  change.
- Glossary drift swept a second time: prose that said "monitor" for the
  display dimension (status icon, menu grouping, window gateway, README)
  now says "display". Code identifiers are untouched. No behavior change.
- The open self-untile question is pinned hermetically: a new regression
  test proves undo after a focused untile restores the reflowed survivor
  and leaves the untiled window at its pre-tile frame, so the live log's
  missing re-place matches the design instead of a dropped write.
  Whether undo should re-tile there is a product call, parked in the
  ticket with the pinning test cited.

### Added

- `tools/repro/probe-identity.swift` reports the display number and
  Space table a canvas key is built from, for the sleep/wake identity
  hypothesis the audit parked.
- `.gitignore` now covers local tool state (`.headroom/`, `.pi/`).

## [0.3.1] - 2026-10-28

### Fixed

- A refused position write no longer resizes the window in place: the
  frame write pair is all-or-nothing in both directions, so an app that
  refuses the move leaves the window exactly where it was.
- A Mission Control Space deleted while its canvas held windows no longer
  strands them: the canvas is retired, and the window tiles again on the
  Space macOS moved it to instead of deferring forever against a canvas
  that can never be visible.
- The menu no longer shows the same error twice after an action on another
  display, and a window on a display holding both a named and a withheld
  canvas stays under its own display's header, with that header's count.
- A re-house whose fallback restore is also refused now names the app in
  the menu instead of claiming the window went back.
- A mouse-up can no longer lose a drag: a sub-pixel final tick no longer
  cancels an in-flight title-bar drag, and a live drag is decided before
  the edge reassert that used to erase it and reconcile the splitters from
  the dropped frame.
- A stored shortcut value outside the usable range no longer traps when
  Settings opens; it degrades to the factory default.
- Clearing a failing shortcut no longer leaves the old warning on screen,
  and clearing an app action no longer parks its combo where nothing could
  restore it. Slot keys still park for Enable all, and the message names
  that route.
- Undo's notices point at the menu instead of a hardcoded ⌃⌥⇧⌘Z (Undo is
  remappable), an undo re-tiles above the arrangement it restores, and the
  menu never offers "Restore 0 Displaced Windows".
- A closed window's parked restore is dropped instead of failing on the
  swipe back and naming a window the user closed.
- Reset Splitters keeps its one-press contract: while a backup is parked
  the same press restores it instead of overwriting it.
- The Welcome tab announces an Accessibility permission change instead of
  changing layout silently.
- Hotkey bindings opened only for focus reads are released when their app
  quits.
- The README now states the shipped rule for the menu-bar glyph and ⌥⇧\:
  both follow the display under the pointer, while the tiled-window rows
  and the menu's Switch Layout row follow focus.

### Added

- `make exhaustive` runs the exhaustive undo replay (653 boards, 11,931
  chapters) and joins the hand-off gate, which the hermetic cycle never
  ran before.

## [0.3.0] - 2026-10-28

### Added

- Eleven shared ⌥⇧ slot keys (U I O M , . J K L H ;) that mean the
  matching position in whichever layout the canvas is showing, plus ⌥⇧\
  to switch the layout of the display under the pointer — with or without a
  window there — explicitly (the menu's Switch Layout row still follows
  focus). A switch untiles every tiled window there and restores each to
  its pre-tile frame; one undo returns the windows and the previous layout.
  The layout is a stored canvas choice, so an empty canvas keeps it, and a
  key with no slot in the active layout is inert and says where it belongs.
  Tiled now registers 17 hotkeys: 11 slot keys and 6 app actions.
- The Shortcuts tab shows App Actions (6) and Slot Keys (11), with one bulk
  Enable/Disable all for the eleven slot keys.

### Changed

- **Breaking:** quarter-specific hotkey overrides and parked combos are
  retired. The shared keys persist under the sixths slot names, so sixths
  overrides, parks, and reset backups survive untouched; the six old
  quarter storage names (topLeft, topRight, bottomLeft, bottomRight,
  leftHalf, rightHalf) are deleted once at launch. Quarter placements now
  use the same ⌥⇧ modifiers as sixths rather than ⌥⇧⌘, and a slot press no
  longer switches layouts.

### Fixed

- A title-bar drag whose first tick carries a size change the app absorbed
  now moves the window instead of yanking a splitter. The tick is read from
  both edges of each axis, so an absorbed translation stays a move while an
  edge grab with a little opposite-edge drift still resizes.
- Hotkey registrations are retired when the service is released, its
  process-wide hotkey handler is cleared with it, and a reload unregisters
  the old set before registering the edited bindings. Registration,
  disabled actions, failed actions, reload, and teardown are now covered by
  the hermetic suite instead of only a live process.
- A programmatic window jump no longer untiles when an unrelated click
  lands before the move-silence debounce: a far tick decides a drag-out at
  mouse-up only when a recent hand press landed on that window and mouse
  movement kept it live, so a real one-tick hand drag still drops where
  released while a programmatic jump — even a multi-tick one — snaps back. A placement,
  undo, reflow, or expand/collapse write skipped because the window already
  held its target frame now seeds the drag baseline, so a one-tick short
  title-bar drag after it snaps back instead of leaving the window offset.
- The re-house notice names the slot a window finally holds after reflow,
  not the intermediate slot it passed through. Undo now says “last
  displacement” and “Restore N Displaced Windows” instead of describing a
  switch or evictions, modified arrow keys and forward delete render as keycaps
  in the menu and VoiceOver instead of hex, and the Disable-all tooltip says
  the current combos are parked for Enable all to restore.
- The menu's Expand row says “Return to Previous Frame” for an expanded
  untiled window instead of “Expand to Fill Screen”, and still names the slot
  an expanded tiled window returns to. Expanding a window also supersedes an
  edge drag that never reached mouse-up, so the next mouse-up can no longer
  rewrite the splitters or move neighbours from the expanded window's
  screen-sized frame.
- The Welcome guide shows its Accessibility warning and grant button whenever
  the install is untrusted, including the first open after the Settings window
  was built, and hides them when permission arrives while the guide is open.
  It also stops teaching a Top Left or Expand combo that lost global
  registration, naming the menu row instead of a key that does nothing.
- Hiding the menu bar icon names the user's live Settings shortcut as the
  recovery, and only when that shortcut is enabled and registered. A
  disabled or failed Settings action now takes the relaunch-only path
  instead of promising a default combo that does nothing.
- Evict, Untile All, a single window's untile, and Undo announce success
  only when the controller performed the action. An empty undo stack, an
  untiled window, or a refused restore now answers once instead of
  speaking success and then contradicting it; a refusal on a background
  canvas names that display.
- The manage menu follows the focused canvas: with no tiled windows there
  it omits Untile All (never "Untile 0 Windows") and the Reset Splitters
  row, while a parked Restore Previous Splitters receipt stays reachable,
  the window list still names windows on every visible display, and a
  live undo chapter survives Untile All.
- Undo reports a refused restore instead of claiming success, keeps a
  window that cannot be moved back in the slot it visibly holds, and
  counts only the windows that actually landed, and names evictees a
  retained requester blocks. A refused move no longer puts the requester
  in the undo chapter when it never left its slot.
- A swap rolled back after the requester's write was refused now also
  names a failed home write, instead of reporting only the requester's
  refusal while the displaced window stayed in the vacated tile.
- A refused action now names every write it lost instead of letting one
  refusal outrank another: a refused eviction restore is reported beside a
  refused placement, and a refused reflow recovery write is reported beside
  the refused grow that triggered it.
- Corrupt stored shortcut data with negative modifiers is ignored like
  any other unreadable entry instead of trapping when Settings opens or
  a parked section is restored.
- A refused write clears its armed convergence expectation and reseeds
  the drag baseline, so a late check cannot evict a window that never
  moved there and an immediate short drag still snaps back.
- A refused minimum-size clamp repair now cancels its expectation and
  reports the write as refused, so a placement cannot claim success while
  the window still holds the clamped frame.
- Tiling places a window at its exact slot again: the live AX adapter
  writes the AppKit top-left corner instead of the bottom-left origin, so
  a bottom-row tile no longer lands a full window-height below its slot
  with only the title bar left on screen.
- A refused undo re-place or a refused expand keeps the source canvas's
  deferred pre-tile restore alive; only a landed claim discards it.
- Retiling or expanding a window on another Space after it was untiled
  on a hidden Space no longer lets the hidden Space's swipe-back restore
  write the old frame and pull the window off its new slot or expanded
  frame.
- Restore Previous Shortcuts restores a parked snapshot atomically,
  keeps clash-skipped entries for a retry, persists the footer across
  reopens, and leaves registration failures visible beside a partial
  restore result.
- The Shortcuts live region keeps one fixed order — registration
  failures, then a recorder conflict, then an action result — and
  VoiceOver hears an unchanged failure once instead of again on every
  reload or reopen.
- The reset-splitters hotkey restores a parked splitter backup instead of
  overwriting it with the already-reset grid, and the menu and hotkey now
  speak one receipt; a refused reassert is no longer announced as a
  successful reset.
- A mouse-up during an unreadable frame read still reasserts the canvas
  under the stored splitters, and two windows edge-dragging on one canvas
  both reconcile when the button lifts. A released window's memoized
  focus answer no longer outlives the handle.

### Tooling

- The mutation gate can resume from its last run: `--resume` rechecks only
  the mutants it did not catch, and a test or `Package.swift` change now puts
  the whole table in scope instead of selecting nothing. Verdicts merge into
  `build/mutation-results.json`, so the add-tests-to-kill-survivors loop no
  longer pays for the already-caught table.

## [0.2.2] - 2026-10-15

### Fixed

- Detaching a tab from a tiled Firefox window no longer untiles the
  original window when the new window is tiled. Firefox opens the
  detached window at (within a point of) the source window's frame, and
  the live adapter's element-churn fallback adopted any same-app window
  answering at a held window's last-read frame — so the newcomer
  inherited the tiled window's handle, the canvas read it as the tiled
  window moving, the original silently lost its slot, and the menu
  stopped counting it. Adoption by frame now also requires the held
  element to be provably stale (the app's fresh window list no longer
  contains it, or it no longer answers its own probe) — the state a
  display-teardown churn leaves behind — so a live window that merely
  shares the frame always keeps its handle. (`tools/repro/handle-collision-repro.swift`)

## [0.2.1] - 2026-10-15

### Changed

- Drag-out untile distance halved: ~50pt of title-bar drag (was ~100pt)
  releases the slot and leaves the window where dropped.

### Fixed

- Dragging an edge that sits on a screen edge snaps back on release: the
  drag moved no splitter, so the mouse-up re-asserted nothing and the edge
  stayed wherever it was released. Any edge movement now marks the canvas
  pending, and the release re-assert returns the fixed edge to the visible
  frame; a settle write the app's own live-resize session overrides (its
  final frame lands just after the write and is not refused) is re-issued
  once. In a corner drag mixing a screen edge with a real splitter, the
  splitter's new position is kept and only the screen edge snaps back.
- Dragging a tiled window by its title bar no longer expands the tile: apps
  that silently absorb the placement write (rounding to their own grid)
  made the first drag tick carry a slightly different size than the target,
  which the tracker misread as an edge drag and yanked a splitter by the
  full origin drag distance. Ticks now classify by what a hand can do:
  windows do not resize during a title drag, so any size change beyond the
  absorption-noise bound is an edge grab, and everything else tracks as a
  move.
- A fast drag out of a tile no longer snaps back: a fling coalesces in
  Accessibility to a single far tick, which the drag-end's two-tick rule
  read as a programmatic jump. A drag decided at the physical mouse-up is
  a hand gesture by definition (the button was down; programmatic jumps do
  not click) and untiles past the distance.
- Dragging a tiled window out of its tile (including out of its Space) now
  untiles at the drop: the title-bar drag ends at mouse-up like an edge drag,
  instead of waiting out the 0.5s move-silence debounce that left the slot
  marked occupied and the neighbours un-reflowed for a second or more.
- Tiling a right-third window into the left third no longer leaves the right
  third empty: the left two-thirds window it displaced re-housed into the
  middle third and now also absorbs the requester's vacated right third,
  ending up as the right two-thirds.

## [0.2.0] - 2026-10-11

### Added

- Reset Splitters global hotkey (⌥⇧R): snap the focused canvas's splitters
  back to even splits with every window kept in its slot, then press it again
  to restore the previous positions.
- App Actions section in the Shortcuts tab: Expand, Evict, Reset Splitters,
  Settings, and Undo are now remappable, disable-able, and parkable like the
  slots, bringing the total to 22 remappable hotkeys. Customized combos render
  in the status menu and the Welcome guide instead of being hardcoded.
- Re-house step-aside: a single blocker whose slot contains the requested tile
  now steps aside into its leftover strip instead of being untiled (the left
  third asked for its top sixth slides down into the bottom-left sixth). The
  rule covers tiled requesters, wins over swap, and is one undo away.

### Changed

- A canvas's placement pipeline, window records, expansion, and splitters now
  live in one deep module per canvas (`TilingSpace`); menus and tests read that
  single per-canvas surface instead of re-deriving state.
- All frame writes go through one `FrameWriter` policy module (no-op skip,
  off-Space deferral, echo marking, and the late convergence check in one
  place).

### Fixed

- A neighbor pushed below its app's minimum size now stops at the screen edge
  instead of growing off it: a clamped AX frame write is repinned at the bounds
  edge its target held.
- Documentation audit corrections across the README and CONTEXT.md (swap and
  step-aside wording, hotkey and test counts, and menu text).

### Tooling

- The mutation gate runs mutants in parallel copy-sandboxes (~3 minutes for
  the full 50-mutant table, down from ~15) and gains `--since <ref>` to score
  only the mutants a change can affect.
- 613 hermetic unit tests, up from 551 at 0.1.0.

## [0.1.0] - 2026-09-13

First release.

### Added

- Menu bar app (`LSUIElement`, no Dock icon) with a live occupancy glyph:
  each icon cell fills while a tiled window covers it.
- Quarters layout: top/bottom left and right quads, left and right halves.
- Sixths layout: six corner cells, three thirds, two two-thirds.
- 21 global hotkeys registered through Carbon: 17 remappable slot combos
  (6 quarters + 11 sixths) plus fixed Expand (⌥⇧⏎), Evict (⌥⇧⌫),
  Settings (⌃⌥⇧⌘,), and Undo (⌃⌥⇧⌘Z).
- Pure tiling engine over an atomic 4×2 cell model: overlap is cell-set
  intersection, so eviction, swap, reflow, and re-house are one rule set
  rather than per-layout special cases.
- Eviction with swap: a lone blocker trades tiles with the requester
  instead of being untiled.
- Reflow: freed cells merge with an adjacent survivor into a whole slot,
  rightmost candidate winning ties.
- Re-house: an eviction that leaves exactly one whole slot free re-tiles
  the victim into it.
- One undo chapter per canvas covering layout switches, evictions, swaps,
  reflows, and their combinations, reachable from anywhere with ⌃⌥⇧⌘Z.
- Expand toggle that covers the layout without releasing the slot.
- Drag-out: a title-bar drag past ~100pt untiles in place; a shorter drag
  snaps back.
- Live shared-edge resizing with per-column (quarters) and per-third
  (sixths) splitter independence, and a hidden divider kept centred on a
  two-thirds window.
- Per-Space, per-display canvases keyed on the window server's Space
  identifier and the monitor's CoreGraphics display number, with a
  per-display fallback where the Space identifier is withheld.
- Display-change re-assertion for visible canvases; hidden Spaces are
  marked stale and re-asserted on return.
- Remappable shortcuts with conflict detection, reserved-combo refusal,
  per-layout Enable/Disable all with parked combos, and a recorder row per
  slot.
- First-run Welcome tab demonstrating one tiling with a live slot preview,
  and a Tiled Guide reachable from the menu bar at any time.
- Honest failure states: an app that refuses a programmatic resize is named
  in the menu, and a global hotkey that fails to register is reported.
- 551-test hermetic unit suite over the pure engine through
  `FakeWindowGateway`, a 44-mutant audit table, a 39-case live end-to-end
  suite, and a multi-display suite with a manual checklist.
- CI on pushes to `master` and pull requests: unit suite, release build,
  app bundle verification, and a coverage summary.
- Universal release bundles (Apple Silicon and Intel), built and checksummed
  by the release workflow on a `v*` tag.

[0.3.0]: https://github.com/edrickt/tiled/releases/tag/v0.3.0
[0.2.2]: https://github.com/edrickt/tiled/releases/tag/v0.2.2
[0.2.1]: https://github.com/edrickt/tiled/releases/tag/v0.2.1
[0.2.0]: https://github.com/edrickt/tiled/releases/tag/v0.2.0
[0.1.0]: https://github.com/edrickt/tiled/releases/tag/v0.1.0
