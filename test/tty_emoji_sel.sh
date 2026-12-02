#!/bin/sh
# test/tty_emoji_sel.sh — a wide BMP emoji (✅ U+2705) must not shift the
# columns that follow it: after `5l` the caret sits on the P of PASS, and `v`
# dots that P instead of the A one cell to its right.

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
d=$(mktemp -d /tmp/adme-emoji-sel.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
fail=0
say() { printf '%s\n' "$*"; }
bad() { say "FAIL $*"; fail=1; }

# bytes: "   ✅ PASS - \"hello world\" (3s)\n"; ✅ is U+2705 (e2 9c 85).
printf '   \342\234\205 PASS - "hello world" (3s)\n' > "$d/f.txt"

pty_drive --log "$d/t.log" --rows 24 --cols 120 \
  --send '5l' --sleep 0.3 \
  --send 'v' --sleep 0.3 \
  --send ':q!\r' --sleep 0.3 \
  --shell "cd '$d'; sh '$adme' --no-9p f.txt 2>'$d/t.err'; echo RC=\$? > '$d/rc'" \
  > "$d/drive.log" 2>&1
if [ $? -ne 0 ] || [ "$(cat "$d/rc" 2>/dev/null)" != "RC=0" ]; then
    bad "pty session"; tail -20 "$d/drive.log"; tail -20 "$d/t.err" 2>/dev/null
    exit 1
fi

esc=$(printf '\033')
dot="${esc}[38;2;230;210;158m${esc}[48;2;51;102;119m"

say "== caret uses the terminal's two-cell width for ✅"
# gutter width 2 + three spaces + emoji(2) + space => P is col 9.
grep -Fq "$(printf '%s[2;9H' "$esc")" "$d/t.log" \
  && say "PASS caret landed on P (column 9)" \
  || bad "caret did not land on column 9 after five l"

say "== v dots the character under the caret"
grep -Fq "${dot}P" "$d/t.log" \
  && say "PASS the P is dot-styled" \
  || bad "the P is not dot-styled"
if grep -Fq "${dot}A" "$d/t.log"; then
    bad "the A is dot-styled (one-cell width drift after ✅)"
else
    say "PASS the A is not dot-styled"
fi

[ "$fail" -eq 0 ] && say "PASS tty_emoji_sel"
exit "$fail"