#!/bin/sh
# test/bench_output_rss.sh — B3-4 acceptance: peak RSS for +output, 3 tiers.
#
# Feeds `seq 1 N` through the real editor (V then @) inside an ISOLATED tmux
# session, samples the sum of RSS over the whole pane's process tree every 2s,
# and prints baseline / PEAK / settle for each tier. No `make` or other heavy
# process should run concurrently — measure on a quiet machine.
#
# Usage:
#   TM='tmux -L output-rss' sh test/bench_output_rss.sh [N ...]
#   SAMPLES=25 TM='tmux -L output-rss' sh test/bench_output_rss.sh
#
# Defaults: 200000 900000 3000000, 20 samples (40s window per tier).
# Run this script itself under tmux when the three tiers exceed the shell
# timeout; the script's own session is separate from the outer one.
set -u
cd "$(dirname "$0")/.." || exit 1
TM=${TM:-"tmux -L output-rss"}
TIERS=${*:-"200000 900000 3000000"}
SAMPLES=${SAMPLES:-20}
INTERVAL=${INTERVAL:-2}
SRC=/tmp/adme-bench-output-rss.txt
SESSION="adme-rss-$$"

# Sum RSS (KiB) of the pane's process tree (shell + tavm + sh + seq).
rss_tree() {
  root=$($TM list-panes -t "$SESSION" -F '#{pane_pid}' 2>/dev/null) || { echo 0; return; }
  ps -eo pid,ppid,rss | awk -v r="$root" '
    { ppid[$1]=$2; rss[$1]=$3 }
    END {
      if (r == "") { print 0; exit }
      q[1]=r; n=1; total=0; split("", visited)
      while (n > 0) {
        p=q[n]; n=n-1
        if ((p in ppid) && !(p in visited)) {
          visited[p]=1; total += rss[p]
          for (k in ppid) if (ppid[k]==p) { n=n+1; q[n]=k }
        }
      }
      print total
    }'
}

cleanup() {
  $TM kill-session -t "$SESSION" >/dev/null 2>&1 || true
  rm -f "$SRC"
}
trap cleanup EXIT INT TERM

printf 'TIERS=%s SAMPLES=%s INTERVAL=%ss TM=%s\n' "$TIERS" "$SAMPLES" "$INTERVAL" "$TM"
for n in $TIERS; do
  printf 'seq 1 %s\n' "$n" > "$SRC"
  bytes=$(seq 1 "$n" | wc -c | tr -d ' ')

  $TM new-session -d -s "$SESSION" -x 100 -y 30 \
    "cd $PWD && ./scripts/adme $SRC; exec sh"
  sleep 4
  base=$(rss_tree)
  start=$(date +%s)
  $TM send-keys -t "$SESSION" 'V' '@'

  peak=$base
  peak_at=0
  settle=0
  stable=0
  limit=0
  i=0
  while [ "$i" -lt "$SAMPLES" ]; do
    sleep "$INTERVAL"
    rss=$(rss_tree)
    now=$(date +%s)
    i=$((i + 1))
    if [ "$rss" -gt "$peak" ]; then
      peak=$rss
      peak_at=$now
      stable=0
      limit=0
    fi
    # "掉头" = peak dropped by max(10%, 2 MiB) and stayed there 3 samples.
    if [ "$peak_at" -gt 0 ] && [ "$limit" -eq 0 ]; then
      drop=$(((peak - base) / 10))
      if [ "$drop" -lt 2048 ]; then drop=2048; fi
      limit=$((peak - drop))
    fi
    if [ "$limit" -gt 0 ] && [ "$rss" -le "$limit" ]; then
      stable=$((stable + 1))
      if [ "$stable" -ge 3 ] && [ "$settle" -eq 0 ]; then settle=$((now - peak_at)); fi
    else
      stable=0
    fi
  done

  if [ "$peak_at" -eq 0 ]; then peak_at=$start; fi
  printf 'RSS n=%s bytes=%s baseline=%s KiB PEAK=%s KiB (t+%ss) settle=%s last=%s KiB\n' \
    "$n" "$bytes" "$base" "$peak" "$((peak_at - start))" "$settle" "$rss"
  $TM kill-session -t "$SESSION" >/dev/null 2>&1 || true
done