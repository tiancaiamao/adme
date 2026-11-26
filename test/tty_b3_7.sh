#!/bin/sh
# test/tty_b3_7.sh — B3-7 bracketed paste on a real pty: input.ta decodes
# ESC[200~...ESC[201~ into Event::Paste; this case pins the editor wiring.
#   1. INSERT: a payload with `i`, `:`, newline, tab, bare ESC and UTF-8 is
#      inserted byte-for-byte (checked by :w + cmp, not by screen colour),
#      the mode stays INSERT (cursor landing is pinned by the unit test).

#   2. NORMAL: the SAME payload is inserted, not executed; a user binding on
#      `i` (win_split_h) is NOT triggered by the pasted `i`, mode stays NORMAL.
#   3. CMDLINE: a payload containing ESC lands verbatim in the command line
#      rather than acting as keys; no key binding fires.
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

d=$(mktemp -d /tmp/adme-b3-7.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
  echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
  exit 77
fi
mkdir -p "$HOME/.adme" "$d/work"

# a NORMAL binding on `i`: if pasted bytes were replayed as keys this would
# split the window ([1/2] in the header) instead of inserting text.
{
  printf '[keys.normal]\n'
  printf '"i" = { builtin = "win_split_h" }\n'
} > "$HOME/.adme/config.toml"

# ---- 1. INSERT: exact bytes on disk after :w -----------------------------
f1="$d/work/insert.txt"
printf 'AB\n' > "$f1"
printf 'i:\n\t\033Z中文\nTRAIL:AB\n' > "$d/expect1"
pty_drive --log "$d/s1.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme '$f1'; echo ADME-RC=\$? > '$d/rc1'" \
    --send 'I' --sleep 0.2 \
    --send '\e[200~i:\n\t\eZ中文\nTRAIL:\e[201~' --sleep 0.3 --wait 'TRAIL:' \
  --send '\e' --sleep 0.2 \
  --send ':w\r' --sleep 0.3 --send ':q!\r' > "$d/drive1.log" 2>&1
check $? 'pty session 1: INSERT paste + :w + quit'
cmp -s "$f1" "$d/expect1" \
  && ok 'session 1: pasted bytes (ESC/newline/tab/UTF-8/i/:) are byte-exact on disk' \
  || bad "session 1: buffer is not the verbatim paste: $(od -An -tx1 "$f1" | tr -d '\n')"
grep -aq 'INSERT' "$d/s1.log" \
  && ok 'session 1: INSERT mode kept' \
  || bad 'session 1: mode changed during paste'
rc=$(cat "$d/rc1" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 1 exits cleanly' || bad "session 1 exit: $rc"

# ---- 2. NORMAL: insert verbatim, do not execute the bound `i` ------------
f2="$d/work/normal.txt"
printf 'AB\n' > "$f2"
cp "$d/expect1" "$d/expect2"
pty_drive --log "$d/s2.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme '$f2'; echo ADME-RC=\$? > '$d/rc2'" \
  --send '\e[200~i:\n\t\eZ中文\nTRAIL:\e[201~' --sleep 0.3 --wait 'TRAIL:' \
  --send ':w\r' --sleep 0.3 --send ':q!\r' > "$d/drive2.log" 2>&1
check $? 'pty session 2: NORMAL paste + :w + quit'
cmp -s "$f2" "$d/expect2" \
  && ok 'session 2: NORMAL paste is byte-exact on disk' \
  || bad "session 2: buffer is not the verbatim paste: $(od -An -tx1 "$f2" | tr -d '\n')"
grep -aq '\[1/2\]' "$d/s2.log" \
  && bad 'session 2: pasted i triggered the win_split_h binding' \
  || ok 'session 2: pasted i did not trigger the win_split_h binding'
grep -aq 'NORMAL' "$d/s2.log" \
  && ok 'session 2: NORMAL mode kept' \
  || bad 'session 2: mode changed during paste'
rc=$(cat "$d/rc2" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 2 exits cleanly' || bad "session 2 exit: $rc"

# ---- 3. CMDLINE: payload lands in the line, ESC is not an exit key -------
f3="$d/work/cmd.txt"
printf 'AB\n' > "$f3"
pty_drive --log "$d/s3.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme '$f3'; echo ADME-RC=\$? > '$d/rc3'" \
  --send ':' --sleep 0.2 \
  --send '\e[200~i:\eZCMD-PASTE\e[201~' --sleep 0.3 --wait 'CMD-PASTE' \
  --send '\e' --sleep 0.3 --send ':q!\r' > "$d/drive3.log" 2>&1
check $? 'pty session 3: CMDLINE paste + quit'
grep -aq 'i:.*CMD-PASTE' "$d/s3.log" \
  && ok 'session 3: whole payload appears in the command line (ESC did not exit)' \
  || bad 'session 3: payload was not inserted into the command line'
grep -aq '\[1/2\]' "$d/s3.log" \
  && bad 'session 3: pasted i triggered the win_split_h binding' \
  || ok 'session 3: no key binding fired from the cmdline paste'
printf 'AB\n' > "$d/expect3"
cmp -s "$f3" "$d/expect3" \
  && ok 'session 3: document untouched' \
  || bad 'session 3: document changed by cmdline paste'
rc=$(cat "$d/rc3" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 3 exits cleanly' || bad "session 3 exit: $rc"

if [ "$fail" -eq 0 ]; then
  echo "ALL PASS: test/tty_b3_7.sh"
else
  echo "FAILURES in test/tty_b3_7.sh"
fi
exit "$fail"