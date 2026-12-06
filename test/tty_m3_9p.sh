#!/bin/sh
# test/tty_m3_9p.sh — M3-T5 acceptance: real adme -9p + real pty + external 9p client.
#
# The pty runs the real CLI; the external client is a child of the same pty
# session so its phase markers are observable by pty_drive --wait (no fixed
# sleeps for readiness). Separately: B3-1 multi-client/ctl/CLI/xdata cases,
# A7 path/permission/failure cases, L8 disconnect fallback, signal cleanup, golden.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

if ! reason=$(pty_available); then
  echo "SKIP: $reason"
  exit 77
fi
fail=0
ok() { printf 'PASS %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }
check() { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }
d=$(mktemp -d /tmp/adme-m3t5.XXXXXX) || exit 1
trap "rm -rf \"$d/home\"; echo KEEP_DIR=$d" EXIT
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
  echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
  exit 77
fi

fixture="$d/m3t5.txt"
printf 'echo warm\necho M3RULE ping\n' > "$fixture"
fixture2="$d/b3fixture.txt"
printf 'alpha\nbeta\ngamma\n' > "$fixture2"
sock="$d/s.sock"
mkdir -p "$d/client"

# ---- main pty session -----------------------------------------------------
client_cmd="python3 test/m3_t5_client.py '$d/client' '$sock' '$d/pty.log' '$fixture2' >&2 & sh ./scripts/adme -9p='$sock' '$fixture'; echo ADME-RC=\$? > '$d/rc'"
# The rule is fed by ExecOut, so it must be triggered BEFORE any listener/arm:
# addressed `:n,n!` runs the fixture line itself (the editor's `!` takes no
# inline argument). Line 1 creates +output; line 2 emits "M3RULE ping" from
# exec. The client waits for the rule's own "m3rule-hit" line before it arms a
# Tread. jV@ then exercises only the A6 event round-trip, not the rule.

pty_drive --log "$d/pty.log" --rows 24 --cols 80 --shell "$client_cmd" \
  --wait 'ADME_9P_PATH=' \
  --send ':1,1!\r' \
  --send ':2,2!\r' --wait 'm3rule-hit' \
  --wait 'M3T5ARMED' \
  --send 'jV@' --wait 'M3T5EVENT' \
  --wait 'M3T5MULTI' \
  --wait 'M3T5CLI' \
  --wait 'M3T5XDATAARMED' \
  --send 'ggVj@' --wait 'M3T5XDATADONE' \
  --wait 'M3T5NET' \
  --wait 'M3T5DISCONNECTED' \
  --send ':q\r' > "$d/pty.drive.log" 2>&1

check $? "pty session (ready handshake + staged keys)"

grep -q 'ADME_9P_PATH=' "$d/pty.log" && ok 'stderr prints ADME_9P_PATH=' || bad 'stderr prints ADME_9P_PATH='
grep -q 'M3T5 CLIENT PASS' "$d/pty.log" && ok 'external client PASS' || bad 'external client PASS'
grep -q 'm3rule-hit' "$d/pty.log" && ok 'rule output visible in +output' || bad 'rule output visible in +output'
[ ! -e "$sock" ] && ok 'L9: socket removed on normal exit' || bad 'L9: socket removed on normal exit'
[ -f "$d/client/client.done" ] && ok 'client ran to completion' || bad 'client ran to completion'
if [ -f "$d/client/client.error" ]; then bad "client error: $(cat "$d/client/client.error")"; fi
rc=$(cat "$d/rc" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'adme exit 0' || bad "adme exit: $rc"

# ---- L8: fresh -9p session, NO client, built-in | replaces the body -------
# A new session starts in NORMAL with no standing selection and no visual
# state, so `jV` selects line 2 deterministically. The assertion is the body
# text itself, not merely the absence of an error.
l8d="$d/l8"; mkdir -p "$l8d"
l8sock="$l8d/s.sock"
pty_drive --log "$l8d/pty.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme -9p='$l8sock' '$fixture'; echo RC=\$? > '$l8d/rc'" \
  --wait 'M3RULE ping' \
  --send 'jV' \
  --send '|' --wait 'CMD' \
  --send 'tr a-z A-Z\r' --wait 'ECHO M3RULE PING' \
  --send ':q!\r' > "$l8d/drive.log" 2>&1
check $? 'L8 session (built-in | with no client)'
grep -q 'ECHO M3RULE PING' "$l8d/pty.log" && ok 'L8: built-in | really replaced the body' || bad 'L8: built-in | really replaced the body'

# ---- L1/L2/L5/L6: CLI path, stdout, failures ------------------------------
# TMO: 便携超时（macOS 无 timeout；brew coreutils 叫 gtimeout；perl alarm 兜底 ——
# alarm 跨 exec 保留，POSIX 行为）。
TMO() {
    if command -v timeout >/dev/null 2>&1; then timeout "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$@"
    else perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!"' "$@"
    fi
}

run_cli() {
  name=$1; shift
  TMO 30 "$@" </dev/null > "$d/$name.out" 2> "$d/$name.err"
  printf '%s' "$?" > "$d/$name.rc"
}

p1="$d/p1"; mkdir -p "$p1"
run_cli explicit env -u ADME_9P_PATH -u TMPDIR sh ./scripts/adme --virtual "-9p=$p1/s.sock" "$fixture"
grep -qxF "ADME_9P_PATH=$p1/s.sock" "$d/explicit.err" && ok 'L1 -9p=<path>' || bad 'L1 -9p=<path>'

p2="$d/p2"; mkdir -p "$p2"
run_cli envpath env -u TMPDIR ADME_9P_PATH="$p2/s.sock" sh ./scripts/adme --virtual -9p "$fixture"
grep -qxF "ADME_9P_PATH=$p2/s.sock" "$d/envpath.err" && ok 'L1 ADME_9P_PATH with bare -9p' || bad 'L1 ADME_9P_PATH with bare -9p'

p3="$d/p3"; mkdir -p "$p3"
run_cli tmpdir env -u ADME_9P_PATH TMPDIR="$p3" sh ./scripts/adme --virtual -9p "$fixture"
grep -qxF "ADME_9P_PATH=$p3/adme-$(cat /proc/self/stat 2>/dev/null | awk '{print $1}').sock" "$d/tmpdir.err" 2>/dev/null && ok 'L1 TMPDIR exact pid path' || {
  grep -qE "^ADME_9P_PATH=$p3/adme-[0-9]+\.sock\$" "$d/tmpdir.err" && ok 'L1 TMPDIR/adme-<pid>.sock' || bad 'L1 TMPDIR/adme-<pid>.sock'
}

run_cli fallback env -u ADME_9P_PATH -u TMPDIR sh ./scripts/adme --virtual -9p "$fixture"
grep -qE '^ADME_9P_PATH=/tmp/adme-[0-9]+-[0-9]+\.sock$' "$d/fallback.err" && ok 'L1 /tmp/<uid>-<pid> fallback' || bad 'L1 /tmp/<uid>-<pid> fallback'

# Revision A: bare -9p with a positional file must NOT swallow the filename.
p4="$d/p4"; mkdir -p "$p4"
printf 'revision A fixture\n' > "$d/foo.ta"
run_cli barefile env ADME_9P_PATH="$p4/s.sock" sh ./scripts/adme --virtual -9p "$d/foo.ta"
grep -qxF "ADME_9P_PATH=$p4/s.sock" "$d/barefile.err" && ok 'A: bare -9p + file uses configured socket path' || bad 'A: bare -9p + file uses configured socket path'
grep -q 'foo.ta' "$d/barefile.out" && ok 'A: bare -9p + file still opened foo.ta' || bad 'A: bare -9p + file still opened foo.ta'

# L2: opt-in means a bare run has no socket and no stderr path line. Use this
# same bare run as the "off" leg of the byte-for-byte stdout comparison.
p5="$d/optout"; mkdir -p "$p5"
printf ':q\n' | TMO 30 env -u ADME_9P_PATH TMPDIR="$p5" sh ./scripts/adme --virtual "$fixture" > "$d/stdout.off" 2> "$d/stdout.off.err"
! grep -q 'ADME_9P_PATH=' "$d/stdout.off.err" && ok 'A7: bare run does not request 9p (no stderr path)' || bad 'A7: bare run does not request 9p (no stderr path)'
[ -z "$(ls -A "$p5")" ] && ok 'A7: bare run creates no socket in private TMPDIR' || bad 'A7: bare run creates no socket in private TMPDIR'
printf ':q\n' | TMO 30 env -u ADME_9P_PATH sh ./scripts/adme --virtual -9p="$d/off.sock" "$fixture" > "$d/stdout.on" 2> "$d/stdout.on.err"
cmp -s "$d/stdout.off" "$d/stdout.on" && ok 'L2 stdout byte-identical with -9p on/off' || bad 'L2 stdout byte-identical with -9p on/off'


# Explicit combination rejection.
run_cli combo sh ./scripts/adme --virtual --replay test/replay/m1-pipe.jsonl -9p="$d/combo.sock"
[ "$(cat "$d/combo.rc")" = "2" ] && grep -q 'incompatible' "$d/combo.err" && ok 'flag combo explicit failure' || bad 'flag combo explicit failure'

# L5: a regular file placeholder is never deleted.
printf 'keep me\n' > "$d/placeholder"
run_cli placeholder sh ./scripts/adme --virtual "-9p=$d/placeholder" "$fixture"
[ "$(cat "$d/placeholder.rc")" != "0" ] && grep -q 'cannot listen 9p' "$d/placeholder.err" && [ -f "$d/placeholder" ] && ok 'L5 non-socket placeholder refused and preserved' || bad 'L5 non-socket placeholder refused and preserved'

# L6: stale socket is taken over (the counter assertion itself lives in m3_t1_test.ta).
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.bind(sys.argv[1]); s.close()' "$d/stale.sock"
old_ino=$(stat -f %i "$d/stale.sock" 2>/dev/null || stat -c %i "$d/stale.sock")
run_cli stale sh ./scripts/adme --virtual "-9p=$d/stale.sock" "$fixture"
new_ino=MISSING
[ -e "$d/stale.sock" ] && new_ino=$(stat -f %i "$d/stale.sock" 2>/dev/null)
[ "$(cat "$d/stale.rc")" = "0" ] && [ "$old_ino" != "$new_ino" ] && ok 'L6 stale socket taken over' || bad 'L6 stale socket taken over'
[ ! -e "$d/stale.sock" ] && ok 'L6 stale path cleaned on exit' || bad 'L6 stale path cleaned on exit'

# ---- L9 signals + revision E parked CPU ----------------------------------
start_live() {
  name=$1; markerfile=$2; pattern=$3; shift 3
  fifo="$d/$name.fifo"
  mkfifo "$fifo"
  # Start the READER first, then open the writer: opening a FIFO for write
  # before a reader exists blocks forever (the earlier hang).
  # No timeout wrapper: scripts/adme execs tavm, so $! is the VM itself and
  # stop_live signals the exact process the kernel will reap at exit.
  sh ./scripts/adme --virtual "$@" < "$fifo" > "$d/$name.out" 2> "$d/$name.err" &
  eval "${name}_pid=\$!"
  exec 9>"$fifo"
  i=0
  while [ $i -lt 200 ] && ! grep -q "$pattern" "$markerfile" 2>/dev/null; do sleep 0.05; i=$((i+1)); done
}
stop_live() {
  name=$1; sig=$2
  eval "pid=\$${name}_pid"
  kill -s "$sig" "$pid" 2>/dev/null
  # Bounded wait: SIGINT is expected to take the VM's existing quit path;
  # if it does not, fall back to KILL and let the L9 assertion go red.
  i=0
  while kill -0 "$pid" 2>/dev/null && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done
  if kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null; fi
  wait "$pid" 2>/dev/null
  exec 9>&-
}
cpu_time() {
  ps -o time= -p "$1" 2>/dev/null | awk '{ if ($1 ~ /:/) { split($1,a,":"); print a[1]*60+a[2] } else print $1 }'
}
# L9: the VM's existing stop path reaches process exit; atexit then removes
# only the inode this process bound. We install NO new signal handler.
start_live sigint "$d/sigint.err" 'ADME_9P_PATH=' "-9p=$d/sigint.sock" "$fixture"
stop_live sigint INT
[ ! -e "$d/sigint.sock" ] && ok 'L9 SIGINT removes our socket via existing quit path' || bad 'L9 SIGINT removes our socket via existing quit path'

start_live sigterm "$d/sigterm.err" 'ADME_9P_PATH=' "-9p=$d/sigterm.sock" "$fixture"
stop_live sigterm TERM
[ ! -e "$d/sigterm.sock" ] && ok 'L9 SIGTERM removes our socket via existing quit path' || bad 'L9 SIGTERM removes our socket via existing quit path'

# L9-3: a late atexit from the OLD process must not delete a successor's
# socket. Rename the old socket aside, bind a live successor at the same path,
# then stop the old VM and prove the successor is still there and serving.
s9="$d/takeover.sock"
start_live takeover "$d/takeover.err" 'ADME_9P_PATH=' "-9p=$s9" "$fixture"
old_ino=$(stat -f %i "$s9" 2>/dev/null || stat -c %i "$s9")
mv "$s9" "$d/takeover.old"
python3 -c 'import os,signal,socket,sys; s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.bind(sys.argv[1]); s.listen(16); os.chmod(sys.argv[1],0o600); open(sys.argv[2],"w").write("READY"); signal.pause()' \
  "$s9" "$d/takeover.ready" 2> "$d/takeover.helper.err" &
helper_pid=$!
i=0
while [ ! -f "$d/takeover.ready" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done
new_ino=$(stat -f %i "$s9" 2>/dev/null || stat -c %i "$s9")
stop_live takeover INT
now_ino=MISSING
[ -e "$s9" ] && now_ino=$(stat -f %i "$s9" 2>/dev/null || stat -c %i "$s9")
serves=no
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.connect(sys.argv[1]); s.close()' "$s9" 2>/dev/null && serves=yes
[ "$old_ino" != "$new_ino" ] && [ "$now_ino" = "$new_ino" ] && [ "$serves" = yes ] \
  && ok 'L9-3: old exit leaves successor socket intact and serving' \
  || bad "L9-3: old=$old_ino new=$new_ino now=$now_ino serves=$serves"
kill "$helper_pid" 2>/dev/null
wait "$helper_pid" 2>/dev/null

start_live parked "$d/parked.err" 'ADME_9P_PATH=' "-9p=$d/parked.sock" "$fixture"

c0=$(cpu_time "$parked_pid")
sleep 2
c1=$(cpu_time "$parked_pid")
delta=$(awk -v a="$c0" -v b="$c1" 'BEGIN { printf "%.3f", b-a }')
stop_live parked TERM
awk -v v="$delta" 'BEGIN { exit !(v < 0.10) }'
check $? "E: idle CPU with -9p on ~2s (delta=${delta}s)"

start_live no9p "$d/no9p.out" 'NORMAL' "$fixture"
n0=$(cpu_time "$no9p_pid")
sleep 2
n1=$(cpu_time "$no9p_pid")
ndelta=$(awk -v a="$n0" -v b="$n1" 'BEGIN { printf "%.3f", b-a }')
stop_live no9p TERM
awk -v v="$ndelta" 'BEGIN { exit !(v < 0.10) }'
check $? "E: idle CPU with -9p off ~2s (delta=${ndelta}s)"

# ---- L10 golden bytes -----------------------------------------------------
make test_golden > "$d/golden.log" 2>&1
check $? 'L10 make test_golden'
count=0
badgolden=0
authorized=0
ESC=$(printf '\033')
for f in $(git ls-tree -r --name-only HEAD test/golden | grep '\.txt$'); do
  count=$((count+1))
  case "$f" in
    test/golden/ansi_insert.txt|test/golden/ansi_plain.txt|test/golden/ansi_styles.txt|test/golden/cmdline.txt)
      # C1 authorizes exactly these four golden changes: three ANSI frames
      # (SGR bytes only) and one dump token (err -> error). Strip ONLY SGR
      # from both sides — CUP/2K and every other byte must still match HEAD.
      if [ "$f" = test/golden/cmdline.txt ]; then
        cur=$(cat "$f")
        want=$(git show "HEAD:$f" | sed 's/:err$/:error/')
        if [ "$cur" = "$want" ]; then authorized=$((authorized+1)); else badgolden=$((badgolden+1)); fi
      else
        sed "s/${ESC}\[[0-9;]*m//g" "$f" > "$d/g.cur"
        git show "HEAD:$f" | sed "s/${ESC}\[[0-9;]*m//g" > "$d/g.head"
        if cmp -s "$d/g.cur" "$d/g.head"; then authorized=$((authorized+1)); else badgolden=$((badgolden+1)); fi
      fi
      ;;
    *)
      cur=$(shasum -a 256 "$f" | awk '{print $1}')
      want=$(git show "HEAD:$f" | shasum -a 256 | awk '{print $1}')
      [ "$cur" = "$want" ] || badgolden=$((badgolden+1))
      ;;
  esac
done
[ "$count" -eq 13 ] && [ "$authorized" -eq 4 ] && [ "$badgolden" -eq 0 ] && \
    ok "L10 13 goldens: 9 sha256 unchanged, 4 C1-authorized changes" || \
    bad "L10 golden audit (count=$count authorized=$authorized bad=$badgolden)"

if [ "$fail" -eq 0 ]; then
  echo "PASS tty_m3_9p"
else
  echo "FAIL tty_m3_9p"
fi
exit "$fail"