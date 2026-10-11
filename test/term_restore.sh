#!/bin/sh
# test/term_restore.sh (spec L2 终端还原): on exit — including the panic
# (fatal error) path — raw mode / alt-screen / cursor must all be restored.
#
# Normal path: run adme under a real pty (script(1), rows 24 cols 80 — the
# default 0-row pty trips "terminal too short"), capture stty -g before and
# after, and the pty transcript. Assert: clean exit, termios identical,
# enter triple ?1049h/?25l/?2004h present, restore triple ?2004l/?25h/?1049l
# present and LAST (nothing after it).
#
# Panic path: a probe .ta that term.init()+term.enter()s then divides by
# zero — atexit must still emit the restore triple after the CRASH line.
# The probe must sit next to a real lib/term.ta copy (import resolution is
# importer-directory first; a relative symlink resolves to a nonexistent
# path here).
set -u
cd "$(dirname "$0")/.." || exit 1
TINYACTOR="${TINYACTOR:-$HOME/project/tinyactor/tinyactor}"

fail=0
say() { printf '%s\n' "$*"; }

# term.tr — the exact restore triple term.leave() must emit. The tail
# assertion length is derived from the file (22B: ?2004l 8 + ?25h 6 +
# ?1049l 8), never hardcoded.
printf '\033[?2004l\033[?25h\033[?1049l' > /tmp/adme-term.tr
tr_len=$(wc -c < /tmp/adme-term.tr | tr -d ' ')

# ---- 1. normal exit: termios + alt-screen + cursor, restore last ---------
d=$(mktemp -d /tmp/adme-tr.XXXXXX) || exit 1
trap 'rm -rf "$d" /tmp/adme-term.tr /tmp/adme-term-panic' EXIT
printf 'hello t9\n' > "$d/f.txt"
{ sleep 4; printf ':q!\n'; } | script -q "$d/pty.log" sh -c "
    stty rows 24 cols 80
    stty -g > '$d/before.state'
    sh '$PWD/scripts/adme' '$d/f.txt'
    echo ADME-RC=\$? > '$d/rc'
    stty -g > '$d/after.state'" >/dev/null 2>&1
say "== normal exit (pty)"
if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
    say "FAIL normal: $(cat "$d/rc" 2>/dev/null)"
    fail=1
fi
if ! cmp -s "$d/before.state" "$d/after.state"; then
    say "FAIL normal: termios differs after exit"
    say "before: $(cat "$d/before.state")"
    say "after:  $(cat "$d/after.state")"
    fail=1
fi
if ! LC_ALL=C grep -aFq "$(printf '\033[?1049h')" "$d/pty.log"; then
    say "FAIL normal: no alt-screen enter in transcript"
    fail=1
fi
# restore triple present and LAST in the transcript (tail == the triple).
# NOTE: the transcript is mostly init/enter/restore + frame bytes; frame
# write-through itself is asserted by test/tty_frame.sh.
if ! tail -c "$tr_len" "$d/pty.log" | cmp -s - /tmp/adme-term.tr; then
    say "FAIL normal: restore triple missing or not last:"
    tail -c 60 "$d/pty.log" | od -c
    fail=1
fi
[ "$fail" -eq 0 ] && say "PASS normal exit (termios + restore triple at tail)"

# ---- 2. panic path: atexit restore after CRASH ---------------------------
pd=/tmp/adme-term-panic
mkdir -p "$pd" || exit 1
cp lib/term.ta "$pd/term.ta" || exit 1
cat > "$pd/panic_probe.ta" <<'EOF'
import str
import term

fn main() {
  let _i = term.init()
  let _e = term.enter()
  let _w = term.write("PANIC-PROBE-ENTERED")
  let a = 1
  let b = 0
  print(str.from_int(a / b))
}
EOF
say "== panic path (div-by-zero after term.enter)"
pout=$("$TINYACTOR" run "$pd/panic_probe.ta" 2>&1)
prc=$?
if [ "$prc" -eq 0 ]; then
    say "FAIL panic: probe exited 0, want crash"
    fail=1
fi
case $pout in
    *CRASH*) : ;;
    *) say "FAIL panic: no CRASH line:"; printf '%s\n' "$pout"; fail=1 ;;
esac
case $pout in
    *PANIC-PROBE-ENTERED*) : ;;
    *) say "FAIL panic: probe never entered raw mode"; fail=1 ;;
esac
case $pout in
    *"$(cat /tmp/adme-term.tr)") : ;;
    *) say "FAIL panic: no restore triple after crash:"; printf '%s\n' "$pout"; fail=1 ;;
esac
[ "$fail" -eq 0 ] && say "PASS panic path (atexit restore after CRASH, rc=$prc)"

[ "$fail" -eq 0 ] && say "PASS term_restore (2 paths)"
exit "$fail"