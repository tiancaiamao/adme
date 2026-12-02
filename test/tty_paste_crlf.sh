#!/bin/sh
# test/tty_paste_crlf.sh — a terminal paste sends Enter as CR (often CRLF).
# The decoder must turn that into real LF text so line numbers and the caret
# land where the pasted lines actually are, and :w writes real newlines.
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
d=$(mktemp -d /tmp/adme-paste-crlf.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
fail=0
say() { printf '%s\n' "$*"; }
bad() { say "FAIL $*"; fail=1; }

: > "$d/paste.txt"

pty_drive --log "$d/t.log" --rows 24 --cols 120 \
  --send '\e[200~aaa\rbbb\rccc\e[201~' --wait '3 ccc' \
  --send ':w\r' --sleep 0.3 --send ':q!\r' \
  --shell "cd '$d'; sh '$adme' --no-9p paste.txt 2>'$d/t.err'; echo RC=\$? > '$d/rc'" \
  > "$d/drive.log" 2>&1
if [ $? -ne 0 ] || [ "$(cat "$d/rc" 2>/dev/null)" != "RC=0" ]; then
    bad "pty session"; tail -20 "$d/drive.log"; tail -20 "$d/t.err" 2>/dev/null
    exit 1
fi

say "== paste CR becomes LF on disk"
if [ "$(od -An -tx1 "$d/paste.txt" | tr -d ' \n')" = "6161610a6262620a636363" ]; then
    say "PASS saved bytes are aaa/bbb/ccc with LF"
else
    bad "saved bytes: $(od -An -tx1c "$d/paste.txt" | tr '\n' ' ')"
fi

say "== gutter line numbers follow the pasted lines"
for row in '1 aaa' '2 bbb' '3 ccc'; do
    grep -q "$row" "$d/t.log" || bad "missing gutter row '$row'"
done
# caret after the paste: gutter "3 " + "ccc" = row 4, column 6 (1-based).
grep -Fq "$(printf '\033[4;6H')" "$d/t.log" || bad "caret did not land after line 3"

[ "$fail" -eq 0 ] && say "PASS tty_paste_crlf"
exit "$fail"