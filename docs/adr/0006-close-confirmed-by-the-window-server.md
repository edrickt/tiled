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

Amendment (observed 2026-12): the attribute stopped answering. Current macOS
builds return `.attributeUnsupported` (−25205) for `AXWindowNumber` to every
assistive client tested — TextEdit and Terminal included — so the cached id
was nil for every window, `windowServerListing` answered nil every time, and
*every* close degraded to the full confirmation window: the oracle was dead
while looking alive. The reader now falls back to the HIServices entry point
`_AXUIElementGetWindow`, resolved with `dlsym` (never linked), which reads
the same `CGWindowID` and answers where the attribute does not. An OS that
drops the symbol degrades back to the attribute path; the oracle's
conclusiveness rules are unchanged.

A second observation from the same traces: "a close removes it from that list
at once" is not always true. The removal from the server list can trail the
AX destroyed report by a beat — Terminal and TextEdit windows were still
listed on the first ask and gone a beat later — so the destroy path read
"not corroborated" and paid the full confirmation window on an ordinary
close. The destroy path now re-asks the list, a non-AX one-read oracle, at
50ms intervals up to ten asks (a ~0.5s window) before handing back to the
confirmation window; absence releases on the spot, a listing never does, and
a window
the server keeps naming (the teardown case) reaches its confirmation release
unchanged.

A third observation, same traces: an app that *quits* (a single-window app's
Cmd+W among them) has its binding dropped by the adapter's own termination
bookkeeping before the re-check can read the list, so the oracle read nil and
the slot waited for the prune sweep anyway. A terminated pid owns no windows
— the death standard already treats a gone process as conclusive — so the
controller now hears the workspace's termination notification and frees that
app's records on the spot. That branch needs no window-server read at all.

Amendment (element churn, reported live): the same cached id is the window's
identity when its Accessibility element is replaced, not only when it closes.
Terminal replaces its window element on every tab switch, and opening the
first tab grows the window (the tab bar appears) in the same gesture, so the
old churn rule — a last-read frame within two points — could not recognize
the new element: the tile forked to a new handle, the old record was left to
the death path, and the grown window sat outside its slot because no resize
notification could be delivered under the replaced identity. Adoption now
matches the server id first and concludes on it (two windows never share one),
keeping the frame-and-staleness rule only for apps that do not answer the id.
The adoption also reports one frame read, so a frame that moved while the
element was being replaced reaches the self-resize repair instead of being
lost in the registration gap.

A second observation from the live check: Terminal's tabs are separate windows,
and opening the first tab shows a new window (with a new server id) grown for
the tab bar while the old window hides. The id therefore cannot carry identity
across that transition; the tab-bar shape does. When the held element is stale
(not in the app's list) and the fresh frame keeps the old screen top-left while
its height changes by a tab bar's worth (and its width only by character-cell
rounding), adoption treats it as the same terminal window. A frame that moves
the top edge is still a different window. This keeps the Firefox tear-out guard:
its source window is still live and listed, so the stale-element gate never
opens.
