#!/bin/sh
# test/run_all.sh — run every TA test in test/*_test.ta.
#
# Later P1 tasks append their *_test.ta files here (this runner picks them
# up automatically). A test passes iff it exits 0 AND prints a bare PASS
# line (tinyactor harness convention: FAIL detail lines never hide behind
# a zero exit). Run from anywhere; resolves to the project root.
#
# Override the tinyactor CLI with TINYACTOR=/path/to/tinyactor if needed.
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 1
TINYACTOR="${TINYACTOR:-$HOME/project/tinyactor/tinyactor}"
if [ ! -x "$TINYACTOR" ]; then
    echo "error: tinyactor not found: $TINYACTOR" >&2
    exit 1
fi

rc=0
ran=0
for t in test/*_test.ta; do
    [ -f "$t" ] || continue
    ran=$((ran + 1))
    echo "== $t"
    out=$("$TINYACTOR" run "$t" 2>&1)
    status=$?
    printf '%s\n' "$out"
    if [ "$status" -ne 0 ]; then
        echo "FAIL $t (exit $status)"
        rc=1
    elif ! printf '%s\n' "$out" | grep -q '^PASS$'; then
        echo "FAIL $t (no PASS line)"
        rc=1
    fi
done

if [ "$ran" -eq 0 ]; then
    echo "error: no test/*_test.ta files found" >&2
    exit 1
fi

# ---- P1-T9 (spec L2): replay fixtures + bench entries --------------------
# Every fixture runs in plain mode; bench-1mb additionally runs with --bench
# (spec L2 performance verify); bench_10mb.sh is the 10MB stress entry.
echo "== test/replay fixtures (plain)"
for f in test/replay/*.jsonl; do
    [ -f "$f" ] || continue
    echo "== $f"
    if ! ./scripts/adme --virtual --replay "$f"; then
        echo "FAIL $f"
        rc=1
    fi
done

echo "== bench-1mb.jsonl --bench"
if ! ./scripts/adme --virtual --replay test/replay/bench-1mb.jsonl --bench; then
    echo "FAIL bench-1mb.jsonl --bench"
    rc=1
fi

echo "== test/bench_10mb.sh"
if ! sh test/bench_10mb.sh; then
    echo "FAIL test/bench_10mb.sh"
    rc=1
fi

echo "== test/tty_frame.sh"
if ! sh test/tty_frame.sh; then
    echo "FAIL test/tty_frame.sh"
    rc=1
fi

# B1: a REAL tty must receive the WHOLE frame. tty_frame.sh's fixture is tiny
# (frame <1KB) so it never fills the ~1KB pty output queue; these two squeeze
# exactly that path — the full 24x80 transcript invariants (tail CUP+?25h,
# hide/show balance, every row drawn) and the frame-bytes oracle
# (--virtual(collect) == real tty byte for byte).
echo "== test/tty_frame_full.sh"
if ! sh test/tty_frame_full.sh; then
    echo "FAIL test/tty_frame_full.sh"
    rc=1
fi

echo "== test/frame_bytes_oracle.sh"
if ! sh test/frame_bytes_oracle.sh; then
    echo "FAIL test/frame_bytes_oracle.sh"
    rc=1
fi

# B2: tab rendering. A tab-indented file (the repo's own Makefile) must reach
# the terminal with every tab EXPANDED at the 8-column stops, and the caret
# CUP column must be 1 + the expanded display width before the caret — on a
# real pty, byte-identical to the --virtual(collect) sink. Exits 77 when no
# pty is available; that is reported as FAIL on purpose (an unverified part
# must never look green — same convention as tty_frame.sh).
echo "== test/tty_tab_frame.sh"
sh test/tty_tab_frame.sh
st=$?
if [ "$st" -eq 77 ]; then
    echo "FAIL test/tty_tab_frame.sh (SKIP: real-tty half not run — see above)"
    rc=1
elif [ "$st" -ne 0 ]; then
    echo "FAIL test/tty_tab_frame.sh"
    rc=1
fi


# R3-FIX1: real-TUI (app/main.ta open_and_go) open -> u -> :w byte check.
# The script exits 77 when its real-tty half could not run (no pty): that is
# reported as FAIL here on purpose — an unverified part must never look green
# (same convention as tty_frame.sh, which also needs a pty).
echo "== test/tty_u_after_open.sh"
sh test/tty_u_after_open.sh
st=$?
if [ "$st" -eq 77 ]; then
    echo "FAIL test/tty_u_after_open.sh (SKIP: real-tty half not run — see above)"
    rc=1
elif [ "$st" -ne 0 ]; then
    echo "FAIL test/tty_u_after_open.sh"
    rc=1
fi

if [ "$rc" -eq 0 ]; then
    echo "ALL TESTS PASS ($ran files)"
fi
exit $rc