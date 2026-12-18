#!/bin/sh
# test/tty_exec_cwd.sh — a shell command run by @/| sees the FOCUSED BUFFER's
# directory — not the repo root the launcher sits in for `app/main.tabc`/the
# compile half, and not blindly the caller's cwd (design §4.6, acme semantics).
# (The old "repo root tavm needs for cwd-relative dlopen" reason is obsolete:
# since upstream #653 tavm resolves C modules next to its own executable —
# docs/c-module.md §6.2. The assertion is unchanged.)
#   1. file buffer opened from its own directory  ⇒ cwd = the caller's cwd
#      (buffer dir == caller dir here, the pre-B3-19 contract shape);
#   2. file buffer opened from a DIFFERENT caller cwd ⇒ cwd = the file's dir;
#   3. directory view opened from a different caller cwd ⇒ cwd = the listed dir.
#
# Success markers are COMPUTED by the child (echo P"$PWD"), never literals that
# the buffer text already displays — a wrong cwd cannot print them even by
# accident. Real pty + real launcher.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

here=$(pwd)
adme="$here/scripts/adme"
d=$(mktemp -d /tmp/adme-exec-cwd.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
fail=0
say() { printf '%s\n' "$*"; }

# --- scenario 1: file in the caller's own directory ------------------------
name="fixture.txt"
printf '[ -f markerFILE ] && echo CWD_OK\n' > "$d/$name"
printf 'yes\n' > "$d/markerFILE"

pty_drive --log "$d/t1.log" --rows 24 --cols 160 \
  --send 'V@' --wait 'CWD_OK' --send ':q!\r' \
  --shell "cd '$d'; sh '$adme' --no-9p '$name' 2>'$d/t1.err'; echo RC=\$? > '$d/rc1'" \
  > "$d/drive1.log" 2>&1
drive_rc=$?
say "== @ runs in the buffer's directory (file next to caller cwd)"
if [ "$drive_rc" -ne 0 ]; then
    say "FAIL pty session rc=$drive_rc"
    tail -20 "$d/drive1.log"
    fail=1
elif [ "$(cat "$d/rc1" 2>/dev/null)" != "RC=0" ]; then
    say "FAIL editor rc=$(cat "$d/rc1" 2>/dev/null)"
    tail -20 "$d/t1.err" 2>/dev/null
    fail=1
elif [ "$(grep -c 'CWD_OK' "$d/t1.log" 2>/dev/null)" -lt 1 ]; then
    say "FAIL CWD_OK never appeared (child cwd is not the buffer's)"
    fail=1
else
    say "PASS @ runs in the buffer's directory"
fi

# --- scenario 2: file in a FOREIGN directory (caller cwd differs) ----------
proj="$d/proj"
mkdir -p "$proj"
# The child writes its pwd NEXT TO THE BUFFER FILE (relative target: the
# redirect resolves against the child's cwd, which is exactly what we assert)
# and announces completion on stdout. `exec: exit 0` is the deterministic
# sync point; the pw.out CONTENT is the real assertion — symlink-proof
# (/tmp vs /private/tmp) and never matchable against anything on screen.
printf 'pwd > pw.out\n' > "$proj/cmd.txt"

pty_drive --log "$d/t2.log" --rows 24 --cols 160 \
  --send 'V@' --wait 'exec: exit 0' --send ':q!\r' \
  --shell "cd '$d'; sh '$adme' --no-9p 'proj/cmd.txt' 2>'$d/t2.err'; echo RC=\$? > '$d/rc2'" \
  > "$d/drive2.log" 2>&1
drive_rc=$?
say "== @ follows the opened file's directory (caller cwd is elsewhere)"
if [ "$drive_rc" -ne 0 ]; then
    say "FAIL pty session rc=$drive_rc"
    tail -20 "$d/drive2.log"
    fail=1
elif [ "$(cat "$d/rc2" 2>/dev/null)" != "RC=0" ]; then
    say "FAIL editor rc=$(cat "$d/rc2" 2>/dev/null)"
    tail -20 "$d/t2.err" 2>/dev/null
    fail=1
elif [ "$(cat "$proj/pw.out" 2>/dev/null)" != "$(cd "$proj" && pwd -P)" ]; then
    say "FAIL pw.out is not the file's directory: $(cat "$proj/pw.out" 2>/dev/null)"
    fail=1
else
    say "PASS @ follows the opened file's directory"
fi

# --- scenario 3: directory view (the `adme ~/project/ai/` shape) -----------
proj2="$d/proj2"
mkdir -p "$proj2"
# The ENTRY ITSELF is the script (acme: text is the object) — so the script
# rides in the FILE NAME. Selecting the entry and pressing @ must run it with
# cwd = the listed directory; the echo announces completion on stdout while
# `pwd`'s bytes land in probe3.out — the file CONTENT is the assertion.
fn="$proj2/pwd > probe3.out; echo D\"\$PWD\""
: > "$fn"

pty_drive --log "$d/t3.log" --rows 24 --cols 160 \
  --send 'V@' --wait 'exec: exit 0' --send ':q!\r' \
  --shell "cd '$d'; sh '$adme' --no-9p 'proj2' 2>'$d/t3.err'; echo RC=\$? > '$d/rc3'" \
  > "$d/drive3.log" 2>&1
drive_rc=$?
say "== @ in a directory view runs in the listed directory"
if [ "$drive_rc" -ne 0 ]; then
    say "FAIL pty session rc=$drive_rc"
    tail -20 "$d/drive3.log"
    fail=1
elif [ "$(cat "$d/rc3" 2>/dev/null)" != "RC=0" ]; then
    say "FAIL editor rc=$(cat "$d/rc3" 2>/dev/null)"
    tail -20 "$d/t3.err" 2>/dev/null
    fail=1
elif [ "$(cat "$proj2/probe3.out" 2>/dev/null)" != "$(cd "$proj2" && pwd -P)" ]; then
    say "FAIL probe3.out is not the listed directory: $(cat "$proj2/probe3.out" 2>/dev/null)"
    fail=1
else
    say "PASS @ in a directory view runs in the listed directory"
fi

[ "$fail" -eq 0 ] && say "PASS tty_exec_cwd"
exit "$fail"