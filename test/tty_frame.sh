#!/bin/sh
# test/tty_frame.sh (P1-T9 M0 blocker regression, extended by P2-T1 and
# A1-R1'): the real-tty path must WRITE FRAMES to the terminal. mode "term"
# sink renders each Screen and must term.write() it — an open->:q! session
# under a pty must leave frame bytes (file content + cursor addressing) in the
# transcript, not just the enter/restore triples. Complements term_restore.sh
# (restore) with the write-through assertion.
#
# A1-R1' (native cursor + DECSCUSR — supersedes P2-T1's software cursor, on a
# REAL pty):
#   * NO caret glyph is drawn by adme any more: the old software-cursor bytes
#     (NORMAL inverse block `ESC[7m` + cell char, INSERT/CMD bar `ESC[33m|`)
#     must not appear in the transcript at all — that is the core of this
#     round (a drawn caret hid a character);
#   * the frame carries the mode's cursor SHAPE as DECSCUSR: `ESC[2 q` on the
#     NORMAL first frame, `ESC[6 q` once `i` / `:` switch to INSERT / CMD;
#   * the frame hides the native cursor and re-shows it (`?25l` ... `?25h`),
#     so every frame both hides and shows exactly once — across a session the
#     hide and show counts therefore match (enter hides once, exit shows once);
#   * pressing i re-renders with the INSERT header tag, ESC and : switch it
#     on/back — the tag stays as the fallback for terminals ignoring DECSCUSR.
# Text assertions still run on an ANSI-stripped copy (SGR/CUP bytes interrupt
# the raw transcript). Live key pacing (not a fixture); keys are paced in
# separate chunks on purpose — one chunk is one editor batch, and batched keys
# render once.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

# 前置检查（B3-fix1 A）：缺 python3 / 驱动器不在位 ⇒ 一条可照抄的 SKIP 原因 + rc 77。
# 77 不是洗绿：run_all.sh 的 case_sh 把 77 记成 FAIL（未验证的部分绝不允许看起来是绿的），
# 也避免 python3 的 127 被下游误读成"握手/会话超时"。
if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

fail=0
say() { printf '%s\n' "$*"; }

d=$(mktemp -d /tmp/adme-ttyframe.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
printf 'hello world tty frame\n' > "$d/f.txt" || exit 1

# Readiness handshake (B3): this used to be a fixed `sleep 4` before typing. A cold
# start (scripts/adme rebuilds the image, ~4.1s) outlives that guess, so the keys
# were echoed by the line discipline and the transcript no longer started with the
# enter sequence => false FAIL. Now we wait until the app really is in alt-screen +
# raw mode AND has drawn its first frame, with a bounded timeout.
drive_rc=0
pty_drive --log "$d/pty.log" --rows 24 --cols 80 \
    --send 'i' --sleep 1 --send 'X' --sleep 1 \
    --send '\e' --sleep 1 --send ':' --sleep 1 --send 'q!\n' \
    --shell "stty rows 24 cols 80
    sh '$PWD/scripts/adme' '$d/f.txt'
    echo ADME-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
if [ "$drive_rc" -ne 0 ]; then
    say "FAIL tty_frame: pty session rc=$drive_rc (readiness handshake or session timeout)"
    cat "$d/drive.err"
    fail=1
fi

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

say "== real tty native cursor shape + mode distinction (A1-R1')"
# acceptance 1: the frame sets the shape per mode — NORMAL block (`ESC[2 q`)
# and INSERT/CMD bar (`ESC[6 q`) must both show up in the session.
if ! LC_ALL=C grep -aFq "${ESC}[2 q" "$LOG"; then
    say "FAIL tty_frame: no NORMAL block shape (ESC[2 q) in transcript"
    fail=1
fi
if ! LC_ALL=C grep -aFq "${ESC}[6 q" "$LOG"; then
    say "FAIL tty_frame: no INSERT/CMD bar shape (ESC[6 q) in transcript"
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

say "== no self-drawn cursor glyph (A1-R1' core)"
# The caret is the terminal's own cursor now: neither P2-T1 software caret
# byte pattern may appear anywhere in the session.
if LC_ALL=C grep -aFq "${ESC}[7mh" "$LOG"; then
    say "FAIL tty_frame: software block caret (ESC[7m + cell char) still drawn"
    fail=1
fi
if LC_ALL=C grep -aFq "${ESC}[33m|" "$LOG"; then
    say "FAIL tty_frame: software bar caret (ESC[33m|) still drawn"
    fail=1
fi

say "== native cursor hidden + re-shown once per frame, shape reset on exit"
# Every frame brackets its redraw with ?25l ... ?25h; enter hides once and the
# exit restore shows once, so the two counts must match and be >= 4 frames.
n_show=$(LC_ALL=C grep -aoF "${ESC}[?25h" "$LOG" | wc -l | tr -d ' ')
n_hide=$(LC_ALL=C grep -aoF "${ESC}[?25l" "$LOG" | wc -l | tr -d ' ')
if [ "${n_hide:-0}" -lt 4 ]; then
    say "FAIL tty_frame: expected >=4 '${ESC}[?25l' (enter + one per frame), got ${n_hide:-0}"
    fail=1
fi
if [ "${n_show:-0}" -ne "${n_hide:-0}" ]; then
    say "FAIL tty_frame: hide/show imbalance — expected one '${ESC}[?25h' per frame, got hide=${n_hide:-0} show=${n_show:-0}"
    fail=1
fi
# exit restore: the shape must be handed back to the shell (DECSCUSR reset)
if ! LC_ALL=C grep -aFq "${ESC}[0 q" "$LOG"; then
    say "FAIL tty_frame: no DECSCUSR cursor-shape reset (ESC[0 q) in transcript"
    fail=1
fi

[ "$fail" -eq 0 ] && say "PASS tty_frame (content + CUP + native cursor/ DECSCUSR + mode tags + restore)"
exit "$fail"