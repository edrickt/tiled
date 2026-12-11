# A close is confirmed by the window server, not by waiting

Status: accepted

Closing a tiled window grew its neighbour into the freed cells only after the
death confirmation window had run. The destroy report arrived in milliseconds,
the death standard agreed the window was gone, and the release then waited 3.5
seconds anyway — the receptor was the drag tracker's verify delay, which the
report's confirmation reused — so the user watched an empty cell before the
reflow. The wait exists for a real reason: during a display teardown
Accessibility answers dead for live windows (`.invalidUIElement` on held refs,
`.attributeUnsupported` on fresh refs), and a live window's element can stop
comparing equal to the app's fresh reference while the app still lists it. The
app-list membership read narrowed that hole but not one: a window the teardown
moved or rescaled has no listed frame matching its cached baseline, so a
complete list with no match reads exactly like an absence.

We decided the death confirmation consults a second, independent oracle: the
window server's own window list. A display teardown relocates and rescales a
live window; it never removes the window from that list. A close does, at once.
The handle caches the window's server id (the private but stable
`AXWindowNumber` attribute, read at element adoption while the element still
answers) and asks `CGWindowListCopyWindowInfo(.optionAll)` whether that id is
still listed. Absence frees the slot on the destroy report, and on the prune
sweep's first dead reading instead of its second.

Reasons: the wait was never the only way to distinguish a close from a
teardown — it was the only *available* evidence, and it costs the user seconds
on the common path to cover a rare one. The window server's list is the same
authority the OS uses, it is outside Accessibility (so nothing the teardown
corrupts reaches it), and it answers in one read. Corroborating beats waiting:
the same conclusion, drawn from independent evidence, without spending time.

Considered options: trust the destroy report plus the app-list death standard
(rejected: reopens the teardown untangle this repo fixed twice, and that report
fires during teardowns too); shrink the confirmation window to a few hundred
milliseconds (rejected: a teardown outlasts it, so it trades the bug for a
rare but real one); read the window server by pid plus frame instead of a
cached id (rejected: a teardown moves the frame, which is exactly the reading
the id exists to bypass); release optimistically and roll the reflow back if
the window answers at confirmation (rejected: the survivor grows and shrinks
under the user, and the undo chapter cannot put the closed window back in its
slot).

Consequences: the death confirmation now has a conclusive branch and a timed
one. A reading the window server cannot corroborate — the window still listed,
or an app that never named the window's server id, which costs nothing but the
wait — keeps the full confirmation window on the awake clock. The private
attribute is read, not linked, so an OS that drops it degrades to that path.
The prune sweep reads the same oracle, so a close whose destroy report was
missed no longer needs a second tick either.
