#!/bin/sh
# test/tty_b3_5.sh — B3-5 acceptance on a real pty: [keys.normal] gains the
# `builtin` verb, so a user binding moves a built-in action onto another key.
# The pure grammar (three verbs / exclusivity / bad value) is covered by
# test/keyscfg_test.ta; what a pty pins down here: the REAL editor applies a
# user builtin binding (SPC p = plumb) with the same open semantics as the
# default key, and the default keys (K) keep working untouched.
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

d=$(mktemp -d /tmp/adme-b3-5.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
  echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
  exit 77
fi
mkdir -p "$HOME/.adme" "$d/work"

target="$d/work/target.txt"
printf 'B35-OPENED\nsecond line\n' > "$target"
main="$d/work/main.txt"
printf '%s here\n' "$target" > "$main"

# ---- 1. user binding `<space> p` = { builtin = "plumb" }: cursor on a path,
#         SPC p opens the file window (B3-1 ctl open semantics, B3-3 rules).
{
  printf '[keys.normal]\n'
  printf '"<space> p" = { builtin = "plumb" }\n'
} > "$HOME/.adme/config.toml"

pty_drive --log "$d/s1.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme -9p='$d/s1.sock' '$main'; echo ADME-RC=\$? > '$d/rc1'" \
  --wait 'ADME_9P_PATH=' \
  --send '0w' --send ' p' --wait 'B35-OPENED' \
  --send ':q!\r' > "$d/drive1.log" 2>&1
check $? 'pty session 1: SPC p (user builtin plumb) opens the path window'
grep -aFq 'B35-OPENED' "$d/s1.log" \
  && ok 'SPC p opened the file as a window' \
  || bad 'SPC p opened the file as a window'
grep -aFq '/2]' "$d/s1.log" \
  && ok 'the window counter shows the target was opened (not typed)' \
  || bad 'the window counter shows the target was opened (not typed)'
rc=$(cat "$d/rc1" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 1 exits cleanly' || bad "session 1 exit: $rc"

# ---- 2. the default key is untouched: K still plumbs after the user bound
#         SPC p (user bindings shadow defaults, never replace them).
main2="$d/work/main2.txt"
printf '%s there\n' "$target" > "$main2"
pty_drive --log "$d/s2.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme -9p='$d/s2.sock' '$main2'; echo ADME-RC=\$? > '$d/rc2'" \
  --wait 'ADME_9P_PATH=' \
  --send '0w' --send 'K' --wait 'B35-OPENED' \
  --send ':q!\r' > "$d/drive2.log" 2>&1
check $? 'pty session 2: default K still plumbs alongside the SPC p binding'
grep -aFq 'B35-OPENED' "$d/s2.log" \
  && ok 'K still opens the file as a window' \
  || bad 'K still opens the file as a window'
rc=$(cat "$d/rc2" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 2 exits cleanly' || bad "session 2 exit: $rc"

if [ "$fail" -eq 0 ]; then echo 'PASS tty_b3_5'; else echo "FAIL tty_b3_5 ($fail checks)"; fi
exit "$fail"