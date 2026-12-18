#!/bin/sh
# test/tty_m2_t5.sh — task M2-T5 acceptance (real pty): the window TREE at the
# frame level (design §4.7.8): splits, the vertical gutter column, close.
#
# What only a real pty can pin down here (the .ta-level assertions live in
# test/m2_t5_test.ta): the BYTES the terminal receives for a split frame —
#   1. the horizontal separator row's exact text (tag + dash padding to the
#      full 80 columns) and whether it is drawn in dot-styled video (dot SGR ...
#      ESC[0m) exactly when the focus is in the pane below it;
#   2. the caret CUP of each leaf after splits / geometric moves / closes —
#      the caret must sit inside the focus leaf's solved rectangle;
#   3. the vertical split's ASCII gutter column (plain `|`, no SGR) with the
#      right pane's own line-number column at 43 and its first text cell at 45
#      (w_a=40, one separator column, w_b=39; M3.5 adds a 3-wide gutter).
#
# T5b-FIX2 adds session 3: a CJK first line (15 `漢` = 30 display columns but
# 45 bytes). The gutter must still be at DISPLAY column 41 and the right pane
# at 45 after the right pane's own line-number column; the assertion decodes UTF-8 and counts wide chars as 2 columns, so a
# byte-counting frame cannot make it green.
#
# The pty runs test/m1_driver.ta (the TEST-ONLY program, spec §2.6); no
# injection is used here — every frame comes from real leader keystrokes.
#
# Expected sequence (24x80; body = rows-3 = 21 rows, screen rows 2..22; after
# `SPC w s` the two FILE panes split the body EVENLY (10 + 1 + 10 — the out_h
# share belongs to `+output` only): top rows 2..11 (f00..f09), separator row
# 12, bottom rows 13..22 (f00..f09); fixture = 30 lines "f00".."f29"):
#   f1  initial, one window       header "NORMAL <path>", caret [2;4H
#   f2  ' ws'  split below        header [1/2], separator row drawn NOT dot-styled,
#                                 caret stays [2;1H, top pane clipped to f09
#   f3  ' wj'  focus below        header [2/2], separator row fully dot-styled,
#                                 caret [13;4H
#   f4  ' wk'  focus above        separator drawn but not dot-styled, caret [2;4H
#   f5  ' wv'  vertical split     header [1/3], gutter `|` column, right pane
#                                 numbers from 43, text from 45, caret [2;4H
#   f6  ' wl'  geometric right    header [2/3] (the right-top leaf), caret
#                                 [2;42H — inside that leaf's rectangle
#   f7  ' wc'  close the leaf     sibling subtree takes over, focus lands on its
#                                 DFS-first leaf ([1/2]), caret back [2;1H
#   f8  ' wc'  close again        one window: plain header, no separator, the
#                                 whole 21-row body is back (f20 drawn, f21 not)
#   f9  :q                       exit
#
# Exit 77 = an UNVERIFIED part of this script could not run (no pty/python3,
# or the fixture premise is gone). run_all.sh reports 77 as FAIL on purpose.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/driver_image.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

# 默认工具链 = lock sha 的安装根（与 Makefile、scripts/adme **三处同源**，
# 改一处必须同步另一处）；多版本并存：一个安装根一个 ta-<sha7> 目录，互不覆盖。
TINYACTOR="${TINYACTOR:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)}"
if [ ! -x "$TINYACTOR" ]; then
    echo "SKIP: tinyactor not found or not executable: $TINYACTOR (TINYACTOR=/path/to/tinyactor)"
    exit 77
fi

ROWS=24
COLS=80
NKEY=8                  # key batches after readiness (they become f2..f9)
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m2t5.XXXXXX) || exit 1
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

# fixture: 30 lines "f00".."f29" (>= edit_h+2, so every pane is full)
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

# the horizontal separator row after `SPC w s`: tag (the pane NAME is the
# file's path) + dashes to column 80
SEP_TAG='--- [win 2/2] '"$d/f.txt"
SEP_PAD=$(printf '%*s' "$((COLS - ${#SEP_TAG}))" '' | tr ' ' '-')
SEP_PLAIN="${SEP}${SEP_TAG}${SEP_PAD}${RST}"
SEP_FOCUS="${DOT}${SEP_TAG}${SEP_PAD}${RST}"

run_tty() { # $1 = pty log tag (t/g); the pty_drive step args are passed as $2..
    tag=$1; shift
    drive_rc=0
    M1_FILE="$FIXTURE" \
    pty_drive --log "$d/$tag.log" --rows "$ROWS" --cols "$COLS" \
        "$@" \
        --shell "stty rows $ROWS cols $COLS
            '$TINYACTOR' run '$PWD/$drv_img' 2>'$d/$tag.err'
            echo M1-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
    if [ "$drive_rc" -ne 0 ]; then
        bad "pty session rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null
    fi
    if [ "$(cat "$d/rc" 2>/dev/null)" != "M1-RC=0" ]; then
        bad "driver run $(cat "$d/rc" 2>/dev/null)"; cat "$d/t.err"; return 1
    fi
    if [ -s "$d/$tag.err" ]; then
        bad "driver wrote to stderr"; cat "$d/$tag.err"
    fi
    if [ ! -s "$d/$tag.log" ]; then
        bad "empty pty transcript"; return 1
    fi
    head -c "$n_enter" "$d/$tag.log" > "$d/p.bin"
    tail -c "$n_leave" "$d/$tag.log" > "$d/s.bin"
    if ! cmp -s "$d/p.bin" "$d/enter.seq"; then
        bad "transcript does not start with the enter sequence"; return 1
    fi
    if ! cmp -s "$d/s.bin" "$d/leave.seq"; then
        bad "transcript does not end with the leave sequence"; return 1
    fi
    sz=$(wc -c < "$d/$tag.log" | tr -d ' ')
    tail -c "+$((n_enter + 1))" "$d/$tag.log" |
        head -c $((sz - n_enter - n_leave)) > "$d/$tag.frames"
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

frame_caret() { # $1 = frame prefix (f/g), $2 = frame no, $3 = expected CUP, $4 = label
    printf '%s\x1b[?25h' "$3" > "$d/want.cup"
    n=$(wc -c < "$d/want.cup" | tr -d ' ')
    tail -c "$n" "$d/$1$2" > "$d/got.cup"
    if cmp -s "$d/got.cup" "$d/want.cup"; then
        ok "$4: caret CUP $3"
    else
        bad "$4: caret CUP != $3 — got $(LC_ALL=C od -c "$d/got.cup" | head -1)"
    fi
}

frame_has() { # $1 = frame prefix, $2 = frame no, $3 = needle, $4 = label
    if grep -qF -- "$3" "$d/$1$2"; then
        ok "$4"
    else
        bad "$4 — frame is missing: $3"
    fi
}

frame_lacks() { # $1 = frame prefix, $2 = frame no, $3 = needle, $4 = label
    if grep -qF -- "$3" "$d/$1$2"; then
        bad "$4 — frame should NOT contain: $3"
    else
        ok "$4"
    fi
}

# Parse one frame into a display-column grid. The needle assertions above are
# byte-level; here we must COUNT COLUMNS the way a terminal does: decode UTF-8,
# give East-Asian W/F chars two cells and combining chars zero, and follow CUP /
# EL / SGR so each row's cells land at their real display columns.
# Prints: <gutter 1-based col> <first non-space col after it> <dot-styled 0/1> <cp>
frame_cols() { # $1 = frame file, $2 = 1-based screen row
    python3 - "$1" "$2" <<'PY'
import re, sys, unicodedata
s = open(sys.argv[1], 'rb').read().decode('utf-8', 'replace')
want = int(sys.argv[2])
grid, row, col, inv = {}, 0, 0, False
i, n = 0, len(s)
esc = re.compile(r'\x1b\[([0-9;? ]*)([A-Za-z])')
while i < n:
    if s[i] != '\x1b':
        ch = s[i]
        if unicodedata.combining(ch):
            w = 0
        elif unicodedata.east_asian_width(ch) in ('W', 'F'):
            w = 2
        else:
            w = 1 if ord(ch) >= 32 else 0
        if row == want and w:
            grid.setdefault(row, {})[col] = (ch, inv)
        col += w
        i += 1
        continue
    m = esc.match(s, i)
    if not m:
        sys.exit('frame_cols: unknown escape at %d' % i)
    params, final = m.groups()
    if final == 'H':
        row, col = int(params.split(';')[0]), 0
    elif final == 'K':
        grid.pop(row, None)
    elif final == 'm':
        inv = (params == '7')
    i = m.end()
cells = grid.get(want, {})
g = sorted(c for c, (ch, _) in cells.items() if ch == '|')
if len(g) != 1:
    sys.exit('frame_cols: row %d has %d gutter cells' % (want, len(g)))
gc = g[0]
right = [c for c in sorted(cells) if c > gc and cells[c][0] != ' ']
if not right:
    sys.exit('frame_cols: no right-pane text on row %d' % want)
# M3.5: the right pane has its OWN line-number gutter. The first token after
# the ASCII separator is that number; the second is the pane's first text cell.
if len(right) < 2 or not cells[right[0]][0].isdigit():
    sys.exit('frame_cols: right pane has no line-number cell on row %d' % want)
rc = right[1]
print('%d %d %d %d' % (gc + 1, rc + 1, 1 if cells[gc][1] else 0, ord(cells[rc][0])))
PY
}

assert_gutter() { # $1 frame, $2 row, $3 col, $4 right col, $5 right cp, $6 label
    af_frame=$1; af_row=$2; af_g=$3; af_r=$4; af_cp=$5; af_label=$6
    af_got=$(frame_cols "$af_frame" "$af_row" 2>&1)
    af_rc=$?
    if [ "$af_rc" -ne 0 ]; then
        bad "$af_label — display-grid parse failed: $af_got"
        return
    fi
    set -- $af_got
    if [ "$1" = "$af_g" ] && [ "$2" = "$af_r" ] && [ "$3" = "0" ] && [ "$4" = "$af_cp" ]; then
        ok "$af_label (gutter=$1, right=$2, no SGR, cp=$4)"
    else
        bad "$af_label — got gutter=$1 right=$2 inv=$3 cp=$4; want $af_g $af_r 0 $af_cp"
    fi
}

say "== tty_m2_t5 (window tree: split / gutter / close, pty ${ROWS}x${COLS})"
FIXTURE="$d/f.txt"

if run_tty t \
        --send ' ws' --sleep 1 \
        --send ' wj' --sleep 1 \
        --send ' wk' --sleep 1 \
        --send ' wv' --sleep 1 \
        --send ' wl' --sleep 1 \
        --send ' wc' --sleep 1 \
        --send ' wc' --sleep 1 \
        --send ':q\r' --sleep 1; then
    nf=$(split_frames "$d/t.frames" "$d/f" 2> "$d/split.err")
    if [ -z "${nf:-}" ]; then
        bad "could not split the frame region"; cat "$d/split.err"
    else
        say "   frames: $nf (first draw + $NKEY key batches, the last being ':q' —\
 a clean exit draws no extra frame, so 1 + ($NKEY - 1) batches, +1 tolerance)"
        if [ "$nf" -ge "$NKEY" ] && [ "$nf" -le "$((1 + NKEY))" ]; then
            ok "one frame per key batch ($nf frames for $NKEY key batches)"
        else
            bad "frame count $nf not in [$NKEY, $((1 + NKEY))]"
        fi

        # f1: one window — the pre-M1 frame, byte for byte
        frame_caret f 1 "${ESC}[2;4H" "f1 first draw"
        frame_has f 1 "NORMAL $d/f.txt" "f1 first draw (header names the file)"
        frame_lacks f 1 "--- [win" "f1 no separator before any split"
        frame_lacks f 1 "[1/2]" "f1 no focus marker with one window"

        # f2: `SPC w s` — split below, the focus KEEPS the top pane
        frame_has f 2 "NORMAL $d/f.txt [1/2]" "f2 split below: focus keeps the top ([1/2])"
        frame_has f 2 "$SEP_TAG" "f2 the separator row is drawn"
        frame_has f 2 "${SEP}$SEP_TAG" "f2 ... sep-styled (the focus is above it)"
        frame_lacks f 2 "${DOT}$SEP_TAG" "f2 ... and NOT dot-styled"
        frame_has f 2 "f09" "f2 the top pane keeps 10 rows (f09 is its last)"
        frame_lacks f 2 "f10" "f2 ... so f10 is off both panes"
        frame_caret f 2 "${ESC}[2;4H" "f2 the caret did not move"

        # f3: `SPC w j` — geometric down into the new pane
        frame_has f 3 "NORMAL $d/f.txt [2/2]" "f3 SPC w j focuses the pane below"
        frame_has f 3 "$SEP_FOCUS" "f3 separator row fully dot-styled (focus marker)"
        frame_caret f 3 "${ESC}[13;4H" "f3 caret moved into the bottom pane (row 13)"

        # f4: `SPC w k` — back up
        frame_has f 4 "NORMAL $d/f.txt [1/2]" "f4 SPC w k focuses the pane above"
        frame_has f 4 "$SEP_TAG" "f4 the separator row is still drawn"
        frame_has f 4 "${SEP}$SEP_TAG" "f4 ... sep-styled again"
        frame_lacks f 4 "${DOT}$SEP_TAG" "f4 ... and no longer dot-styled"
        frame_caret f 4 "${ESC}[2;4H" "f4 caret back in the top pane"

        # f5: `SPC w v` — vertical split: ASCII gutter, no SGR. The old
        # `frame_lacks dot SGR|` needle was green even on the byte-shifted
        # frame; the display-grid check below pins its real column, plainness
        # and the right pane's start column instead.
        frame_has f 5 "NORMAL $d/f.txt [1/3]" "f5 vertical split: focus keeps the left ([1/3])"
        assert_gutter "$d/f5" 2 41 45 102 \
            "f5 the ASCII gutter is a plain '|' at display column 41; right text at 45"
        frame_caret f 5 "${ESC}[2;4H" "f5 the caret stays in the left leaf"

        # f6: `SPC w l` — geometric right: caret INSIDE the right leaf's rect
        frame_has f 6 "NORMAL $d/f.txt [2/3]" "f6 SPC w l focuses the right leaf ([2/3] at column 42)"
        frame_caret f 6 "${ESC}[2;45H" "f6 caret at column 45 (the right leaf's text starts there)"

        # f7: `SPC w c` — the sibling SUBTREE takes over, focus = its DFS-first
        frame_has f 7 "NORMAL $d/f.txt [1/2]" "f7 close: sibling subtree takes over ([1/2])"
        frame_caret f 7 "${ESC}[2;4H" "f7 caret lands on the subtree's DFS-first leaf (row 2)"

        # f8: `SPC w c` again — one window, the pre-M1 frame is back
        frame_has f 8 "NORMAL $d/f.txt" "f8 close: one window (plain header)"
        frame_lacks f 8 "--- [win" "f8 no separator with one window"
        frame_has f 8 "f20" "f8 the whole 21-row body is back (f20 drawn)"
        frame_lacks f 8 "f21" "f8 ... and f21 is clipped again"
                frame_caret f 8 "${ESC}[2;4H" "f8 caret at the first body row"
    fi
fi

# ---- session 2: the NESTED separator's dot-styled segment (T5b-FIX1 teeth) ----
# The pre-fix renderer parked every separator cell's dot-styled run at column 1
# (cells carried cell-relative offsets; compose_row never shifted them), and
# hung an SGR dot-styled on the vertical gutter itself. Both bugs are invisible
# to session 1's byte needles, so this second pty session pins:
#   g1  initial, one window
#   g2  ' wv'  vertical split    header [1/2]; the WHOLE frame contains ZERO
#                                dot SGR (gutter = plain ASCII, no horizontal
#                                separator, no selection, native cursor)
#   g3  ' wl'  focus right       header [2/2], caret [2;45H
#   g4  ' wj'  edge no-op        header still [2/2], but a frame IS drawn
#   g5  ' ws'  split the right   header [2/3]; the nested separator row starts
#                 leaf (focus      at column 42 and is NOT dot-styled (focus is
#                 keeps top)       the pane ABOVE it)
#   g6  ' wj'  focus below       header [3/3]; the nested separator IS dot-styled
#                                 and the dot-styled run starts AT the tag text
#                                 (dot SGR immediately before "--- [win 3/3]"),
#                                 i.e. at column 42 - not at column 1
#   g7  :q                      exit
NKEY2=6
if run_tty g \
        --send ' wv' --sleep 1 \
        --send ' wl' --sleep 1 \
        --send ' wj' --sleep 1 \
        --send ' ws' --sleep 1 \
        --send ' wj' --sleep 1 \
        --send ':q\r' --sleep 1; then
    ng=$(split_frames "$d/g.frames" "$d/g" 2> "$d/split2.err")
    if [ -z "${ng:-}" ]; then
        bad "could not split the nested-session frames"; cat "$d/split2.err"
    else
        countdot() { python3 -c 'import sys; print(open(sys.argv[1], "rb").read().count(b"\x1b[38;2;51;102;119m"))' "$1"; }
        nd=$(countdot "$d/g2")
        if [ "$nd" = "0" ]; then
            ok "g2 T5b-FIX1 (a): the vertical-split frame has ZERO dot SGR (the gutter is sep, not selected)"
        else
            bad "g2 T5b-FIX1 (a): the vertical-split frame carries $nd dot SGR — the gutter must not be selected"
        fi
        frame_has g 2 "NORMAL $d/f.txt [1/2]" "g2 vertical split ([1/2])"
        frame_caret g 3 "${ESC}[2;45H" "g3 focus right: caret at column 45"
        frame_has g 4 "NORMAL $d/f.txt [2/2]" "g4 edge SPC-w-j is a no-op (header unchanged)"
        frame_has g 5 "NORMAL $d/f.txt [2/3]" "g5 nested split: focus keeps the top-right ([2/3])"
        frame_lacks g 5 "${DOT}--- [win 3/3]" "g5 ... its separator is NOT dot-styled (focus is above it)"
        frame_has g 6 "NORMAL $d/f.txt [3/3]" "g6 focus moves below the nested separator ([3/3])"
        frame_has g 6 "${DOT}$(printf '%s' "--- [win 3/3] $d/f.txt" | cut -c1-39)" \
            "g6 T5b-FIX1 (b): the nested separator's dot-styled run STARTS at its tag, not at column 1"
        # T5c: the nested split lives in the 2-leaf right subtree, so that
        # subtree now owns 2/3 of 79 columns = 52; it starts at column 29.
        frame_caret g 6 "${ESC}[13;32H" "g6 caret inside the bottom-right leaf (row 13, column 32 = leaf start 29 + M3.5 gutter 3)"
    fi
fi

# ---- session 3: CJK content must not shift the vertical gutter (T5b-FIX2) ----
# line 1 = 15 * 漢: 30 display columns, 45 bytes. ` SPC w v` gives w_a=40,
# a gutter at display column 41 and right-pane text from column 45 (the
# right pane has its own 3-wide line-number column). The old
# byte-based advance put the gutter at 31; no byte-needle assertion can see
# that, so this session asserts on a decoded display grid.
cjk=''
i=1
while [ "$i" -le 15 ]; do cjk="${cjk}漢"; i=$((i + 1)); done
: > "$d/cjk.txt"
printf '%s\n' "$cjk" > "$d/cjk.txt"
i=1
while [ "$i" -le 29 ]; do printf 'f%02d\n' "$i" >> "$d/cjk.txt"; i=$((i + 1)); done
if [ "$(wc -l < "$d/cjk.txt" | tr -d ' ')" != "30" ]; then
    bad "the CJK fixture is not 30 lines — the display-grid assertions below are NOT verified"
fi
FIXTURE="$d/cjk.txt"
if run_tty c \
        --send ' wv' --sleep 1 \
        --send ':q\r' --sleep 1; then
    nc=$(split_frames "$d/c.frames" "$d/c" 2> "$d/split3.err")
    if [ -z "${nc:-}" ]; then
        bad "could not split the CJK-session frames"; cat "$d/split3.err"
    else
        frame_has c 2 "NORMAL $d/cjk.txt [1/2]" "c2 CJK fixture: vertical split keeps the left pane"
        # 28450 = U+6F22 (漢): the right pane's first cell must be that char.
        assert_gutter "$d/c2" 2 41 45 28450 \
            "c2 CJK line: gutter at column 41, right text at 45 (wide char decoded)"
        # Same frame, ASCII line: identical geometry (only the bytes differ).
        assert_gutter "$d/c2" 3 41 45 102 \
            "c2 ASCII line in the same frame: the same display columns"
    fi
fi

# ---- session 4: T5c real SIGWINCH + odd-width CJK truncation (nested case) ----
# Registered as ONE extra session inside this script so `make test` keeps its
# 55-case contract (M8); run test/tty_m2_t5c.sh directly for a focused check.
say "== tty_m2_t5c (nested: real WINCH resize + 79x20漢 truncation)"
if sh "$PWD/test/tty_m2_t5c.sh"; then
    ok "tty_m2_t5c nested case passed"
else
    bad "tty_m2_t5c nested case failed"
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m2_t5 (split keeps the focus pane, separator bytes + dot-styled marker AT THE TAG COLUMN in nested layouts, gutter column at 42 with zero dot SGR, close: sibling subtree + DFS-first leaf, single-window frame restored)"
fi
exit "$fail"
