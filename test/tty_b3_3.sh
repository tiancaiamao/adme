#!/bin/sh
# test/tty_b3_3.sh — B3-3 acceptance on a real pty (task .pge/task-b3-3.md).
#
# What a pty pins down here (the pure rule engine is covered by
# test/plumber_test.ta): the REAL editor assembles the ONE exec actor, loads
# ~/.adme/config.toml from a fixture HOME, and reuses B3-1's ctl `open`
# semantics. The `open_cmd` shim is only the external command; its ARGV and
# its stdout in the live frame are asserted independently, so shell escaping
# and "exec via the actor" are checked beyond "the shim was called".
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

d=$(mktemp -d /tmp/adme-b3-3.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
  echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
  exit 77
fi
mkdir -p "$HOME/.adme" "$d/work" "$d/bin"

target="$d/work/target.txt"
printf 'B33-OPENED\nsecond line\n' > "$target"
main="$d/work/main.txt"
printf '%s here\n' "$target" > "$main"

# ---- 1. K on a path: B3-1 open (focus existing on the second K) -----------
pty_drive --log "$d/s1.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme -9p='$d/s1.sock' '$main'; echo ADME-RC=\$? > '$d/rc1'" \
  --wait 'ADME_9P_PATH=' \
  --send '0w' --send 'bK' --wait 'B33-OPENED' \
  --send ' ww' --wait ' [1/2]' \
  --send '0wbK' --wait ' [2/2]' \
  --send ':q!\r' > "$d/drive1.log" 2>&1
check $? 'pty session 1: path -> open window -> focus existing'
grep -aFq 'B33-OPENED' "$d/s1.log" \
  && ok 'K on a path opened the file as a window' \
  || bad 'K on a path opened the file as a window'
if python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); sys.exit(1 if (b"[1/3]" in d or b"[2/3]" in d) else 0)' "$d/s1.log"; then
  ok 'second K focused the existing window (no third window)'
else
  bad 'second K created a third window'
fi
rc=$(cat "$d/rc1" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 1 exits cleanly' || bad "session 1 exit: $rc"

# ---- 2. K on <path>:<line>: dot lands on that line ------------------------
lines="$d/work/lines.txt"
: > "$lines"
i=1
while [ "$i" -le 20 ]; do
  printf 'B33-L%02d\n' "$i" >> "$lines"
  i=$((i + 1))
done
ref="$d/work/line_ref.txt"
printf '%s:12 here\n' "$lines" > "$ref"

pty_drive --log "$d/s2.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme -9p='$d/s2.sock' '$ref'; echo ADME-RC=\$? > '$d/rc2'" \
  --wait 'ADME_9P_PATH=' \
  --send 'gg0K' --wait 'B33-L12' \
  --send 'iB33MARK\x1b' --wait 'B33MARK' \
  --send ':w\r' --send ':q!\r' > "$d/drive2.log" 2>&1
check $? 'pty session 2: path:line -> dot on that line'
line12=$(sed -n '12p' "$lines")
case "$line12" in
  B33MARK*) ok 'insert landed on line 12 (open-line set dot there)' ;;
  *) bad "insert landed wrong: $(printf '%s' "$line12")" ;;
esac
sed -n '11p' "$lines" | grep -aq 'B33-L11' \
  && ok 'line 11 was not touched' || bad 'line 11 was not touched'
rc=$(cat "$d/rc2" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 2 exits cleanly' || bad "session 2 exit: $rc"

# ---- 3. URL -> exec actor -> shim argv + stdout in the live frame --------
shim="$d/bin/b33-open"
cat > "$shim" <<'SHIM'
#!/bin/sh
log=${B33_OPEN_LOG:-/tmp/adme-b3-3-open.log}
printf 'CALL' >> "$log"
for a in "$@"; do printf '\nARG=[%s]' "$a" >> "$log"; done
printf '\nB33-URL-HIT\n'
SHIM
chmod +x "$shim"
openlog="$d/open.log"
: > "$openlog"
{
  printf '[plumber]\n'
  printf 'open_cmd = "%s"\n' "$shim"
  printf '[plumber.rule.badpat]\n'
  printf 'pattern = "*"\n'
  printf 'action = "open"\n'
} > "$HOME/.adme/config.toml"
url="$d/work/url.txt"
cat > "$url" <<'URL'
https://example.com/a?x='q'$HOME here
URL

pty_drive --log "$d/s3.log" --rows 24 --cols 80 \
  --shell "B33_OPEN_LOG='$openlog' sh ./scripts/adme -9p='$d/s3.sock' '$url'; echo ADME-RC=\$? > '$d/rc3'" \
  --wait 'plumber: badpat: bad pattern' \
  --send 'gg0K' --wait 'B33-URL-HIT' \
  --send ':q!\r' > "$d/drive3.log" 2>&1
check $? 'pty session 3: URL -> exec actor, bad rule skipped'
grep -aFq "ARG=[https://example.com/a?x='q'\$HOME]" "$openlog" \
  && ok 'shell escaping kept quotes and $HOME literal in one argv item' \
  || bad "shell escaping/argv: $(cat "$openlog")"
grep -aFq 'B33-URL-HIT' "$d/s3.log" \
  && ok 'exec child stdout appeared in the live editor frame' \
  || bad 'exec child stdout appeared in the live editor frame'
rc=$(cat "$d/rc3" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 3 exits cleanly' || bad "session 3 exit: $rc"

# ---- 4. no rule: status line, zero body change, zero exec ----------------
nomatch="$d/work/nomatch.txt"
printf 'zzzthing here\nsecond\n' > "$nomatch"
cp "$nomatch" "$d/nomatch.before"

pty_drive --log "$d/s4.log" --rows 24 --cols 80 \
  --shell "B33_OPEN_LOG='$openlog' sh ./scripts/adme -9p='$d/s4.sock' '$nomatch'; echo ADME-RC=\$? > '$d/rc4'" \
  --wait 'ADME_9P_PATH=' \
  --send 'gg0K' --wait 'plumb: no rule for zzzthing' \
  --send ':w\r' --send ':q!\r' > "$d/drive4.log" 2>&1
check $? 'pty session 4: no rule -> status line'
cmp -s "$nomatch" "$d/nomatch.before" \
  && ok 'no-rule plumb left the buffer body unchanged' \
  || bad 'no-rule plumb left the buffer body unchanged'
before_calls=$(grep -c '^CALL' "$openlog" 2>/dev/null || true)
[ "$before_calls" = "1" ] \
  && ok 'no-rule plumb started no exec child' \
  || bad "no-rule plumb started no exec child (calls=$before_calls)"
rc=$(cat "$d/rc4" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'session 4 exits cleanly' || bad "session 4 exit: $rc"

if [ "$fail" -eq 0 ]; then echo 'PASS tty_b3_3'; else echo "FAIL tty_b3_3 ($fail checks)"; fi
exit "$fail"