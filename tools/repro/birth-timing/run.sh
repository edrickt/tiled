#!/bin/bash
# Birth-timing harness runner.
#
# Runs three live phases against the dev build and prints a summary:
#
#   phase 1  baseline births: dev tiled + birth-host + on-screen poller +
#            read-only AX probe. Measures orderFront -> first on-screen
#            sighting, first bounds vs the host frame, orderFront -> quarter,
#            notification -> probe done, per-call read costs, and tiled's own
#            birth path from its TILED_DEBUG log.
#   phase 2  simulated write-first path: dev tiled NOT running; the AX probe
#            plays the proposed gateway (read the frame once, then write the
#            quarter immediately). Alternates sequential reads vs
#            CopyMultipleAttributeValues, and position+size pair vs size-only
#            write. Reports notification -> write done and its tail.
#   phase 3  tile (⌥⇧U) then evict/untile (⌥⇧⌫) while polling bounds: does the
#            untile land in one on-screen change or pass an intermediate
#            frame?
#   phase 4  optional (RUN_TILED_HOST=1): one birth in a host app that already
#            owns a managed, tiled window (tile window 1, then birth window 2);
#            confirms the direct route still fires.
#
# Usage: tools/repro/birth-timing/run.sh [label]
#
# Environment:
#   TILED_BIN    tiled binary to exercise; defaults to the current tree's
#                .build/debug/tiled. Point this at a pristine-worktree build
#                for baseline numbers.
#   SKIP_BUILD=1 do not run `swift build` in this tree (when TILED_BIN was
#                built elsewhere).
#   RUN_TILED_HOST=1  also run phase 4 (after-only probe).
#   TILED_DEBUG_OFF=1 run tiled without TILED_DEBUG (no pre-write NSLogs);
#                phase 1 still measures the on-screen metric, but there are
#                no birth-route lines in the log.
#   PHASES="1 2 3"    which phases to run (space-separated); phase 4 is
#                controlled by RUN_TILED_HOST.
#   SKIP_TOOLS=1  reuse the already-built harness binaries.
#   SKIP_AX_PROBE=1  phase 1 runs tiled + host + poller only, with no AX
#                probe: Tiled's birth path then measures without the probe's
#                own AX reads competing with Tiled's write for the app's AX
#                server. The probe-free run is the clean write-timing number.
#
# Output: .scratch/birth-immediate/runs/<timestamp>-<label>/ with per-phase
# logs and summary.txt (also printed). Exit code 1 when a phase produced too
# little data.
set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HARNESS_DIR/../../.." && pwd)"
LABEL="${1:-run}"
TILED_BIN="${TILED_BIN:-$REPO_ROOT/.build/debug/tiled}"
RUN_TILED_HOST="${RUN_TILED_HOST:-0}"
PHASES="${PHASES:-1 2 3}"
TILED_DEBUG_OFF="${TILED_DEBUG_OFF:-0}"
if [[ "$TILED_DEBUG_OFF" == "1" ]]; then
    TILED_DEBUG_VALUE=0
else
    TILED_DEBUG_VALUE=1
fi
has_phase() { [[ " $PHASES " == *" $1 "* ]]; }
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="$REPO_ROOT/.scratch/birth-immediate/runs/$STAMP-$LABEL"
BUILD="$HARNESS_DIR/build"
mkdir -p "$OUT/phase1" "$OUT/phase2" "$OUT/phase3" "$BUILD"

PIDS=()
cleanup() {
    trap - EXIT INT TERM
    for pid in "${PIDS[@]:-}"; do
        [[ -n "${pid:-}" ]] && kill "$pid" 2>/dev/null || true
    done
    sleep 0.3
    for pid in "${PIDS[@]:-}"; do
        [[ -n "${pid:-}" ]] && kill -9 "$pid" 2>/dev/null || true
    done
    pkill -x birth-host 2>/dev/null || true
    pkill -x onscreen-poller 2>/dev/null || true
    pkill -x ax-birth-probe 2>/dev/null || true
    pkill -x untile-driver 2>/dev/null || true
    pkill -f '\.build/debug/tiled' 2>/dev/null || true
    wait 2>/dev/null || true
}
trap cleanup EXIT INT TERM

wait_for_line() { # file pattern timeout-seconds
    local file="$1" pattern="$2" timeout="${3:-10}"
    local deadline=$((SECONDS + timeout))
    while ((SECONDS < deadline)); do
        grep -qE "$pattern" "$file" 2>/dev/null && return 0
        sleep 0.05
    done
    return 1
}

wait_for_file_line() { # pattern timeout
    wait_for_line "$1" "$2" "${3:-10}"
}

kill_pid() {
    local pid="$1"
    [[ -n "${pid:-}" ]] || return 0
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

last_birth_window() { # host log -> "seq num"
    awk '/afterOrder/ {
        seq=""; num="";
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^seq=/) { seq = substr($i, 5) }
            if ($i ~ /^num=/) { num = substr($i, 5) }
        }
        last = seq " " num
    } END { print last }' "$1"
}

# ---------------------------------------------------------------------------
# Guards and build
# ---------------------------------------------------------------------------

if pgrep -x Tiled >/dev/null; then
    echo "FATAL: installed /Applications/Tiled.app is running; quit it first." >&2
    exit 3
fi
if [[ ! -x "$TILED_BIN" ]]; then
    echo "FATAL: tiled binary not found/executable: $TILED_BIN" >&2
    exit 3
fi

# Stale processes from a previous interrupted run would share the global
# hotkeys and make every measurement wrong.
pkill -x birth-host 2>/dev/null || true
pkill -x onscreen-poller 2>/dev/null || true
pkill -x ax-birth-probe 2>/dev/null || true
pkill -x untile-driver 2>/dev/null || true
pkill -f '\.build/debug/tiled' 2>/dev/null || true
sleep 0.3

echo "==> tiled binary: $TILED_BIN"
echo "==> doctor"
"$REPO_ROOT/scripts/doctor.sh" >"$OUT/doctor.txt" 2>&1 || {
    echo "FATAL: scripts/doctor.sh failed; see $OUT/doctor.txt" >&2
    exit 3
}

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
    echo "==> swift build (current tree)"
    (cd "$REPO_ROOT" && swift build) || exit 1
else
    echo "==> swift build skipped (SKIP_BUILD=1)"
fi

if [[ "${SKIP_TOOLS:-0}" == "1" ]]; then
    echo "==> reusing harness tools (SKIP_TOOLS=1)"
else
echo "==> compiling harness tools"
swiftc -O -swift-version 5 -o "$BUILD/birth-host" "$HARNESS_DIR/birth-host.swift" \
    -framework AppKit || exit 1
swiftc -O -swift-version 5 -o "$BUILD/onscreen-poller" "$HARNESS_DIR/onscreen-poller.swift" \
    -framework CoreGraphics || exit 1
swiftc -O -swift-version 5 -o "$BUILD/ax-birth-probe" "$HARNESS_DIR/ax-probe/main.swift" \
    "$HARNESS_DIR/ax-probe/core.swift" \
    -framework AppKit -framework ApplicationServices || exit 1
swiftc -O -swift-version 5 -o "$BUILD/untile-driver" "$HARNESS_DIR/untile-driver.swift" \
    -framework AppKit -framework ApplicationServices || exit 1
fi

cd "$REPO_ROOT"

# ---------------------------------------------------------------------------
# Phase 1: baseline births (dev tiled + read-only AX probe)
# ---------------------------------------------------------------------------

if has_phase 1; then
echo "==> phase 1: births (tiled, TILED_DEBUG=1, read-only AX probe)"
env TILED_DEBUG="$TILED_DEBUG_VALUE" "$TILED_BIN" >"$OUT/phase1/tiled.stdout" 2>"$OUT/phase1/tiled.log" &
TILED1=$!
PIDS+=("$TILED1")
sleep 3

WINDOW_COUNT=10 WINDOW_DELAY=3 WINDOW_INTERVAL=1.2 \
    "$BUILD/birth-host" >"$OUT/phase1/host.out" 2>"$OUT/phase1/host.log" &
HOST1=$!
PIDS+=("$HOST1")
sleep 0.3
"$BUILD/onscreen-poller" "$HOST1" 22 >"$OUT/phase1/poller.log" 2>&1 &
POLL1=$!
PIDS+=("$POLL1")
if [[ "${SKIP_AX_PROBE:-0}" == "1" ]]; then
    echo "    phase 1 AX probe skipped (SKIP_AX_PROBE=1): Tiled's write is not contended"
else
    "$BUILD/ax-birth-probe" "$HOST1" 22 read >"$OUT/phase1/ax.log" 2>&1 &
    PROBE1=$!
    PIDS+=("$PROBE1")
    wait_for_line "$OUT/phase1/ax.log" '^AXPROBE ready' 8 \
        || echo "WARN: phase 1 AX probe did not become ready" >&2
fi
wait_for_line "$OUT/phase1/host.log" '^HOST birthsDone' 30 \
    || echo "WARN: phase 1 births did not complete" >&2
sleep 1.0
kill_pid "${PROBE1:-}"
kill_pid "$POLL1"
kill_pid "$HOST1"
kill_pid "$TILED1"
sleep 0.5

PHASE1_BIRTHS="$(grep -c 'AXBIRTH' "$OUT/phase1/ax.log" 2>/dev/null || true)"
echo "    phase 1 births observed by probe: ${PHASE1_BIRTHS:-0}"
else
PHASE1_BIRTHS=0
fi

# ---------------------------------------------------------------------------
# Phase 2: simulated write-first path (dev tiled absent)
# ---------------------------------------------------------------------------

if has_phase 2; then
echo "==> phase 2: simulated write-first path (no tiled; probe reads once then writes)"
if pgrep -f '\.build/debug/tiled' >/dev/null; then
    echo "FATAL: dev tiled still running before phase 2" >&2
    exit 1
fi
WINDOW_COUNT=16 WINDOW_DELAY=3 WINDOW_INTERVAL=0.9 \
    "$BUILD/birth-host" >"$OUT/phase2/host.out" 2>"$OUT/phase2/host.log" &
HOST2=$!
PIDS+=("$HOST2")
sleep 0.3
"$BUILD/onscreen-poller" "$HOST2" 24 >"$OUT/phase2/poller.log" 2>&1 &
POLL2=$!
PIDS+=("$POLL2")
"$BUILD/ax-birth-probe" "$HOST2" 24 fastpath >"$OUT/phase2/ax.log" 2>&1 &
PROBE2=$!
PIDS+=("$PROBE2")
wait_for_line "$OUT/phase2/ax.log" '^AXPROBE ready' 8 \
    || echo "WARN: phase 2 AX probe did not become ready" >&2
wait_for_line "$OUT/phase2/host.log" '^HOST birthsDone' 35 \
    || echo "WARN: phase 2 births did not complete" >&2
sleep 1.0
kill_pid "$PROBE2"
kill_pid "$POLL2"
kill_pid "$HOST2"
sleep 0.5

PHASE2_BIRTHS="$(grep -c 'AXBIRTH mode=fast' "$OUT/phase2/ax.log" 2>/dev/null || true)"
echo "    phase 2 births observed by probe: ${PHASE2_BIRTHS:-0}"
else
PHASE2_BIRTHS=0
fi

# ---------------------------------------------------------------------------
# Phase 3: tile then evict/untile
# ---------------------------------------------------------------------------

if has_phase 3; then
echo "==> phase 3: tile (⌥⇧U) then evict/untile (⌥⇧⌫)"
env TILED_DEBUG="$TILED_DEBUG_VALUE" "$TILED_BIN" >"$OUT/phase3/tiled.stdout" 2>"$OUT/phase3/tiled.log" &
TILED3=$!
PIDS+=("$TILED3")
sleep 3
WINDOW_COUNT=2 WINDOW_DELAY=2.5 WINDOW_INTERVAL=0.8 \
    "$BUILD/birth-host" >"$OUT/phase3/host.out" 2>"$OUT/phase3/host.log" &
HOST3=$!
PIDS+=("$HOST3")
wait_for_line "$OUT/phase3/host.log" '^HOST birthsDone' 20 \
    || echo "WARN: phase 3 births did not complete" >&2
sleep 1.5

read -r LAST_SEQ LAST_NUM <<<"$(last_birth_window "$OUT/phase3/host.log")"
if [[ -z "${LAST_NUM:-}" ]]; then
    echo "WARN: no phase 3 host window found; skipping untile leg" >&2
else
    echo "    target window: BIRTH-$LAST_SEQ (num=$LAST_NUM)"
    "$BUILD/onscreen-poller" "$HOST3" 15 >"$OUT/phase3/poller.log" 2>&1 &
    POLL3=$!
    PIDS+=("$POLL3")
    sleep 0.4
    "$BUILD/untile-driver" "$HOST3" "$LAST_NUM" "BIRTH-$LAST_SEQ" \
        >"$OUT/phase3/driver.log" 2>&1 \
        || echo "WARN: untile driver failed" >&2
    sleep 1.0
    kill_pid "$POLL3"
fi
kill_pid "$HOST3"
kill_pid "$TILED3"
sleep 0.5
fi

# ---------------------------------------------------------------------------
# Phase 4 (optional): birth in an app that already owns a tiled window
# ---------------------------------------------------------------------------

if [[ "$RUN_TILED_HOST" == "1" ]]; then
    mkdir -p "$OUT/phase4"
    echo "==> phase 4: birth in a host app that already owns a tiled window"
    env TILED_DEBUG="$TILED_DEBUG_VALUE" "$TILED_BIN" >"$OUT/phase4/tiled.stdout" 2>"$OUT/phase4/tiled.log" &
    TILED4=$!
    PIDS+=("$TILED4")
    sleep 3
    WINDOW_COUNT=2 WINDOW_DELAY=3 WINDOW_INTERVAL=5 WINDOW_STAGGER_X=80 \
        "$BUILD/birth-host" >"$OUT/phase4/host.out" 2>"$OUT/phase4/host.log" &
    HOST4=$!
    PIDS+=("$HOST4")
    sleep 0.3
    "$BUILD/onscreen-poller" "$HOST4" 16 >"$OUT/phase4/poller.log" 2>&1 &
    POLL4=$!
    PIDS+=("$POLL4")
    if [[ "${SKIP_AX_PROBE:-0}" == "1" ]]; then
        echo "    phase 4 AX probe skipped (SKIP_AX_PROBE=1): Tiled's write is not contended"
        PROBE4=""
    else
    "$BUILD/ax-birth-probe" "$HOST4" 16 read >"$OUT/phase4/ax.log" 2>&1 &
    PROBE4=$!
    PIDS+=("$PROBE4")
    wait_for_line "$OUT/phase4/ax.log" '^AXPROBE ready' 8 \
        || echo "WARN: phase 4 AX probe did not become ready" >&2
    fi
    wait_for_line "$OUT/phase4/host.log" 'afterOrder' 10 \
        || echo "WARN: phase 4 first window did not appear" >&2
    read -r FIRST_SEQ FIRST_NUM <<<"$(last_birth_window "$OUT/phase4/host.log")"
    sleep 0.4
    if [[ -n "${FIRST_NUM:-}" ]]; then
        UNTILE_SKIP_UNTILE=1 UNTILE_PRE_RESIZE=1 \
            "$BUILD/untile-driver" "$HOST4" "$FIRST_NUM" "BIRTH-$FIRST_SEQ" \
            >"$OUT/phase4/driver.log" 2>&1 \
            || echo "WARN: phase 4 tile driver failed" >&2
    fi
    wait_for_line "$OUT/phase4/host.log" '^HOST birthsDone' 20 \
        || echo "WARN: phase 4 births did not complete" >&2
    sleep 1.0
    kill_pid "${PROBE4:-}"
    kill_pid "$POLL4"
    kill_pid "$HOST4"
    kill_pid "$TILED4"
fi

# ---------------------------------------------------------------------------
# Meta + summary
# ---------------------------------------------------------------------------

{
    echo "label=$LABEL"
    echo "date=$(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "repo=$REPO_ROOT"
    echo "tiled_bin=$TILED_BIN"
    TILED_TREE="$(git -C "$(dirname "$(dirname "$(dirname "$TILED_BIN")")")" rev-parse --show-toplevel 2>/dev/null || echo '?')"
    echo "tiled_tree=$TILED_TREE"
    echo "tiled_tree_head=$(git -C "$TILED_TREE" rev-parse --short HEAD 2>/dev/null || echo '?')"
    echo "tiled_tree_dirty=$(git -C "$TILED_TREE" status --porcelain Sources 2>/dev/null | wc -l | tr -d ' ')"
    echo "git_head=$(git rev-parse --short HEAD 2>/dev/null || echo '?')"
    echo "sources_dirty=$(git status --porcelain Sources 2>/dev/null | wc -l | tr -d ' ')"
    echo "harness=$HARNESS_DIR"
    echo "phase1_probe_births=${PHASE1_BIRTHS:-0}"
    echo "phase2_probe_births=${PHASE2_BIRTHS:-0}"
    echo "run_tiled_host=$RUN_TILED_HOST"
    echo "phases=$PHASES"
    echo "tiled_debug_off=$TILED_DEBUG_OFF"
    echo "ax_probe_skipped=${SKIP_AX_PROBE:-0}"
} >"$OUT/meta.txt"

echo
echo "==> summary"
python3 "$HARNESS_DIR/analyze.py" "$OUT"
RESULT=$?

echo
echo "run dir:  $OUT"
echo "summary:  $OUT/summary.txt"
if has_phase 1 && [[ "${PHASE1_BIRTHS:-0}" -lt 5 ]]; then
    echo "WARN: fewer than 5 phase 1 births; rerun before trusting the numbers" >&2
    exit 1
fi
exit "$RESULT"
