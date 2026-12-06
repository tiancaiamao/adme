#!/bin/sh
# test/bench_output_alloc.sh — reproducible "per chunk GC account" probe for B3-4.
#
# It drives the REAL app/exec.ta with `seq 1 N` and receives every ExecOut
# chunk while keeping only byte/chunk counters (test/output_gc_probe.ta).
# Two modes:
#
#   sh test/bench_output_alloc.sh [N]            # default arena, prints the account
#   sh test/bench_output_alloc.sh [N] [HEAP]     # fixed per-actor arena (bytes)
#
# With a small HEAP, a producer that keeps one chunk string alive per frame
# dies in the exec actor ("pid 1") with a linear heap/stack; a producer whose
# chunks become garbage after each send stays green. That is the RED/GREEN
# signal used before and after the B3-4 fix. No editor/renderer is involved,
# so the number isolates the exec→editor chunk producer.
#
# Style follows test/bench_10mb.sh: run from the repo root, no build inside
# the script, raw output is the evidence.
set -u
cd "$(dirname "$0")/.." || exit 1
TA=${TA:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)/tinyactor}
N=${1:-1000000}
HEAP=${2:-}
bytes=$(seq 1 "$N" | wc -c | tr -d ' ')

if [ -n "$HEAP" ]; then
  TA_ACTOR_HEAP="$HEAP" TA_COMPILE_HEAP=268435456 \
    "$TA" run test/output_gc_probe.ta "$N" "$bytes"
else
  TA_COMPILE_HEAP=268435456 "$TA" run test/output_gc_probe.ta "$N" "$bytes"
fi