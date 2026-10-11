#!/bin/sh
# test/bench_10mb.sh (spec L2 大文件压测): a 10MB file, open x10 AND save x10
# must complete, with timings printed (bench: lines). Threshold flips are
# informational only — the replay exit code stays 0; OVER values go to
# .pge/state.md Known Issues (spec: perf numbers are acceptance data, not
# stop conditions).
set -u
cd "$(dirname "$0")/.." || exit 1

fail=0
say() { printf '%s\n' "$*"; }

d=$(mktemp -d /tmp/adme-bench10.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
big="$d/big.txt"

# 10392 lines x (1008 chars + \n) = 10,485,528 bytes (~10.0MB). Pre-generated
# here: creating it inside TA would exhaust the arena (verified pre-T9).
awk 'BEGIN {
  u = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  for (i = 0; i < 10392; i++) {
    l = u
    while (length(l) < 1008) l = l u
    print substr(l, 1, 1008)
  }
}' > "$big" || exit 1
bytes=$(wc -c < "$big" | tr -d ' ')

# 10 sessions x (open + one :w save); :q! closes each session so the next
# {"open"} quiesces a dying editor (m0-keymap multi-session convention).
fx="$d/bench.jsonl"
{
  i=0
  while [ "$i" -lt 10 ]; do
    printf '{"open": "%s"}\n' "$big"
    printf '{"frame_next": true}\n'
    printf '{"in": ":w\\n"}\n'
    printf '{"frame_next": true}\n'
    printf '{"in": ":q!\\n"}\n'
    i=$((i + 1))
  done
  printf '{"exit": 0}\n'
} > "$fx"

say "== bench 10MB: open x10 + save x10 ($bytes bytes)"
t0=$(date +%s)
out=$(./scripts/adme --virtual --replay "$fx" --bench 2>&1)
rc=$?
t1=$(date +%s)

printf '%s\n' "$out" | grep '^bench:' || true
say "wall: $((t1 - t0))s"

if [ "$rc" -ne 0 ]; then
    say "FAIL bench_10mb: replay rc=$rc"
    printf '%s\n' "$out"
    fail=1
fi
nopen=$(printf '%s\n' "$out" | grep -c '^bench: open ')
if [ "$nopen" -ne 10 ]; then
    say "FAIL bench_10mb: $nopen open lines, want 10"
    fail=1
fi
if ! printf '%s\n' "$out" | grep -q '^bench: key latency over 10 keys:'; then
    say "FAIL bench_10mb: no key-latency line over 10 keys"
    fail=1
fi

[ "$fail" -eq 0 ] && say "PASS bench_10mb (10 opens + 10 saves)"
exit "$fail"