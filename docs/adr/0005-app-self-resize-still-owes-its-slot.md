# An app's self-resize still owes the slot, and is paid once

Status: accepted

A tiled window's frame belongs to its slot, but an app may still change it on
its own: closing one of two Terminal tabs drops the tab bar and a line with
it, a player sizes itself to its video, an app grows or shrinks a window to
its content. None of that carries a hand, and `DragTracker.processResize`
answered it with "baseline only": no splitter moved, no reassert armed, and
the window stayed slightly smaller than its slot until some unrelated action
re-asserted the canvas. A handless *move* never had that hole — it walks the
drag path, the debounce decides it was short, and the canvas reasserts — so
this was one missing sibling, not a deliberate exemption.

We decided the slot is re-held: the tracker schedules a repair on the frame
stability beat the drag loop already uses (0.5 s of silence, so an app's own
resize animation is never fought mid-flight), and the canvas writes that one
window's slot rect through the shared write policy.

Reasons: only that window is written, so no splitter is reconciled from the
app's frame and no neighbour is re-derived. A canvas reassert here would let
an app's rounding pull a splitter (the achieved-edge reconcile that ADR 0004
defines for a *drag*) and could creep the grid one app-render at a time. The
repair also declares no convergence rollback: nothing was placed, so a silent
ignore leaves the window where it stands instead of rolling a placement back.
The app's answer to the repair is accepted as its floor — a window that rounds
to a character grid or holds a minimum size keeps the size it can reach — and
one repair per answer window is what stops an insistent app from becoming a
write loop.

The echo band had a matching hole: `echoTolerance` is 32 pt because apps round
their frames to their own grid, and a one-line shrink sits *inside* it. A
settled write no longer explains a frame whose size changed after the settle
window, and a write that never drew a single tick stops explaining any frame
after `staleWrite`. Without those two rules the app's own geometry would be
swallowed as our animation tail and the repair would never see it.

Considered options: reassert the canvas (rejected: app rounding reaches the
splitters); a Features switch (rejected for now: the slot owning the frame is
the product's invariant, not a gesture preference, and drag-out already exists
as the way out of a tile); correct only shrinks (rejected: a window an app grows
also breaks the tile, and the rule would have to explain which direction is
which); do nothing and document it (rejected: the reported bug).

Consequences: an app-performed resize (a zoom the app runs itself) is undone
for a tiled window — the user's way out of a tile remains drag-out or untile.
A repair is invisible when the app refuses it beyond the canvas's one refusal
sentence in the menu. The tracker's clock is now the coordinator's injected
clock, so the debounce, the settle window, and the answer window are testable
without a runloop.

Amendment (element churn, reported live): the grow half of this rule could
still be lost when the app replaced its window element in the same gesture.
Opening Terminal's first tab shows the tab bar and grows the window as the
element churns; the resize had no observed element to report it, so no repair
was scheduled. The gateway now adopts the churned element by the window
server's id (ADR 0006), or — when Terminal swaps the visible tab window and
the id changes with it — by the tab-bar shape (same screen top-left, a
tab-bar-sized height change), and reports one frame read through the ordinary
change path, which is what carries that growth into this repair. No splitter
rule changed.
