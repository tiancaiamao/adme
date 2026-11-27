#!/bin/sh
# test/tty_b3_8.sh — B3-8 on a real pty: `y` decoding / register + the
# `<space> y` -> adme-copy binding with the REAL 9p CLI (fake pbcopy only).
#   1. y w then p: the yanked word is pasted, bytes verified by :w + cmp
#   2. visual v l l + y then 0 p: charwise register from the selection
#   3. Esc cancels a pending y; the next l/x are still normal keys
#   4. `<space> y` runs contrib/adme-copy with NO args: the editor's own
#      ADME_9P_PATH / ADME_CLI_CMD resolve the focus window; pbcopy shim
#      captures the selection bytes through the real /<wid>/xdata seam.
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

d=$(mktemp -d /tmp/adme-b3-8.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
  echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
  exit 77
fi
mkdir -p "$HOME/.adme" "$d/work" "$d/bin"

# fake system clipboard: capture the exact bytes adme-copy pipes in
cat > "$d/bin/pbcopy" <<'SH'
#!/bin/sh
cat > "$ADME_B38_CLIP"
printf 'PBCOPY-HIT\n' > "$ADME_B38_HIT"
SH
chmod +x "$d/bin/pbcopy"

# ---- 1. normal y w + p ----------------------------------------------------
f1="$d/work/yw.txt"
printf 'one two\n' > "$f1"
printf 'one one two\n' > "$d/expect1"
pty_drive --log "$d/s1.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme '$f1'; echo ADME-RC=\$? > '$d/rc1'" \
  --send 'yw' --sleep 0.3 --send 'p' --sleep 0.3 \
  --send ':w\r' --sleep 0.3 --send ':q!\r' > "$d/drive1.log" 2>&1
check $? 'pty session 1: yw + p + :w + quit'
cmp -s "$f1" "$d/expect1" \
  && ok 'session 1: p pasted the yanked word (byte-exact on disk)' \
  || bad "session 1: wrong buffer: $(od -An -tx1 "$f1" | tr -d '\n')"
[ "$(cat "$d/rc1" 2>/dev/null)" = 'ADME-RC=0' ] && ok 'session 1 exits cleanly' || bad 'session 1 exit not 0'

# ---- 2. visual selection yanked, then pasted at column 0 ------------------
f2="$d/work/visual.txt"
printf 'hello world\n' > "$f2"
printf 'hellohello world\n' > "$d/expect2"
pty_drive --log "$d/s2.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme '$f2'; echo ADME-RC=\$? > '$d/rc2'" \
  --send 'vllll' --sleep 0.3 --send 'y' --sleep 0.3 \
  --send '0' --sleep 0.2 --send 'p' --sleep 0.3 \
  --send ':w\r' --sleep 0.3 --send ':q!\r' > "$d/drive2.log" 2>&1
check $? 'pty session 2: visual y + p + :w + quit'
cmp -s "$f2" "$d/expect2" \
  && ok 'session 2: visual charwise register pasted byte-exact' \
  || bad "session 2: wrong buffer: $(od -An -tx1 "$f2" | tr -d '\n')"

# ---- 3. Esc cancels the pending operator ----------------------------------
f3="$d/work/esc.txt"
printf 'abc\n' > "$f3"
printf 'ac\n' > "$d/expect3"
pty_drive --log "$d/s3.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme '$f3'; echo ADME-RC=\$? > '$d/rc3'" \
  --send 'y' --sleep 0.2 --send '\e' --sleep 0.4 \
  --send 'lx' --sleep 0.3 \
  --send ':w\r' --sleep 0.3 --send ':q!\r' > "$d/drive3.log" 2>&1
check $? 'pty session 3: Esc cancel + lx + :w + quit'
cmp -s "$f3" "$d/expect3" \
  && ok 'session 3: Esc cancelled y, l/x acted as normal keys' \
  || bad "session 3: wrong buffer: $(od -An -tx1 "$f3" | tr -d '\n')"

# ---- 4. `<space> y` runs adme-copy with the no-arg config ------------------
{
  printf '[keys.normal]\n'
  printf '"<space> y" = { run = "sh %s/contrib/adme-copy" }\n' "$PWD"
} > "$HOME/.adme/config.toml"
f4="$d/work/copy.txt"
printf 'hello world\n' > "$f4"
printf 'hel' > "$d/expect4"
pty_drive --log "$d/s4.log" --rows 24 --cols 80 \
  --shell "PATH=$d/bin:\$PATH ADME_B38_CLIP='$d/clip' ADME_B38_HIT='$d/hit' sh ./scripts/adme '$f4'" \
  --send 'vll' --sleep 0.3 --send ' y' --sleep 1.0 \
  --send ':q!\r' > "$d/drive4.log" 2>&1
check $? 'pty session 4: <space> y runs adme-copy + quit'
[ -f "$d/hit" ] && ok 'session 4: pbcopy was actually called' || bad 'session 4: pbcopy was not called'
cmp -s "$d/clip" "$d/expect4" \
  && ok 'session 4: system clipboard received the exact selection bytes' \
  || bad "session 4: clipboard differs: $(od -An -tx1 "$d/clip" 2>/dev/null | tr -d '\n')"
printf 'hello world\n' > "$d/expect4b"
cmp -s "$f4" "$d/expect4b" \
  && ok 'session 4: copying does not change the document' \
  || bad 'session 4: document changed by the copy binding'

if [ "$fail" -eq 0 ]; then
  echo "ALL PASS: test/tty_b3_8.sh"
else
  echo "FAILURES in test/tty_b3_8.sh"
fi
exit "$fail"