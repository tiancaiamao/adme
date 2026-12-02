#!/bin/sh
# test/tty_exec_cwd.sh — a shell command run by @/| sees the CALLER's cwd,
# not the repo root tavm needs for cwd-relative dlopen("lib/<mod>.<ext>").
#
# The fixture line checks for a marker file that exists ONLY in the foreign
# directory, so a wrong cwd cannot print CWD_OK even by accident (the header
# shows the fixture path but never that literal). Real pty + real launcher.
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

name="fixture.txt"
printf '[ -f markerFILE ] && echo CWD_OK\n' > "$d/$name"
printf 'yes\n' > "$d/markerFILE"

pty_drive --log "$d/t.log" --rows 24 --cols 160 \
  --send 'V@' --wait 'CWD_OK' --send ':q!\r' \
  --shell "cd '$d'; sh '$adme' --no-9p '$name' 2>'$d/t.err'; echo RC=\$? > '$d/rc'" \
  > "$d/drive.log" 2>&1
drive_rc=$?
say "== @ runs in caller cwd"
if [ "$drive_rc" -ne 0 ]; then
    say "FAIL pty session rc=$drive_rc"
    tail -20 "$d/drive.log"
    fail=1
elif [ "$(cat "$d/rc" 2>/dev/null)" != "RC=0" ]; then
    say "FAIL editor rc=$(cat "$d/rc" 2>/dev/null)"
    tail -20 "$d/t.err" 2>/dev/null
    fail=1
elif [ "$(grep -c 'CWD_OK' "$d/t.log" 2>/dev/null)" -lt 1 ]; then
    say "FAIL CWD_OK never appeared (child cwd is not the caller's)"
    fail=1
else
    say "PASS @ runs in caller cwd"
fi

[ "$fail" -eq 0 ] && say "PASS tty_exec_cwd"
exit "$fail"