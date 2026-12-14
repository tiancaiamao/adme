#!/bin/sh
# test/tty_b3_2.sh — B3-2 acceptance on a real pty with a fixture HOME.
# Covers: [keys.normal] run -> marker + 9p ctl open; user override of a
# built-in; tmux shim argv for SPC o t / SPC f f; degradation without $TMUX.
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

d=$(mktemp -d /tmp/adme-b3-2.XXXXXX) || exit 1
trap 'rm -rf "$d/home" "$d/bin"; echo KEEP_DIR=$d' EXIT
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
  echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
  exit 77
fi
mkdir -p "$HOME/.adme" "$d/bin"
sock="$d/s.sock"
sock2="$d/s2.sock"
other="$d/opened.txt"
printf 'alpha\nbeta\ngamma\n' > "$other"

# ---- session 1: user binding runs a script, script writes ctl via 9p ------
marker="$d/run.marker"
script="$d/run.sh"
ctlout="$d/ctl.out"
{
  printf '#!/bin/sh\n'
  printf 'printf "B3RUN-HIT\\n" > "%s"\n' "$marker"
  printf '"$ADME_CLI_CMD" -9p write /ctl "open %s"\n' "$other"
  printf '"$ADME_CLI_CMD" -9p read /1/data > "%s"\n' "$ctlout"
  printf 'echo B3RUN-DONE\n'
} > "$script"
# user binding overrides the SPC f f built-in with the marker script
{
  printf '[keys.normal]\n'
  printf '"<space> f f" = { run = "sh %s" }\n' "$script"
  printf '"N" = { run = "echo B3-N-HIT" }\n'
} > "$HOME/.adme/config.toml"
fixture="$d/work.txt"
printf 'one\ntwo\n' > "$fixture"

pty_drive --log "$d/pty.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme -9p='$sock' '$fixture'; echo ADME-RC=\$? > '$d/rc'" \
  --wait 'ADME_9P_PATH=' \
  --send ' ff' --wait 'B3RUN-DONE' \
  --send 'N' --wait 'B3-N-HIT' \
  --send ':q!\r' > "$d/drive.log" 2>&1
check $? 'pty session: user run binding + single-key binding'

[ -f "$marker" ] && ok 'run binding executed its marker script' || bad 'run binding executed its marker script'
grep -q 'alpha' "$ctlout" && ok 'run child wrote ctl open over 9p (file window)' || bad 'run child wrote ctl open over 9p (file window)'
grep -q 'B3RUN-DONE' "$d/pty.log" && ok 'run stdout streams into the live editor frame' || bad 'run stdout streams into the live editor frame'
grep -q 'B3-N-HIT' "$d/pty.log" && ok 'single-key user binding works in NORMAL' || bad 'single-key user binding works in NORMAL'
rc=$(cat "$d/rc" 2>/dev/null || echo MISSING)
[ "$rc" = "ADME-RC=0" ] && ok 'editor still responds after async run (:q!)' || bad "editor still responds after async run: $rc"

# ---- sessions 2-4: built-ins through a fake tmux on PATH -----------------
shim="$d/bin/tmux"
log="$d/tmux.log"
{
  printf '#!/bin/sh\n'
  printf 'printf "=== tmux ===\\n" >> "${TMUX_LOG:-%s}"\n' "$log"
  printf 'for a in "$@"; do printf "ARG=[%%s]\\n" "$a" >> "${TMUX_LOG:-%s}"; done\n' "$log"
  printf 'echo "B3TMUX-HIT $1" > /dev/tty 2>/dev/null || echo "B3TMUX-HIT $1"\n'
  # Real tmux gives a popup only the server env whitelist. Simulate that by
  # stripping our two custom vars and running the popup program anyway.
  printf 'if [ "$1" = display-popup ]; then\n'
  printf '  prog=; while [ $# -gt 0 ]; do if [ "$1" = -c ]; then shift; prog=$1; break; fi; shift; done\n'
  printf '  printf "%%s\\n" "$OPEN_PATH" | env -u ADME_CLI_CMD -u ADME_9P_PATH bash -c "$prog" >> "${TMUX_LOG:-%s}" 2>&1\n' "$log"
  printf 'fi\n'
  printf 'exit 0\n'
} > "$shim"
chmod +x "$shim"
rm -f "$HOME/.adme/config.toml"
fixture2="$d/sel.txt"
printf 'echo hi\nprintf "it'"'"'s fine"\n' > "$fixture2"
popuped="$d/popup-opened.txt"
printf 'POPUP-OPENED-9P\n' > "$popuped"
shell2="PATH='$d/bin':\$PATH TMUX_LOG='$log' OPEN_PATH='$popuped' TMUX=fake sh ./scripts/adme -9p='$sock2' '$fixture2'; echo ADME-RC=\$? >"

pty_drive --log "$d/pty2.log" --rows 24 --cols 80 \
  --shell "$shell2 '$d/rc2'" \
  --wait 'ADME_9P_PATH=' --send 'ggv$' --send ' ot' --wait 'B3TMUX-HIT new-window' \
  --send ':q!\r' > "$d/drive2.log" 2>&1
check $? 'pty session: SPC o t with charwise selection'

pty_drive --log "$d/pty2b.log" --rows 24 --cols 80 \
  --shell "$shell2 '$d/rc2b'" \
  --wait 'ADME_9P_PATH=' --send 'jv$' --send ' ot' --wait 'B3TMUX-HIT new-window' \
  --send ':q!\r' > "$d/drive2b.log" 2>&1
check $? 'pty session: SPC o t with quotes in selection'

pty_drive --log "$d/pty2c.log" --rows 24 --cols 80 \
  --shell "$shell2 '$d/rc2c'" \
  --wait 'ADME_9P_PATH=' --send ' ff' --wait 'B3TMUX-HIT display-popup' \
  --wait 'POPUP-OPENED-9P' --send ':q!\r' > "$d/drive2c.log" 2>&1
check $? 'pty session: SPC f f popup'

[ "$(grep -c '=== tmux ===' "$log" 2>/dev/null || echo 0)" -eq 3 ]
check $? 'three tmux invocations recorded'
grep -q '^ARG=\[new-window\]$' "$log" && ok 'SPC o t calls new-window' || bad 'SPC o t calls new-window'
grep -q '^ARG=\[echo hi$' "$log" && ok 'charwise selection is passed as one argv item' || bad 'charwise selection is passed as one argv item'
grep -q "^ARG=\[printf \"it's fine\"$" "$log" && ok 'quote/space selection survives escaping' || bad "quote/space selection survives escaping: $(cat "$log")"
grep -q '^ARG=\[display-popup\]$' "$log" && ok 'SPC f f calls display-popup' || bad 'SPC f f calls display-popup'
grep -q 'open file>' "$log" && ok 'popup program reads a path with read -e' || bad 'popup program reads a path with read -e'
cli=$(cd scripts && pwd)/adme
grep -aFq "ARG=[export ADME_9P_PATH='$sock2';" "$log" \
  && ok 'popup program embeds 9p path (tmux server env stripped)' \
  || bad 'popup program embeds 9p path (tmux server env stripped)'
grep -aFq "export ADME_CLI_CMD='$cli';" "$log" \
  && ok 'popup program embeds CLI path (tmux server env stripped)' \
  || bad 'popup program embeds CLI path (tmux server env stripped)'
grep -aFq 'POPUP-OPENED-9P' "$d/pty2c.log" \
  && ok 'stripped-env popup still writes /ctl over 9p' \
  || bad 'stripped-env popup still writes /ctl over 9p'
grep -aFq 'open-here' "$log" \
  && ok 'SPC f f popup writes the in-place open-here verb' \
  || bad 'SPC f f popup writes the in-place open-here verb'
for r in rc2 rc2b rc2c; do
  rcz=$(cat "$d/$r" 2>/dev/null || echo MISSING)
  [ "$rcz" = "ADME-RC=0" ] && ok "$r: editor survives built-in tmux call" || bad "$r: editor survives built-in tmux call: $rcz"
done

# ---- session 3: no $TMUX => explicit status line, zero side effects -------
log3="$d/tmux3.log"
: > "$log3"
pty_drive --log "$d/pty3.log" --rows 24 --cols 80 \
  --shell "PATH='$d/bin':\$PATH TMUX_LOG='$log3' env -u TMUX sh ./scripts/adme -9p='$d/s3.sock' '$fixture2'; echo ADME-RC=\$? > '$d/rc3'" \
  --wait 'ADME_9P_PATH=' \
  --send ' ff' --wait 'SPC f f:' \
  --send ':q!\r' > "$d/drive3.log" 2>&1
check $? 'pty session: no TMUX degradation'
grep -q 'SPC f f: needs tmux' "$d/pty3.log" && ok 'no TMUX gives a clear status line' || bad 'no TMUX gives a clear status line'
[ ! -s "$log3" ] && ok 'no TMUX gives zero tmux side effects' || bad 'no TMUX gives zero tmux side effects'
rc3=$(cat "$d/rc3" 2>/dev/null || echo MISSING)
[ "$rc3" = "ADME-RC=0" ] && ok 'no-TMUX session still exits cleanly' || bad "no-TMUX session exit: $rc3"

# ---- session 4: a bad-entry startup message is ONE status row ------------
{
  printf '[keys.normal]\n'
  printf '"?" = { bogus = "x" }\n'
  printf '"<nope>" = { run = "x" }\n'
} > "$HOME/.adme/config.toml"
pty_drive --log "$d/pty4.log" --rows 24 --cols 80 \
  --shell "sh ./scripts/adme -9p='$d/s4.sock' '$fixture2'; echo ADME-RC=\$? > '$d/rc4'" \
  --wait 'ADME_9P_PATH=' --send 'j' --wait 'keys:' \
  --send ':q!\r' > "$d/drive4.log" 2>&1
check $? 'pty session: bad config entries stay on one row'
grep -aFq 'unsupported binding | keys:' "$d/pty4.log" \
  && ok 'each bad entry is still checkable in the status row' \
  || bad 'each bad entry is still checkable in the status row'
python3 -c 'import sys; d=open(sys.argv[1],"rb").read(); sys.exit(1 if (b"\nkeys:" in d or b"unsupported binding\n" in d) else 0)' "$d/pty4.log"
check $? 'status row has no bare newline (header stays put)'
rc4=$(cat "$d/rc4" 2>/dev/null || echo MISSING)
[ "$rc4" = "ADME-RC=0" ] && ok 'bad-config session exits cleanly' || bad "bad-config session exit: $rc4"

if [ "$fail" -eq 0 ]; then echo 'PASS tty_b3_2'; else echo "FAIL tty_b3_2 ($fail checks)"; fi
exit "$fail"