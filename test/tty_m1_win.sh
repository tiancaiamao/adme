#!/bin/sh
# test/tty_m1_win.sh — task M1-T1a acceptance (real pty): the leader key (NORMAL
# `space` pending), the window model's focus moves and the lazily-created
# `+output` window, at the FRAME level.
#
# What only a real pty can pin down here (the .ta-level assertions live in
# test/m1_win_test.ta): the bytes the terminal actually receives. Two things the
# assertion-level test cannot see —
#   1. the pending leader state is VISIBLE in a frame (§2.1's "屏幕至少重绘一帧
#      以反映等在等下一个键", with a marker we can grep), and
#   2. the FOCUS is visible in the frame bytes from both ends (§2.3(6)):
#      the header's `[k/n]` AND whether the separator row is drawn in
#      dot style around the whole 80-column row.
#
# The pty runs test/m1_driver.ta, a TEST-ONLY program (spec §2.6): it is
# app/main.ta's editor assembly plus one rule — the byte 0x0e on stdin is
# swallowed and becomes `send(ed, EdOutput(M1_INJ))`, i.e. the append message
# M1-T1b's exec plumbing will send. So the injections below are real keystrokes
# at a real pty, but no user-visible key or `:` command was invented for them
# (0x0e never reaches the editor's decoder).
#
# Keys are sent only AFTER the readiness handshake (alt-screen + raw mode +
# first frame drawn), so every --send is its own settled input batch, and
# §4.4's "exactly one frame per settled input batch" makes the frame count an
# assertion too.
#
# Expected sequence (24x80; body = rows-3 = 21; with two windows the edit window
# gets edit_h(20) = 13 rows (screen rows 2..14), the separator is screen row 15,
# the output window gets out_h(20) = 7 rows (screen rows 16..22); the fixture is
# 30 lines "f00".."f29" and the injection text is "o1\no2\no3"):
#   f1  initial, one window      header "NORMAL <path>", NO separator, caret [2;4H
#   f2  ' '   leader pending     header + " [SPC]" (the pending sequence is on
#                                screen), still one window, caret unmoved, f00 intact
#   f3  ESC   cancel+absorb      byte-identical to f1 (no side effect at all)
#   f4  ' '   pending again      byte-identical to f2 (same pending state, same frame)
#   f5  'l'   key not in the     byte-identical to f1: the `l` was ABSORBED (§2.1(3)),
#            table              so the caret did not move and nothing was drawn
#   f6  0x0e  first append       the `+output` window appears BELOW but does NOT
#                                take the focus (M1.5 U2 B): header stays
#                                "NORMAL <path> [1/2]", the separator row is drawn
#                                but NOT dot-styled, "o1" drawn, caret stays [2;1H
#   f7  ' wj' focus -> output    header "+output [2/2]", dot-styled separator, caret [16;3H
#   f8  ' wj' at the bottom      no-op BUT still one frame: byte-identical to f7
#   f9  ' wk' focus -> edit      header "<path> [1/2]", the separator row no
#                                longer dot-styled (its TEXT is still there), caret [2;4H
#   f10 0x0e  append unfocused   "o3o1" (appended at the END), focus still [1/2]
#
# Exit 77 = an UNVERIFIED part of this script could not run (no pty/python3, or
# the fixture premise is gone). run_all.sh reports 77 as FAIL on purpose: an
# unverified part must never look green.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/driver_image.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

# 默认工具链 = lock sha 的安装根（与 Makefile、scripts/adme **三处同源**，
# 改一处必须同步另两处）；多版本并存：一个安装根一个 ta-<sha7> 目录，互不覆盖。
TINYACTOR="${TINYACTOR:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)}"
if [ ! -x "$TINYACTOR" ]; then
    echo "SKIP: tinyactor not found or not executable: $TINYACTOR (TINYACTOR=/path/to/tinyactor)"
    exit 77
fi

ROWS=24
COLS=80
NKEY=9                  # key batches after readiness (they become f2..f10)
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m1win.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT

# B16: compile the test-only driver ONCE per run and have every pty exec the
# cached image (tinyactor run <img>.tabc = no compile); tty_driver_image
# rebuilds it when any app/lib/test .ta is newer than the image.
drv_img=$(tty_driver_image test/m1_driver.ta) || exit 1

ESC=$(printf '\033')
RST="${ESC}[0m"
DOT_SGR="${ESC}[38;2;230;210;158m${ESC}[48;2;51;102;119m"
DOT="${RST}${DOT_SGR}"
BASE="${RST}${ESC}[38;2;230;210;158m${ESC}[48;2;27;23;32m"
SEP="${RST}${ESC}[38;2;62;53;73m${ESC}[48;2;27;23;32m"
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

# fixture: 30 lines "f00".."f29" (>= edit_h+2, so the edit pane is full)
i=0
: > "$d/f.txt"
while [ "$i" -le 29 ]; do
    printf 'f%02d\n' "$i" >> "$d/f.txt"
    i=$((i + 1))
done
if [ "$(wc -l < "$d/f.txt" | tr -d ' ')" != "30" ]; then
    say "SKIP: fixture is not 30 lines — the pane expectations below are NOT verified"
    exit 77
fi

# the injected `+output` text: two appends of "o1\no2\no3" (no trailing newline,
# so the second append lands ON the third line: "o3o1")
INJ=$(printf 'o1\no2\no3')

CTRL_N=$(printf '\016')

run_tty() {
    drive_rc=0
    M1_FILE="$d/f.txt" M1_INJ="$INJ" \
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send ' ' --sleep 1 \
        --send "$ESC" --sleep 1 \
        --send ' ' --sleep 1 \
        --send 'l' --sleep 1 \
        --send "$CTRL_N" --sleep 1 \
        --send ' wj' --sleep 1 \
        --send ' wj' --sleep 1 \
        --send ' wk' --sleep 1 \
        --send "$CTRL_N" --sleep 1 \
        --send ':q\r' \
        --shell "stty rows $ROWS cols $COLS
            '$TINYACTOR' run '$PWD/$drv_img' 2>'$d/t.err'
            echo M1-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
    if [ "$drive_rc" -ne 0 ]; then
        bad "pty session rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null
    fi
    if [ "$(cat "$d/rc" 2>/dev/null)" != "M1-RC=0" ]; then
        bad "driver run $(cat "$d/rc" 2>/dev/null)"; cat "$d/t.err"; return 1
    fi
    if [ -s "$d/t.err" ]; then
        bad "driver wrote to stderr"; cat "$d/t.err"
    fi
    if [ ! -s "$d/t.log" ]; then
        bad "empty pty transcript"; return 1
    fi
    head -c "$n_enter" "$d/t.log" > "$d/p.bin"
    tail -c "$n_leave" "$d/t.log" > "$d/s.bin"
    if ! cmp -s "$d/p.bin" "$d/enter.seq"; then
        bad "transcript does not start with the enter sequence"; return 1
    fi
    if ! cmp -s "$d/s.bin" "$d/leave.seq"; then
        bad "transcript does not end with the leave sequence"; return 1
    fi
    sz=$(wc -c < "$d/t.log" | tr -d ' ')
    tail -c "+$((n_enter + 1))" "$d/t.log" |
        head -c $((sz - n_enter - n_leave)) > "$d/t.frames"
    return 0
}

split_frames() { # $1 = blob, $2 = output prefix
    python3 - "$1" "$2" <<'PY'
import sys
blob = open(sys.argv[1], 'rb').read()
marker = b"\x1b[?25h"
parts = blob.split(marker)
if not parts or parts[-1] != b"":
    sys.stderr.write("split_frames: blob does not end with the frame marker\n")
    sys.exit(1)
body = parts[:-1]
for n, p in enumerate(body, 1):
    open("%s%d" % (sys.argv[2], n), 'wb').write(p + marker)
print(len(body))
PY
}

frame_caret() { # $1 = frame no, $2 = expected CUP, $3 = label
    printf '%s\x1b[?25h' "$2" > "$d/want.cup"
    n=$(wc -c < "$d/want.cup" | tr -d ' ')
    tail -c "$n" "$d/f$1" > "$d/got.cup"
    if cmp -s "$d/got.cup" "$d/want.cup"; then
        ok "$3: caret CUP $2"
    else
        bad "$3: caret CUP != $2 — got $(LC_ALL=C od -c "$d/got.cup" | head -1)"
    fi
}

frame_has() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/f$1"; then
        ok "$3: '$2' on screen"
    else
        bad "$3: '$2' missing"
        LC_ALL=C tail -c 160 "$d/f$1" | od -c | head -4
    fi
}

frame_lacks() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/f$1"; then
        bad "$3: '$2' is on screen but must not be"
        LC_ALL=C tail -c 160 "$d/f$1" | od -c | head -4
    else
        ok "$3: no '$2' on screen"
    fi
}

# the focused separator: the WHOLE 80-column row inside one dot-styled run
SEP_TAG='--- [win 2/2] +output'
SEP_PAD=$(printf '%*s' "$((COLS - ${#SEP_TAG}))" '' | tr ' ' '-')
SEP_PLAIN="${SEP}${SEP_TAG}${SEP_PAD}${RST}"
SEP_FOCUS="${DOT}${SEP_TAG}${SEP_PAD}${RST}"

say "== tty_m1_win (leader + windows + +output, pty ${ROWS}x${COLS}, injection via 0x0e)"

if run_tty; then
    nf=$(split_frames "$d/t.frames" "$d/f" 2> "$d/split.err")
    if [ -z "${nf:-}" ]; then
        bad "could not split the frame region"; cat "$d/split.err"
    else
        say "   frames: $nf (first draw + $NKEY key batches; ':q' may add one)"
        if [ "$nf" -ge "$((1 + NKEY))" ] && [ "$nf" -le "$((2 + NKEY))" ]; then
            ok "one frame per key batch ($nf frames for $NKEY key batches)"
        else
            bad "frame count $nf != 1 + $NKEY (+':q' frame)"
        fi

        # f1: one window — the pre-M1 frame, byte for byte (laziness §2.3(3))
        frame_caret 1 "${ESC}[2;4H" "f1 first draw"
        frame_has 1 "NORMAL $d/f.txt" "f1 first draw (header names the file)"
        frame_has 1 "f00" "f1 first draw"
        frame_has 1 "f20" "f1 first draw (one window = the whole 21-row body)"
        frame_lacks 1 "f21" "f1 first draw (30 lines, 21 drawn)"
        frame_lacks 1 "--- [win" "f1 no output window before any append"
        frame_lacks 1 "[1/2]" "f1 no focus marker with one window"
        frame_lacks 1 "[SPC" "f1 no pending marker before any key"

        # f2: `space` — pending is ON SCREEN (§2.1(1)), nothing else changes
        if cmp -s "$d/f1" "$d/f2"; then
            bad "f2 space: the frame did not change — the pending state is not visible"
        else
            ok "f2 space: the frame changed (pending is drawn)"
        fi
        frame_has 2 " [SPC]" "f2 space: pending sequence in the header"
        frame_lacks 2 "--- [win" "f2 space: no window was created"
        frame_has 2 "f00" "f2 space: no text was inserted"
        frame_caret 2 "${ESC}[2;4H" "f2 space did not move the caret"

        # f3: Esc cancels and is absorbed — the frame is back to f1 exactly
        if cmp -s "$d/f1" "$d/f3"; then
            ok "f3 ESC: cancel, absorbed, byte-identical to the frame before"
        else
            bad "f3 ESC did not restore the pre-leader frame"
            cmp "$d/f1" "$d/f3" 2>&1 | head -2
        fi

        # f4/f5: `space` again is the SAME pending frame, and a key the table
        # does not hold is absorbed — the frame is back to f1 exactly, so a
        # mutation that RUNS the unknown key cannot survive here
        if cmp -s "$d/f2" "$d/f4"; then
            ok "f4 space again: the same pending frame as f2"
        else
            bad "f4 space again is not the same frame as the first `space`"
            cmp "$d/f2" "$d/f4" 2>&1 | head -2
        fi
        frame_has 5 "NORMAL $d/f.txt" "f5 SPC then an unknown key: pending is gone"
        frame_caret 5 "${ESC}[2;4H" "f5 SPC then l: the cursor did not move"
        if cmp -s "$d/f1" "$d/f5"; then
            ok "f5 SPC then l: the unknown key was ABSORBED (frame == f1)"
        else
            bad "f5 SPC then l: the frame differs from f1 — the unknown key ran"
            cmp "$d/f1" "$d/f5" 2>&1 | head -2
        fi

        # f6 (U2 B): the first append creates +output BELOW but does NOT steal
        # the focus: the file header keeps [1/2], the separator is drawn but not
        # dot-styled, and the caret stays in the edit pane.
        frame_has 6 "NORMAL $d/f.txt [1/2]" "f6 +output appears below, focus stays in the edit pane"
        frame_has 6 "$SEP_TAG" "f6 the separator row is drawn"
        frame_has 6 "${SEP}$SEP_TAG" "f6 ... still sep-styled (it is not the focus)"
        frame_lacks 6 "${DOT}$SEP_TAG" "f6 ... and NOT dot-styled"
        frame_has 6 "o1" "f6 appended text drawn in the output pane"
        frame_has 6 "f12" "f6 the edit window shrank to edit_h = 13 rows"
        frame_lacks 6 "f13" "f6 ... so f13 is off the edit pane"
        frame_caret 6 "${ESC}[2;4H" "f6 the caret did not move into the output pane"

        # f7: `SPC w j` moves the focus DOWN into the output window
        frame_has 7 "NORMAL +output [2/2]" "f7 SPC w j focuses the output window"
        frame_has 7 "$SEP_FOCUS" "f7 separator row fully dot-styled (focus marker)"
        frame_caret 7 "${ESC}[16;3H" "f7 caret moved into the output pane"

        # f8: `SPC w j` at the BOTTOM = no-op, but one frame was still drawn
        if cmp -s "$d/f7" "$d/f8"; then
            ok "f8 SPC w j at the bottom: one frame, byte-identical (no-op)"
        else
            bad "f8 SPC w j at the bottom changed the screen"
            cmp "$d/f7" "$d/f8" 2>&1 | head -2
        fi

        # f9: `SPC w k` back to the top window
        frame_has 9 "$d/f.txt [1/2]" "f9 SPC w k from the bottom focuses the top window"
        frame_has 9 "$SEP_TAG" "f9 the separator row is still drawn"
        frame_has 9 "${SEP}$SEP_TAG" "f9 ... sep-styled again (not the focus)"
        frame_lacks 9 "${DOT}$SEP_TAG" "f9 ... and no longer dot-styled"
        frame_caret 9 "${ESC}[2;4H" "f9 caret back in the edit pane"

        # f10: append while the focus is on the EDIT window
        frame_has 10 "o3o1" "f10 append went to the END of +output (o3o1)"
        frame_has 10 "$d/f.txt [1/2]" "f10 ... and did not steal the focus"
        frame_caret 10 "${ESC}[2;4H" "f10 caret stayed in the edit pane"
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m1_win (leader pending on screen, an unknown key absorbed, focus visible in header+separator, +output created below WITHOUT stealing the focus, SPC w j/k both ways, a no-op focus move still draws one frame)"
fi
exit "$fail"