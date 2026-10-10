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
if [ "$rc" -eq 0 ]; then
    echo "ALL TESTS PASS ($ran files)"
fi
exit $rc