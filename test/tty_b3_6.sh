#!/bin/sh
# test/tty_b3_6.sh — B3-6 acceptance on a real pty (grammar pieces live in
# test/keyscfg_test.ta; what a pty pins down here):
#   1. `SPC w -` splits horizontally and `SPC w /` splits vertically (ad
#      alignment); `SPC w s` / `SPC w v` keep working next to them.
#   2. `SPC w _` is the shrink-height verb (the old `SPC w -` job): after
#      `SPC w +` grows the focused leaf, the same number of `SPC w _` presses
#      restores the 1:1 geometry (visible via the clipped line range). The
#      resize-MIN `Not enough room` refusal itself is pinned by the unit tests
#      (a 1:1 split at 24 rows cannot reach the 3-row floor by shrinking).
#   3. `[keys.normal]` `{ builtin = "win_split_h" }` (and the kebab alias
#      `"win-split-v"`) rebind the window verbs onto user keys via the same
#      named-handler dispatch as the defaults.
#   4. 9p default-on (M3-T5 A7 flipped): a real tty with NO `-9p` token prints
#      `ADME_9P_PATH=` on stderr, `SPC f f` opens the popup (fake tmux shim),
#      and `--no-9p` returns to the old no-listener behavior (no line).
#   5. the CLI guards are untouched: explicit `-9p` + `--no-9p` is a hard
#      error, and `--virtual -9p` still fails (check_np_combo).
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

d=$(mktemp -d /tmp/adme-b3-6.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
  echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
  exit 77
fi
mkdir -p "$HOME/.adme" "$d/work"

fixture="$d/work/b36.txt"
printf 'B36-FIXTURE\nsecond line\n' > "$fixture"
rc_of() { cat "$1" 2>/dev/null || echo MISSING; }

# split a pty log into $d/f1..fN on the 6-byte frame terminator ESC[?25h
# (the trailing post-exit shell echo is tolerated: the last complete frame is
# still the last marker-terminated chunk).
split_frames() { # $1 = blob, $2 = output prefix
    python3 - "$1" "$2" <<'PY'
import sys
blob = open(sys.argv[1], 'rb').read()
marker = b"\x1b[?25h"
parts = blob.split(marker)
body = parts[:-1] if parts and parts[-1] == b"" else parts
if not body:
    sys.stderr.write("split_frames: no frames in blob\n")
    sys.exit(1)
for n, p in enumerate(body, 1):
    open("%s%d" % (sys.argv[2], n), 'wb').write(p + marker)
print(len(body))
PY
}

# ---- 1. no -9p: stderr carries the default-on line; ` w-` / ` w/` split,
#         ` ws` / ` wv` still work beside them.
pty_drive --log "$d/s1.log" --rows 24 --cols 80 \
  --shell "env -u ADME_9P_PATH sh ./scripts/adme '$fixture'; echo ADME-RC=\$? > '$d/rc1'" \
  --wait 'ADME_9P_PATH=' \
  --send ' w-' --wait '[1/2]' \
  --send ' w/' --wait '[1/3]' \
  --send ' ws' --wait '[1/4]' \
  --send ' wv' --wait '[1/5]' \
  --send ':q!\r' > "$d/drive1.log" 2>&1
check $? 'pty session 1: default-on socket line, then the four split keys'
rc=$(rc_of "$d/rc1")
[ "$rc" = "ADME-RC=0" ] && ok 'session 1 exits cleanly' || bad "session 1 exit: $rc"

# ---- 2. ` w_` shrinks the focused leaf's height: grow the top pane three
#         weight steps (weights clamp at 1, so bare shrinking is a silent
#         no-op), then shrink back — the last frame must show the original
#         1:1 clipping (f00..f09) again.
seq40="$d/work/seq40.txt"
for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 \
         20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39; do
  printf 'f%02d\n' "$i"
done > "$seq40"
pty_drive --log "$d/s2.log" --rows 24 --cols 80 \
  --shell "env -u ADME_9P_PATH sh ./scripts/adme '$seq40'; echo ADME-RC=\$? > '$d/rc2'" \
  --wait 'ADME_9P_PATH=' \
  --send ' w-' --wait '[1/2]' \
  --send ' w+' --send ' w+' --send ' w+' --wait 'f15' \
  --send ' w_' --send ' w_' --send ' w_' --send ' w_' \
  --send ':q!\r' > "$d/drive2.log" 2>&1
check $? 'pty session 2: grow f15, then ` w_` shrinks back to the 1:1 split'
n=$(split_frames "$d/s2.log" "$d/f" 2> /dev/null) || n=0
# the "last real frame" = the last marker chunk that carries a NORMAL header
# (exit/teardown bytes may trail after it; frames are diff-based, so only the
# f15-gone assertion is meaningful here — unchanged cells are never resent).
lastf=""
if [ "$n" -ge 1 ]; then
  i=$n
  while [ "$i" -ge 1 ]; do
    if grep -aq 'NORMAL' "$d/f$i" 2> /dev/null; then lastf="$d/f$i"; break; fi
    i=$((i - 1))
  done
fi
if [ -z "$lastf" ]; then
  bad "session 2: could not split frames (n=$n)"
else
  if [ "$(grep -ac 'f15' "$lastf")" -eq 0 ]; then
    ok 'the last frame shows the restored 1:1 clipping (f15 gone)'
  else
    bad 'the last frame still shows the grown top pane'
  fi
  grep -aq 'f15' "$d/s2.log" \
    && ok '`SPC w +` grew the top pane to f15 first' \
    || bad '`SPC w +` never grew the top pane'
fi
rc=$(rc_of "$d/rc2")
[ "$rc" = "ADME-RC=0" ] && ok 'session 2 exits cleanly' || bad "session 2 exit: $rc"

# ---- 3. config bindings: canonical `win_split_h` on SPC x, kebab alias
#         `win-split-v` on SPC y — same named-handler dispatch as defaults.
{
  printf '[keys.normal]\n'
  printf '"<space> x" = { builtin = "win_split_h" }\n'
  printf '"<space> y" = { builtin = "win-split-v" }\n'
} > "$HOME/.adme/config.toml"
pty_drive --log "$d/s3.log" --rows 24 --cols 80 \
  --shell "env -u ADME_9P_PATH sh ./scripts/adme '$fixture'; echo ADME-RC=\$? > '$d/rc3'" \
  --wait 'ADME_9P_PATH=' \
  --send ' x' --wait '[1/2]' \
  --send ' y' --wait '[1/3]' \
  --send ':q!\r' > "$d/drive3.log" 2>&1
check $? 'pty session 3: SPC x (win_split_h) and SPC y (kebab win-split-v) split'
grep -aq 'unsupported binding' "$d/s3.log" \
  && bad 'session 3: builtin verb names rejected' \
  || ok 'both builtin verb names accepted'
rm -f "$HOME/.adme/config.toml"
rc=$(rc_of "$d/rc3")
[ "$rc" = "ADME-RC=0" ] && ok 'session 3 exits cleanly' || bad "session 3 exit: $rc"

# ---- 4. `--no-9p` on a real tty: no socket line, editor still runs.
pty_drive --log "$d/s4.log" --rows 24 --cols 80 \
  --shell "env -u ADME_9P_PATH sh ./scripts/adme --no-9p '$fixture'; echo ADME-RC=\$? > '$d/rc4'" \
  --send ':q!\r' > "$d/drive4.log" 2>&1
check $? 'pty session 4: --no-9p runs the editor'
grep -aq 'ADME_9P_PATH=' "$d/s4.log" \
  && bad '--no-9p prints no socket line' \
  || ok '--no-9p prints no socket line'
rc=$(rc_of "$d/rc4")
[ "$rc" = "ADME-RC=0" ] && ok 'session 4 exits cleanly' || bad "session 4 exit: $rc"

# ---- 5. SPC f f popup with the default-on socket (fake tmux on PATH, same
#         shim shape as tty_b3_2.sh, plus this shim HONORS -d by cd'ing into
#         it: the popup env whitelist is simulated by stripping ADME_* before
#         the popup program runs — the editor must have embedded them into
#         the program text). OPEN_PATH is RELATIVE: the popup must start in
#         the focused buffer's directory and resolve its own input to an
#         absolute path before writing /ctl (a bare relative path would hit
#         ADME_CWD = the repo root and open nothing).
shim="$d/bin/tmux"
plog="$d/tmux.log"
mkdir -p "$d/bin"
{
  printf '#!/bin/sh\n'
  printf 'printf "=== tmux ===\\n" >> "${TMUX_LOG:-%s}"\n' "$plog"
  printf 'for a in "$@"; do printf "ARG=[%%s]\\n" "$a" >> "${TMUX_LOG:-%s}"; done\n' "$plog"
  printf 'echo "B36TMUX-HIT $1" > /dev/tty 2>/dev/null || echo "B36TMUX-HIT $1"\n'
    printf 'if [ "$1" = display-popup ]; then\n'
  printf '  prog=; pdir=; while [ $# -gt 0 ]; do if [ "$1" = -c ]; then shift; prog=$1; break; fi; if [ "$1" = -d ]; then shift; pdir=$1; shift; continue; fi; shift; done\n'
  printf '  [ -n "$pdir" ] && cd "$pdir" >/dev/null 2>&1\n'
  printf '  printf "%%s\\n" "$OPEN_PATH" | env -u ADME_CLI_CMD -u ADME_9P_PATH bash -c "$prog" >> "${TMUX_LOG:-%s}" 2>&1\n' "$plog"
  printf 'fi\n'
  printf 'exit 0\n'
} > "$shim"
chmod +x "$shim"
popuped="$d/work/popup-opened.txt"
printf 'B36-POPUP-OPENED\n' > "$popuped"
pty_drive --log "$d/s5.log" --rows 24 --cols 80 \
    --shell "env -u ADME_9P_PATH PATH=\"$d/bin:\$PATH\" TMUX_LOG='$plog' OPEN_PATH='popup-opened.txt' TMUX=fake sh ./scripts/adme '$fixture'; echo ADME-RC=\$? > '$d/rc5'" \
  --wait 'ADME_9P_PATH=' \
  --send ' ff' --wait 'B36TMUX-HIT display-popup' --wait 'B36-POPUP-OPENED' \
  --send ':q!\r' > "$d/drive5.log" 2>&1
# The wait marker alone does not prove WHERE the file landed; the real pty
# frame must show the new path in the SAME single window (no [2/2] separator).
if grep -aFq "NORMAL $d/work/popup-opened.txt" "$d/s5.log" \
   && ! grep -aFq '[2/2]' "$d/s5.log"; then
  ok 'SPC f f loaded the file in the current window (no split)'
else
  bad 'SPC f f loaded the file in the current window (no split)'
fi
check $? 'pty session 5: SPC f f popup over the default-on socket'
grep -q '^ARG=\[display-popup\]$' "$plog" && ok 'SPC f f calls display-popup' || bad 'SPC f f calls display-popup'
grep -q '^ARG=\[-d\]$' "$plog" && ok 'SPC f f passes -d to display-popup' || bad 'SPC f f passes -d to display-popup'
grep -q "^ARG=\[$d/work\]$" "$plog" && ok 'popup -d is the focused buffer directory' || bad 'popup -d is the focused buffer directory'
grep -q 'open file>' "$plog" && ok 'popup program reads a path with read -e' || bad 'popup program reads a path with read -e'
grep -aq 'B36-POPUP-OPENED' "$d/s5.log" && ok 'popup resolved its RELATIVE input against the buffer dir' || bad 'popup resolved its RELATIVE input against the buffer dir'
rc=$(rc_of "$d/rc5")
[ "$rc" = "ADME-RC=0" ] && ok 'session 5 exits cleanly' || bad "session 5 exit: $rc"

# ---- 5b. SPC f f path hygiene end-to-end: the popup input `../work` names a
#          DIRECTORY. The editor must store it CLEAN — the directory view's
#          path feeds the NEXT popup's -d (open_base_dir), so a verbatim
#          `.`/`..` would accumulate hop after hop (`/x/work/./../work/...`).
#          pty_drive --wait greps the ACCUMULATED output, so the shim
#          numbers its invocations (B36TMUX-HIT ... #n): waiting on the plain
#          "B36TMUX-HIT display-popup" would return instantly the second time
#          and `:q!` could race the second x_request. The logged ARG lines of
#          BOTH popups are the assertion surface: no ARG may carry a `/.` or
#          `/..` component (the second popup's -d IS the dir view's stored
#          path).
popuplog2="$d/tmux2.log"
mkdir -p "$d/bin2"
{
  printf '#!/bin/sh\n'
  printf 'printf "=== tmux ===\\n" >> "${TMUX_LOG:-%s}"\n' "$popuplog2"
  printf 'for a in "$@"; do printf "ARG=[%%s]\\n" "$a" >> "${TMUX_LOG:-%s}"; done\n' "$popuplog2"
  printf 'cn="${TMUX_LOG:-/dev/null}.n"; n=$(($(cat "$cn" 2>/dev/null || echo 0) + 1)); echo "$n" > "$cn"\n'
  printf 'echo "B36TMUX-HIT $1 #%s" > /dev/tty 2>/dev/null || echo "B36TMUX-HIT $1 #%s"\n' '$n' '$n'
  printf 'if [ "$1" = display-popup ]; then\n'
  printf '  prog=; pdir=; while [ $# -gt 0 ]; do if [ "$1" = -c ]; then shift; prog=$1; break; fi; if [ "$1" = -d ]; then shift; pdir=$1; shift; continue; fi; shift; done\n'
  printf '  [ -n "$pdir" ] && cd "$pdir" >/dev/null 2>&1\n'
  printf '  printf "%%s\\n" "$OPEN_PATH" | env -u ADME_CLI_CMD -u ADME_9P_PATH bash -c "$prog" >> "${TMUX_LOG:-%s}" 2>&1\n' "$popuplog2"
  printf 'fi\n'
  printf 'exit 0\n'
} > "$d/bin2/tmux"
chmod +x "$d/bin2/tmux"
pty_drive --log "$d/s6.log" --rows 24 --cols 80 \
  --shell "env -u ADME_9P_PATH PATH=\"$d/bin2:\$PATH\" TMUX_LOG='$popuplog2' OPEN_PATH='../work' TMUX=fake sh ./scripts/adme '$fixture'; echo ADME-RC=\$? > '$d/rc6'" \
  --wait 'ADME_9P_PATH=' \
  --send ' ff' --wait 'B36TMUX-HIT display-popup #1' --wait 'seq40.txt' \
  --send ' ff' --wait 'B36TMUX-HIT display-popup #2' \
  --send ':q!\r' > "$d/drive6.log" 2>&1
check $? 'pty session 5b: two SPC f f hops through the opened directory view'
grep -aq 'seq40.txt' "$d/s6.log" \
  && ok 'the popup `../work` input loaded the directory listing' \
  || bad 'the popup `../work` input never loaded the directory listing'
if grep -aFq '[2/2]' "$d/s6.log"; then
  bad 'two SPC f f hops never split a window'
else
  ok 'two SPC f f hops never split a window'
fi
if ! grep -q '^ARG=\[' "$popuplog2"; then
  bad 'the fake tmux never logged any ARG (shim broken?)'
elif grep -Eq 'ARG=\[[^]]*(/\.(]|/|$)|/\.\.(]|/|$))' "$popuplog2"; then
  bad 'popup -d / ctl path carries an unfolded . or .. component'
else
  ok 'every popup -d path is clean (no . or .. components survive)'
fi
rc=$(rc_of "$d/rc6")
[ "$rc" = "ADME-RC=0" ] && ok 'session 5b exits cleanly' || bad "session 5b exit: $rc"

# ---- 6. CLI guards (no pty): -9p + --no-9p is a hard error, and the
#         replay/record/bench combos still reject an explicit -9p
#         (check_np_combo untouched; --virtual -9p stays LEGAL).
out=$(sh ./scripts/adme -9p --no-9p "$fixture" </dev/null 2>&1); rc=$?
if [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q 'mutually exclusive'; then
  ok '-9p + --no-9p: exit 2 with the exclusivity message'
else
  bad "-9p + --no-9p: rc=$rc out=[$out]"
fi
out=$(sh ./scripts/adme --virtual --replay test/replay/bench-1mb.jsonl -9p \
  </dev/null 2>&1); rc=$?
if [ "$rc" -ne 0 ]; then
  ok 'replay + explicit -9p still fails (check_np_combo untouched)'
else
  bad "replay + explicit -9p unexpectedly succeeded: [$out]"
fi

if [ "$fail" -eq 0 ]; then
  echo "ALL PASS: test/tty_b3_6.sh"
else
  echo "FAILURES in test/tty_b3_6.sh"
fi
exit "$fail"