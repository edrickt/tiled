# birth-timing — live latency harness for Tiled's birth and untile paths

Measures, against the real Accessibility API and WindowServer, how long a
new window takes to land at its quarter footprint, and whether the untile
path lands in one on-screen change. Built for the "immediate quarter on
birth" change: the baseline is a pristine-HEAD build, the after run is the
working-tree build.

Everything runs as separate processes that log **absolute
`CFAbsoluteTime`**, so the host's `orderFront`, the WindowServer's first
on-screen sighting, the AXObserver notification and Tiled's own
`TILED_DEBUG` lines all share one clock and compare directly.

## Files

| file | role |
|---|---|
| `birth-host.swift` | AppKit host: creates one plain `700x532` window per interval, logs `beforeOrder` / `afterOrder` (with `windowNumber`) on stderr, then stays alive for the untile leg. |
| `onscreen-poller.swift` | Samples `CGWindowListCopyWindowInfo(optionOnScreenOnly)` continuously and logs every bounds change of the host's windows (first sighting included). |
| `ax-probe/main.swift`, `ax-probe/core.swift` | AXObserver on `kAXWindowCreatedNotification`. `read` mode times notification -> probe done and each read call; `fastpath` mode plays the proposed write-first gateway (read frame once, write the quarter target at once) and alternates read/write variants. Split in two files so the AXObserver C callback is a plain global function. |
| `untile-driver.swift` | Focuses a host window (click), tiles it with global `⌥⇧U` (keyCode 32), optionally pre-resizes it to the app-opened shape first, then evicts/untiless with `⌥⇧⌫` (keyCode 51) — or exits after tiling with `UNTILE_SKIP_UNTILE=1`. |
| `analyze.py` | Parses a run directory and prints the summary tables, including medians/ranges and tails. |
| `run.sh` | Runner: guards, builds, then phases 1–3 (+ optional 4), then the summary. |

## Run

```sh
cd /path/to/tiled    # the repo root

# baseline: a pristine HEAD build (the working tree may carry the change)
git worktree add /tmp/tiled-baseline HEAD
(cd /tmp/tiled-baseline && swift build)
SKIP_BUILD=1 TILED_BIN=/tmp/tiled-baseline/.build/debug/tiled \
    tools/repro/birth-timing/run.sh baseline

# after: the working tree, with the change
swift build
RUN_TILED_HOST=1 tools/repro/birth-timing/run.sh after
```

A full run takes about 2 minutes and prints the summary; the same text is in
`.scratch/birth-immediate/runs/<timestamp>-<label>/summary.txt` next to the
raw per-phase logs.

The **decisive A/B** is phase 1 with no AX probe at all — Tiled + host +
on-screen poller only, `TILED_DEBUG` off — because the probe's own reads
contend with Tiled's first read and write for the same fresh window and push
the write past the first display refresh. Run it for each binary:

```sh
SKIP_BUILD=1 SKIP_TOOLS=1 TILED_BIN=/tmp/tiled-baseline/.build/debug/tiled \
    PHASES=1 TILED_DEBUG_OFF=1 SKIP_AX_PROBE=1 \
    tools/repro/birth-timing/run.sh baseline-1b
SKIP_TOOLS=1 PHASES=1 TILED_DEBUG_OFF=1 SKIP_AX_PROBE=1 \
    tools/repro/birth-timing/run.sh after-1b
```

A companion `TILED_DEBUG=1` probe-off run of the same phase gives the
read-half / write-half split of Tiled's own birth path from its
`[DEBUG-birth] route=` line (logged after the one frame read, before the
write) and its `birth winN: pid handle=` line (logged right after the write):
`PHASES=1 SKIP_AX_PROBE=1 tools/repro/birth-timing/run.sh after-split`.

Phase 4 (`RUN_TILED_HOST=1`) additionally tiles one host window, then births
a second window in the same app, to confirm the birth still takes the direct
shape. When the host app is frontmost AppKit makes the newborn its key
window and Tiled's focus read adopts it before the creation notification, so
that birth goes through `deliverBirth`'s `.existing` branch (no `route=direct`
line by design, same one-read-then-write timing). `WINDOW_STAGGER_X` keeps the
newborn's frame away from the tiled window's last-read frame so the churn
pre-filter does not fire.

Environment:

- `TILED_BIN` — tiled binary to exercise (default: this tree's
  `.build/debug/tiled`).
- `SKIP_BUILD=1` — don't run `swift build` in this tree (when `TILED_BIN`
  was built elsewhere).
- `SKIP_TOOLS=1` — reuse the already-compiled harness binaries.
- `PHASES="1 2 3"` — which phases to run (space-separated); phase 4 is
  controlled by `RUN_TILED_HOST`. `PHASES=" "` runs only phase 4.
- `TILED_DEBUG_OFF=1` — run tiled without `TILED_DEBUG` (no pre-write
  NSLogs, no route lines).
- `SKIP_AX_PROBE=1` — phase 1/4 run without the AX probe: Tiled's write is
  not contended. This is the decisive user-visible measurement.
- `RUN_TILED_HOST=1` — also run phase 4.

The runner quits/kills the dev tiled and host processes it launched, refuses
to run while `/Applications/Tiled.app` is running, and aborts on stale host
processes from an earlier run.

## Phases and what they answer

**Phase 1b (decisive) — births, no AX probe, debug off.** Tiled + host +
on-screen poller only. The poller alone gives orderFront -> first sighting
(app frame, ~0.98 scale) and orderFront -> first quarter bounds; the count of
births whose *first* sighting is already quarter is the acceptance signal.
Nothing else touches AX, so Tiled's write is not delayed.

**Phase 1 — births (tiled running, read-only AX probe).**
Ten births. Per birth: orderFront -> first on-screen sighting; first
sighting bounds vs the host's own frame (the app's opening animation shows
it scaled, ~0.98, not at its final frame); orderFront -> first bounds at
quarter (`w >= 820`, ignoring the scaled sighting); notification -> probe
done; Tiled's own notification -> birth-write-done from `TILED_DEBUG`; and
the per-call AX read costs. This is the file's decisive number: if
orderFront -> quarter is under ~16.7ms the write beats the first display
refresh, otherwise the app's own frame is composited for one or more
refreshes (the visible flash).

**Phase 2 — simulated write-first path (tiled NOT running).** The probe is
the only AX client, so the first read of a fresh window carries its real
cost. It plays the proposed gateway: read the live frame once (two
sequential reads, or one `AXUIElementCopyMultipleAttributeValues` call),
then write the quarter target immediately (position+size pair, or size-only
— the birth target keeps the top edge, so on this display only the size
changes). Variants alternate across births; the summary tails are the
answer to "which variant is fastest", not just the medians.

**Phase 3 — tile then evict/untile.** The driver focuses a host window,
pre-resizes it to the app-opened 700x532 shape, tiles it with `⌥⇧U`, then
evicts it with `⌥⇧⌫`, while the poller records every on-screen bounds
change. The summary lists each change with its interval, so the answer is
the measured number of changes: a single direct change vs an intermediate
frame.

**Phase 4 — birth in an app that already owns a tiled window** (optional).
Tiles host window 1, then births window 2 in the same app. The tiled
window's last-read frame is far from the newborn's, so the birth should
still take the `route=direct` path; `TILED_DEBUG=1` logs
`[DEBUG-birth] pid=... route=direct newborn=1 ...` per direct birth.

## Reading the logs

- `HOST birth seq=N afterOrder t=<abs> num=<windowNumber> axFrame=<x,y,w,h>`
  — the ordered frame in AX/CG top-left coordinates (the poller's space).
- `POLL t=<abs> win=<num> bounds=<x,y,w,h> ... first=<0|1>` — the
  WindowServer's current on-screen bounds for that window.
- `AXBIRTH mode=read ... firstReadMs=... readListMs=... totalMs=...` or
  `AXBIRTH mode=fast ... variant=... writeDoneMs=...`
- `Tiled: [DEBUG-birth] ... route=direct ...` and Tiled's own
  `Tiled: birth winN: sized to (...)` lines, timestamped by NSLog.

Display geometry: the harness reads `NSScreen.visibleFrame` itself and logs
it as `visibleFrameAX` (on this machine `0,31,1680,1019`, so a quarter is
`840 x 509.5`). The quarter detector uses `w >= 820` because the on-screen
bounds during the opening animation are scaled (the app's `700x532` shows as
~`686x522`), and the quarter write lands mid-animation.

Note: the AX birth probe logs `num=?` when the private `AXWindowNumber`
attribute is not exposed; births are correlated by their unique
`BIRTH-<seq>` title plus the host's own `num=`, and the poller keys on
`windowNumber`. Two sequential births reuse one window number only if the
first closes, which this host never does.
