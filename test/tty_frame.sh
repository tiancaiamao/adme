#!/bin/sh
# test/tty_frame.sh (P1-T9 M0 blocker regression): the real-tty path must
# WRITE FRAMES to the terminal. mode "term" sink renders each Screen and
# must term.write() it — an open->:q! session under a pty must leave frame
# bytes (file content + cursor addressing) in the transcript, not just the
# enter/restore triples. Complements term_restore.sh (restore) with the
# write-through assertion.
set -u
cd "$(dirname "$0")/.." || exit 1

fail=0
say() { printf '%s\n' "$*"; }

d=$(mktemp -d /tmp/adme-ttyframe.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
printf 'hello world tty frame\n' > "$d/f.txt" || exit 1

{ sleep 4; printf ':q!\n'; } | script -q "$d/pty.log" sh -c "
    stty rows 24 cols 80
    sh '$PWD/scripts/adme' '$d/f.txt'
    echo ADME-RC=\$? > '$d/rc'" >/dev/null 2>&1

say "== real tty frame write-through (pty, rows 24 cols 80)"
if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
    say "FAIL tty_frame: $(cat "$d/rc" 2>/dev/null)"
    fail=1
fi
# frame content: the file's line must have been drawn on the screen
if ! LC_ALL=C grep -aFq "hello world tty frame" "$d/pty.log"; then
    say "FAIL tty_frame: no file content in transcript ($(wc -c < "$d/pty.log" | tr -d ' ')B)"
    od -c "$d/pty.log" | head -8
    fail=1
fi
# cursor addressing: full redraw positions rows via ESC[<r>;<c>H
if ! LC_ALL=C grep -aFq "$(printf '\033[1;1H')" "$d/pty.log"; then
    say "FAIL tty_frame: no cursor addressing (ESC[1;1H) in transcript"
    fail=1
fi
[ "$fail" -eq 0 ] && say "PASS tty_frame (content + CUP on real tty)"
exit "$fail"