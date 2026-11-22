#!/bin/sh
# test/tty_frame_full.sh (task B1 regression): the WHOLE frame must reach the
# terminal on a REAL tty — no tail bytes lost, on any screen size/content.
#
# Why a separate file from tty_frame.sh: that test's fixture is tiny, so its
# frames are <1KB and always fit the pty output queue in one write() — it can
# never see this failure. On a tty fd0/1/2 share ONE open file description, so
# the O_NONBLOCK that src/term.c sets on fd0 (for term.read's EAGAIN->poller
# path) also makes stdout non-blocking. The pty output queue holds only ~1KB,
# while a full-screen frame is ~2.0KB (24x80) to ~3.1KB (24x120): one
# non-blocking write() gets EAGAIN and the old write_all gave up (it only
# retried EINTR), silently dropping the frame TAIL — the rows past the queue,
# the caret CUP and the closing `?25h` — which is exactly the user-visible
# "cursor stays hidden / stale rows" defect.
#
# Two live-pty scenarios (24x80 and 24x120, i.e. frames ~2.0KB and >2KB, both
# past the ~1KB queue), each asserting the transcript-level invariants of a
# COMPLETE frame:
#   (a) the frame tail is "caret CUP immediately followed by ESC[?25h", and
#       that is the last thing before the leave sequence (frame tail = TAIL);
#   (b) every frame hides the cursor once and shows it once, so over the whole
#       session the ESC[?25l and ESC[?25h counts are EQUAL;
#   (c) every row of the terminal was drawn (distinct ESC[<r>;1H rows ==
#       terminal height) — a truncated frame stops half-way down the screen.
# The transcript's non-frame bookends (enter/leave sequences) are stripped
# first, so the printed frame size is the real per-frame byte count.
# Complements tty_frame.sh (content + mode tags + restore) without weakening
# any of its assertions.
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

ROWS=24
ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"

d=$(mktemp -d /tmp/adme-ttyfull.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

# Fixtures: more than a screenful, full width, so each frame is a full 24-row
# redraw — far bigger than the pty queue in one write().
awk -v w=80 'BEGIN { s = ""; for (i = 0; i < w; i++) s = s "x"; for (j = 1; j <= 30; j++) printf "%02d%s\n", j, s }' \
    > "$d/full80.txt" || exit 1
awk -v w=120 'BEGIN { s = ""; for (i = 0; i < w; i++) s = s "w"; for (j = 1; j <= 30; j++) printf "%02d%s\n", j, s }' \
    > "$d/full120.txt" || exit 1

# scenario <cols> <fixture> <tag> [min-frame-bytes]: live pty session, stripped
# frame in "$d/frame", frame byte count in $nframe, then the three invariants.
scenario() {
    sc_cols=$1
    sc_fixture=$2
    sc_tag=$3
    sc_min=${4:-0}
    say "== $sc_tag (pty ${ROWS} x ${sc_cols})"

    # Separate stderr keeps the transcript pure pty output; ':q!' is sent on its
    # own once the app is READY (alt-screen + raw mode + first frame drawn — the
    # fixed `sleep 4` this replaces lost that race on a cold start), so the session
    # is exactly enter + one full frame + leave.
    drive_rc=0
    pty_drive --log "$d/pty.log" --rows "$ROWS" --cols "$sc_cols" \
        --send ':q!\r' \
        --shell "stty rows $ROWS cols $sc_cols
        sh '$PWD/scripts/adme' '$sc_fixture' 2>'$d/err'
        echo ADME-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
    if [ "$drive_rc" -ne 0 ]; then
        say "FAIL $sc_tag: pty session rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null
        fail=1
    fi

    LOG="$d/pty.log"
    if [ ! -s "$LOG" ]; then
        say "FAIL $sc_tag: no pty transcript produced"
        cat "$d/err" 2>/dev/null
        fail=1
        return
    fi
    rc=$(cat "$d/rc" 2>/dev/null)
    if [ "$rc" != "ADME-RC=0" ]; then
        say "FAIL $sc_tag: $rc"
        cat "$d/err" 2>/dev/null
        fail=1
    fi

    # strip the enter/leave bookends (they are not frame payload); the middle
    # is the frame bytes the terminal actually received.
    head -c "$n_enter" "$LOG" > "$d/p.bin"
    tail -c "$n_leave" "$LOG" > "$d/s.bin"
    if ! cmp -s "$d/p.bin" "$d/enter.seq"; then
        say "FAIL $sc_tag: transcript does not start with the enter sequence"
        fail=1
        return
    fi
    if ! cmp -s "$d/s.bin" "$d/leave.seq"; then
        say "FAIL $sc_tag: transcript does not end with the leave sequence"
        fail=1
        return
    fi
    sz=$(wc -c < "$LOG" | tr -d ' ')
    tail -c "+$((n_enter + 1))" "$LOG" | head -c $((sz - n_enter - n_leave)) > "$d/frame"
    nframe=$(wc -c < "$d/frame" | tr -d ' ')
    say "   frame bytes received: $nframe (pty queue ~1KB => >=2 write() calls)"
    if [ "$nframe" -lt "$sc_min" ]; then
        say "FAIL $sc_tag: frame is ${nframe}B, expected >= ${sc_min}B"
        fail=1
    fi

    # (a) frame tail = caret CUP immediately followed by the cursor re-show.
    # A lost frame tail leaves the last ?25h belonging to the leave sequence
    # (preceded by ESC[?2004l, not by a CUP), which this grep rejects.
    if ! LC_ALL=C grep -aEq "${ESC}\[[0-9]+;[0-9]+H${ESC}\[\?25h\$" "$d/frame"; then
        say "FAIL $sc_tag: frame does not end with 'caret CUP + ESC[?25h'"
        LC_ALL=C tail -c 48 "$d/frame" | od -c
        fail=1
    fi

    # (b) one hide + one show per frame (plus enter's hide and the exit's show)
    # => the whole session balances. Truncation loses the frame's closing ?25h.
    n_hide=$(LC_ALL=C grep -aoF "${ESC}[?25l" "$LOG" | wc -l | tr -d ' ')
    n_show=$(LC_ALL=C grep -aoF "${ESC}[?25h" "$LOG" | wc -l | tr -d ' ')
    say "   cursor hide/show: ?25l=$n_hide ?25h=$n_show"
    if [ "${n_hide:-0}" -lt 2 ] || [ "${n_show:-0}" -ne "${n_hide:-0}" ]; then
        say "FAIL $sc_tag: hide/show imbalance (expected ?25l == ?25h, >=2), got hide=${n_hide:-0} show=${n_show:-0}"
        fail=1
    fi

    # (c) the frame reached the bottom of the screen: every row 1..$ROWS was
    # addressed with ESC[<r>;1H. A frame cut at the queue boundary only reaches
    # the first ~12 rows.
    LC_ALL=C grep -aoE "${ESC}\[[0-9]+;1H" "$d/frame" | sed "s/.*\[//; s/;1H//" | sort -n -u > "$d/rows"
    n_rows=$(wc -l < "$d/rows" | tr -d ' ')
    say "   rows drawn: $n_rows (distinct; want $ROWS)"
    if [ "${n_rows:-0}" -ne "$ROWS" ]; then
        say "FAIL $sc_tag: drawn rows ($n_rows) != terminal height ($ROWS)"
        say "   rows seen: $(tr '\n' ' ' < "$d/rows")"
        fail=1
    else
        i=1
        while [ "$i" -le "$ROWS" ]; do
            if ! grep -qx "$i" "$d/rows"; then
                say "FAIL $sc_tag: row $i never drawn"
                fail=1
            fi
            i=$((i + 1))
        done
    fi
}

say "== full-screen frame write-through on a real pty (whole-frame invariants)"
scenario 80 "$d/full80.txt" "full-screen 24x80" 2000
# the literal >=2KB case: 24 rows x 120 cols of text, one frame > 2KB
scenario 120 "$d/full120.txt" "full-screen >=2KB 24x120" 2048

[ "$fail" -eq 0 ] && say "PASS tty_frame_full (whole frame: tail CUP+?25h, ?25l == ?25h, all $ROWS rows, >2KB case)"
exit "$fail"