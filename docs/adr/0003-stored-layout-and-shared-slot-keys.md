# Layout is stored, and both layouts share eleven physical slot keys

Status: accepted

> Note (2026-10-30): the fresh-canvas default is now Quarters
> (`LayoutKind.fresh`); the stored-layout model below is unchanged.

> Note (2026-12-01): the fresh-canvas default is now a Features setting
> (Quarters or Sixths). A canvas adopts it when first established and on
> the next launch; a canvas the user filled or switched keeps its stored
> layout, while an untouched one follows a changed default.
> `setLayout` remains the only writer and the stored-layout model below is
> unchanged.

Layout used to be derived from occupancy, so an empty canvas could not hold a choice and a slot press in the other layout was a destructive implicit switch. We decided `TilingState` stores `LayoutKind` (fresh canvases start in Sixths) and `setLayout` is the only writer, preconditioning an empty board. `plan` and `commit` require the target slot's layout to match the stored layout, and `TilePlan` has no switch or wrong-layout branch. The switch is its own requesterless canvas action, `⌥⇧\`: it snapshots every occupant, restores each to its pre-tile frame, adopts the other layout, and pushes one chapter; a zero-window switch pushes none. Two canvases can show different layouts, but one canvas never mixes them.

The eleven slot keys are physical: U I O M , . J K L H ;. Each has one `SlotKey`, one Carbon id, and one ⌥⇧ default binding, and the active layout decides which `Slot` the press means. The key-to-slot mapping lives in the existing `SlotGeometry.key` column so geometry and dispatch cannot drift; `SlotKey.slot(in:)` searches that table, and a key with no slot in the active layout is inert and names the layout that owns the position. Slot storage identities are the sixths slot raw values, derived from that one table, so old sixths overrides and parks resolve with no migration; the six retired quarter identities are deleted once at launch. Retirement is idempotent and writes no marker or version key.

Undo stores no layout field: it derives the restored layout from the chapter entries' slots. When a destination canvas now shows another layout, `restoreChapter` first restores and forgets its current occupants (chapter members included), adopts the chapter's layout, and only then re-places the entries. That keeps `setLayout` the one writer and makes a switch chapter put back both the windows and the previous layout.

Reasons: deriving layout from occupancy made an empty canvas forget the user's choice and turned an ordinary slot press into an implicit destructive switch; split per-layout key identities would let rebinding one layout's copy silently miss the other. Considered options: a `HotkeyMigration` module with a new `hotkey.slot.*` namespace (rejected: more surface for no persisted-state gain, since the sixths names already survive); clearing the undo stack on every switch (rejected: destroys a real recovery; LIFO behavior is coherent); adopting a layout from `commit` on an empty board (rejected: two writers); and a `.wrongLayout` plan or outcome case (rejected: the single `SlotKey` request path makes it unreachable). Consequences: quarter hotkeys now use ⌥⇧ rather than ⌥⇧⌘, quarter-specific overrides and parks are retired, and the Shortcuts tab presents one Slot Keys section with one bulk control.
