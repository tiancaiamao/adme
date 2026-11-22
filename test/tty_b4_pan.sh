#!/bin/sh
# test/tty_b4_pan.sh — task B4 acceptance (real pty): the §5.1 viewport family
# in NORMAL mode — ctrl+e / ctrl+y scroll ±1 line, ctrl+d / ctrl+u ±ceil(h/2),
# ctrl+f / ctrl+b ±h — must reach the terminal as the design's two clamp steps
# say, with the caret column untouched.
#
# What only a real pty can pin down here (the .ta-level assertions live in
# test/b4_keys_test.ta): the frame bytes the terminal actually receives. This
# script drives a 24x80 pty (body h = 21) over a 60-line fixture and checks,
# frame by frame, (a) the caret CUP column never moves (col 3 -> CUP 7 with the
# M3.5 3-wide line-number gutter) and
# (b) exactly which lines each pan puts on the screen — i.e. that a pan really
# SCROLLED (old rows gone, new rows drawn) instead of only moving the caret.
#
# The pty driver sends keys only AFTER the readiness handshake (alt-screen +
# raw mode + first frame drawn), so every --send below really is its own
# settled input batch — and design §4.4/replay.ta's rule "exactly one frame per
# settled input batch" then makes the frame count itself an assertion. (That
# handshake is exactly why this case cannot be driven through the paced-pipe
# `--virtual` sink: writes into a pipe accumulate while the process is still
# starting up, so they arrive as one batch — measured, see the report.)
#
# Expected sequence (0-based; LINE i is the fixture's i-th line "lNN.....", i.e.
# i=0 -> "l01....."; top = first visible line, cur = caret line; the buffer has
# one extra implicit trailing empty line, so the last line index is 60):
#   f1  initial            top 0   cur 0    caret CUP [2;4H
#   f2  l l l (col 0 -> 3) top 0   cur 0    caret CUP [2;7H
#   f3  ctrl+f  top 0->21           cur 0 -> 21  (pulled to the new TOP edge)
#               => rows l22..l42; l21/l43 must be gone
#   f4  ctrl+b  top 21->0           cur 21 -> 20 (pulled to the new BOTTOM edge)
#               => rows l01..l21; l22 gone
#   f5  ctrl+e  top 0->1            cur 20 -> 20 (unchanged, still visible)
#               => rows l02..l22; l01 gone
#   f6  ctrl+y  top 1->0            cur 20 -> 20   => l01 back
#   f7  ctrl+d  top 0->11 (h/2)     cur 20 -> 20   => rows l12..l32; l11 gone
#   f8  ctrl+u  top 11->0           cur 20 -> 20   => rows l01..l21; l32 gone
#   f9  80 x j (to the very last line)  => the view is at the bottom
#               (top = nlines-h = 40), caret on the last BODY row (CUP row 22);
#               the caret sits on the implicit trailing empty line, so its
#               column is 0 (CUP col 4: gutter only) — `j` clamped it there, not the pan.
#   f10 k      cur 60 -> 59         => caret one row up, same window (CUP 21;4)
#   f11 l l l  col 0 -> 3           => caret CUP [21;7H (still no scroll)
#   f12 ctrl+f at the bottom = no-op but ONE frame: top' = min(40+21, 40) = 40
#               and cur' = clamp(59, 40, 60) = 59, so f12 must be byte-identical
#               to f11 — and the key must still draw it (frame count +1).
#   f13 ctrl+b  top 40->19          cur 59 -> 39 (clamped to the new window's
#               BOTTOM edge) => rows l20..l40; l19/l41 gone; col still 3.
#
# Exit 77 = an UNVERIFIED part of this script could not run (no pty/python3, or
# the fixture premise is gone). run_all.sh reports 77 as FAIL on purpose: an
# unverified part must never look green.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

ROWS=24
COLS=80
BODY=21                 # screen.body_h(24) — header row + 21 body rows + status
NKEY=12                 # key batches after readiness (they become f2..f13)
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-b4pan.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"

ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

# fixture: 60 lines of 8 bytes each ("l01.....", ...). 8 bytes keeps column 3 a
# legal NORMAL caret column on every line, so "the pan never moves the column"
# is observable in every frame below.
i=1
: > "$d/pan.txt"
while [ "$i" -le 60 ]; do
    printf 'l%02d.....\n' "$i" >> "$d/pan.txt"
    i=$((i + 1))
done
if [ "$(wc -l < "$d/pan.txt" | tr -d ' ')" != "60" ]; then
    say "SKIP: fixture is not 60 lines — the pan expectations below are NOT verified"
    exit 77
fi

CTRL_B=$(printf '\002')
CTRL_D=$(printf '\004')
CTRL_E=$(printf '\005')
CTRL_F=$(printf '\006')
CTRL_U=$(printf '\025')
CTRL_Y=$(printf '\031')
J80=$(printf '%080d' 0 | tr '0' 'j')

run_tty() {
    drive_rc=0
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send 'lll' --sleep 1 \
        --send "$CTRL_F" --sleep 1 \
        --send "$CTRL_B" --sleep 1 \
        --send "$CTRL_E" --sleep 1 \
        --send "$CTRL_Y" --sleep 1 \
        --send "$CTRL_D" --sleep 1 \
        --send "$CTRL_U" --sleep 1 \
        --send "$J80" --sleep 1 \
        --send 'k' --sleep 1 \
        --send 'lll' --sleep 1 \
        --send "$CTRL_F" --sleep 1 \
        --send "$CTRL_B" --sleep 1 \
        --send ':q!\r' \
        --shell "stty rows $ROWS cols $COLS
            sh '$PWD/scripts/adme' '$d/pan.txt' 2>'$d/t.err'
            echo ADME-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
    if [ "$drive_rc" -ne 0 ]; then
        bad "pty session rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null
    fi
    if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
        bad "real tty run $(cat "$d/rc" 2>/dev/null)"; cat "$d/t.err"; return 1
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

# split the frame region into $d/f1..fN (one file per frame, marker included)
# and print N. python3 is already a hard dependency of the pty driver
# (pty_available above) and splitting on the 6-byte frame terminator ESC[?25h
# is not something POSIX sh can do byte-exactly.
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
        ok "$3: row '$2' on screen"
    else
        bad "$3: row '$2' missing"
        LC_ALL=C tail -c 120 "$d/f$1" | od -c | head -3
    fi
}

frame_lacks() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/f$1"; then
        bad "$3: row '$2' still on screen"
    else
        ok "$3: row '$2' scrolled off"
    fi
}

say "== tty_b4_pan: §5.1 viewport family on a real pty (pty $ROWS x $COLS, h=$BODY)"

if run_tty; then
    nf=$(split_frames "$d/t.frames" "$d/f" 2> "$d/split.err")
    if [ -z "${nf:-}" ]; then
        bad "could not split the frame region"; cat "$d/split.err"
    else
        say "   frames: $nf (first draw + $NKEY key batches; ':q!' may add one)"
        if [ "$nf" -ge "$((1 + NKEY))" ] && [ "$nf" -le "$((2 + NKEY))" ]; then
            ok "one frame per key batch ($nf frames for $NKEY key batches)"
        else
            bad "frame count $nf != 1 + $NKEY (+':q!' frame)"
        fi

        # f1: the first draw — line 1 column 0, the top of the file
        frame_caret 1 "${ESC}[2;4H" "f1 first draw"
        frame_has 1 "l01" "f1 first draw"
        frame_lacks 1 "l22" "f1 first draw"

        # f2: col 0 -> 3 (`lll`), no scroll
        frame_caret 2 "${ESC}[2;7H" "f2 3x l (caret col 3)"
        frame_has 2 "l01" "f2 3x l (no scroll)"

        # f3: ctrl+f — top 0 -> 21, caret pulled to the new top edge (line 22)
        frame_caret 3 "${ESC}[2;7H" "f3 ctrl+f (caret at the new top edge)"
        frame_has 3 "l22" "f3 ctrl+f"
        frame_has 3 "l42" "f3 ctrl+f (last body row = top+h-1)"
        frame_lacks 3 "l21" "f3 ctrl+f"
        frame_lacks 3 "l43" "f3 ctrl+f"

        # f4: ctrl+b — exact inverse; caret pulled to the new BOTTOM edge (line 21)
        frame_caret 4 "${ESC}[22;7H" "f4 ctrl+b (caret at the new bottom edge)"
        frame_has 4 "l01" "f4 ctrl+b"
        frame_has 4 "l21" "f4 ctrl+b"
        frame_lacks 4 "l22" "f4 ctrl+b"

        # f5: ctrl+e — ONE line scroll; the caret line is already visible
        frame_caret 5 "${ESC}[21;7H" "f5 ctrl+e (caret line kept, one row up)"
        frame_has 5 "l02" "f5 ctrl+e"
        frame_has 5 "l22" "f5 ctrl+e"
        frame_lacks 5 "l01" "f5 ctrl+e"

        # f6: ctrl+y — back; caret line still kept
        frame_caret 6 "${ESC}[22;7H" "f6 ctrl+y (back to the bottom edge)"
        frame_has 6 "l01" "f6 ctrl+y"
        frame_lacks 6 "l22" "f6 ctrl+y"

        # f7: ctrl+d — half a body (ceil(21/2) = 11 lines)
        frame_caret 7 "${ESC}[11;7H" "f7 ctrl+d (caret line kept, 11 rows up)"
        frame_has 7 "l12" "f7 ctrl+d (top was 0, now 11)"
        frame_has 7 "l32" "f7 ctrl+d (last body row)"
        frame_lacks 7 "l11" "f7 ctrl+d"
        frame_lacks 7 "l33" "f7 ctrl+d"

        # f8: ctrl+u — back to the top, caret line kept
        frame_caret 8 "${ESC}[22;7H" "f8 ctrl+u (back to the bottom edge)"
        frame_has 8 "l01" "f8 ctrl+u"
        frame_lacks 8 "l32" "f8 ctrl+u"

        # f9: 80 x j — the view sits at the very bottom, caret on the last row
        frame_caret 9 "${ESC}[22;4H" "f9 80x j (caret on the last body row)"
        frame_has 9 "l60" "f9 80x j (last fixture line)"
        frame_has 9 "l41" "f9 80x j (top = nlines-h = 40)"
        frame_lacks 9 "l40" "f9 80x j"
        frame_lacks 9 "l01" "f9 80x j"

        # f10: k — one line up, same window
        frame_caret 10 "${ESC}[21;4H" "f10 k (caret one row up)"
        frame_has 10 "l41" "f10 k (window unchanged)"
        frame_lacks 10 "l40" "f10 k"

        # f11: l l l — col 0 -> 3
        frame_caret 11 "${ESC}[21;7H" "f11 3x l (caret col 3)"

        # f12: ctrl+f at the bottom — no-op (both clamps already maximal) BUT
        # the key still draws exactly one frame, byte-identical to f11.
        frame_caret 12 "${ESC}[21;7H" "f12 ctrl+f at the bottom (no-op)"
        if cmp -s "$d/f11" "$d/f12"; then
            ok "f12 ctrl+f at the bottom = one frame, byte-identical to the one before"
        else
            bad "f12 ctrl+f at the bottom redrew different bytes"
            cmp "$d/f11" "$d/f12" 2>&1 | head -2
        fi

        # f13: ctrl+b — top clamped up, caret pulled to the new bottom edge
        frame_caret 13 "${ESC}[22;7H" "f13 ctrl+b (caret at the new bottom edge)"
        frame_has 13 "l20" "f13 ctrl+b (top 40 -> 19)"
        frame_has 13 "l40" "f13 ctrl+b (last body row = top+h-1 = 39)"
        frame_lacks 13 "l19" "f13 ctrl+b"
        frame_lacks 13 "l41" "f13 ctrl+b"

        # every PAN frame (f3..f8, f12, f13) ends at CUP column 7: the family
        # must not touch the caret column. f9/f10 are the `j`/`k` frames, whose
        # column 0 comes from the trailing empty line, not from a pan.
        colbad=0
        for k in 2 3 4 5 6 7 8 11 12 13; do
            grep -qF -- ";7H" "$d/f$k" || colbad=$((colbad + 1))
        done
        if [ "$colbad" -eq 0 ]; then
            ok "the pan family never moved the caret column (CUP col 7 throughout)"
        else
            bad "$colbad frame(s) do not end at a CUP column of 7"
        fi
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_b4_pan (§5.1 viewport family: ±1/±ceil(h/2)/±h with both clamp steps, column kept, bottom no-op still draws one frame)"
fi
exit "$fail"