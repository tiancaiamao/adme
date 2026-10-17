#!/bin/sh
# test/tty_frame.sh (P1-T9 M0 blocker regression, extended by P2-T1): the
# real-tty path must WRITE FRAMES to the terminal. mode "term" sink renders
# each Screen and must term.write() it — an open->:q! session under a pty must
# leave frame bytes (file content + cursor addressing) in the transcript, not
# just the enter/restore triples. Complements term_restore.sh (restore) with
# the write-through assertion.
#
# P2-T1 additions (software cursor + mode distinction, on a REAL pty):
#   * the caret is DRAWN by the renderer, so the first frame of `adme <file>`
#     carries a block-cursor cell (ESC[7m + the char under the caret) — the
#     "cursor feels invisible after opening a file" report (#4);
#   * pressing i re-renders the same buffer with the INSERT header tag and a
#     thin yellow bar (ESC[33m|), ESC and : switch the tag on/back — shape and
#     indicator follow the mode on a real terminal (#2).
# Because the caret is a drawn cell, the file's text is interrupted by SGR
# bytes in the raw transcript: text assertions run on an ANSI-stripped copy.
# Live key pacing (not a fixture); keys are paced in separate chunks on
# purpose — one chunk is one editor batch, and batched keys render once.
set -u
cd "$(dirname "$0")/.." || exit 1

fail=0
say() { printf '%s\n' "$*"; }

d=$(mktemp -d /tmp/adme-ttyframe.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
printf 'hello world tty frame\n' > "$d/f.txt" || exit 1

{ sleep 4; printf 'i'; sleep 1; printf 'X'; sleep 1; printf '\033'
  sleep 1; printf ':'; sleep 1; printf 'q!\n'; } |
    script -q "$d/pty.log" sh -c "
    stty rows 24 cols 80
    sh '$PWD/scripts/adme' '$d/f.txt'
    echo ADME-RC=\$? > '$d/rc'" >/dev/null 2>&1

ESC=$(printf '\033')
LOG="$d/pty.log"
PLAIN="$d/plain.log"
LC_ALL=C sed "s/${ESC}\[[0-9;?]*[A-Za-z]//g" "$LOG" > "$PLAIN" 2>/dev/null

say "== real tty frame write-through (pty, rows 24 cols 80)"
if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
    say "FAIL tty_frame: $(cat "$d/rc" 2>/dev/null)"
    fail=1
fi
# frame content: the file's line must have been drawn on the screen
if ! LC_ALL=C grep -aFq "hello world tty frame" "$PLAIN"; then
    say "FAIL tty_frame: no file content in transcript ($(wc -c < "$LOG" | tr -d ' ')B)"
    od -c "$LOG" | head -8
    fail=1
fi
# cursor addressing: full redraw positions rows via ESC[<r>;<c>H
if ! LC_ALL=C grep -aFq "${ESC}[1;1H" "$LOG"; then
    say "FAIL tty_frame: no cursor addressing (ESC[1;1H) in transcript"
    fail=1
fi

say "== real tty software cursor + mode distinction (P2-T1)"
# acceptance 2: the FIRST frame draws the caret cell — block cursor over the
# 'h' of the file's first line (NORMAL mode, caret at screen row 1 col 1).
if ! LC_ALL=C grep -aFq "${ESC}[7mh" "$LOG"; then
    say "FAIL tty_frame: no software block cursor (ESC[7m + cell char) in transcript"
    fail=1
fi
# acceptance 3: readable mode indicator that follows the mode (header tag)
if ! LC_ALL=C grep -aFq "NORMAL /" "$PLAIN"; then
    say "FAIL tty_frame: no NORMAL header tag in transcript"
    fail=1
fi
if ! LC_ALL=C grep -aFq "INSERT /" "$PLAIN"; then
    say "FAIL tty_frame: no INSERT header tag after 'i' in transcript"
    fail=1
fi
if ! LC_ALL=C grep -aFq "CMD /" "$PLAIN"; then
    say "FAIL tty_frame: no CMD header tag after ':' in transcript"
    fail=1
fi
# acceptance 1: insert mode draws the thin bar in the caret cell instead.
if ! LC_ALL=C grep -aFq "${ESC}[33m|" "$LOG"; then
    say "FAIL tty_frame: no insert-mode bar caret (ESC[33m|) in transcript"
    fail=1
fi

say "== software cursor is the ONLY cursor (no per-frame ?25h)"
# A frame must leave the native cursor hidden: if it were re-shown, the
# terminal's own block/blinking cursor would land on the very cell the
# renderer drew and mask the NORMAL/INSERT shape difference. Across a whole
# session the only ?25h allowed is term's exit restore triple (src/term.c).
n_show=$(LC_ALL=C grep -aoF "${ESC}[?25h" "$LOG" | wc -l | tr -d ' ')
if [ "${n_show:-0}" != "1" ]; then
    say "FAIL tty_frame: expected exactly 1 '${ESC}[?25h' (exit restore only), got ${n_show:-0}"
    fail=1
fi
# ... and every frame must hide it (enter + one per frame >= 4 here).
n_hide=$(LC_ALL=C grep -aoF "${ESC}[?25l" "$LOG" | wc -l | tr -d ' ')
if [ "${n_hide:-0}" -lt 4 ]; then
    say "FAIL tty_frame: expected >=4 '${ESC}[?25l' (enter + one per frame), got ${n_hide:-0}"
    fail=1
fi

[ "$fail" -eq 0 ] && say "PASS tty_frame (content + CUP + software cursor only + mode tags)"
exit "$fail"