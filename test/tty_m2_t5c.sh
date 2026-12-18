#!/bin/sh
# test/tty_m2_t5c.sh — M2-T5c real-pty acceptance (SIGWINCH -> Resize -> geometry).
#
# What only a real pty can pin down here (the .ta-level assertions live in
# test/m2_t5_test.ta): TIOCSWINSZ actually sends SIGWINCH, the C self-pipe /
# term.wait_resize() watcher actually delivers one `Resize`, and the BYTES the
# terminal receives put the vertical gutter at the recomputed display column:
#
#   session r: 24x80 `SPC w v` -> gutter 41; --resize 24 60 -> 31;
#              --resize 24 80 -> 41 again (PASSIVE resize writes no weight).
#   session w: 24x79 + 20 `漢` (40 display columns, 60 bytes) in a 39-column
#              pane -> gutter 40, 18 whole glyphs in the 36-column text area
#              left after the M3.5 line-number column, no partial glyph and no
#              byte-count drift. Same odd-width truncation case as before.
#
# The T5b grid parser had three known holes (bare ESC[H, combined SGR, ESC[K).
# frame_grid() below handles all three and prints a hand-computed cross-check:
# the gutter is ceil(cols/2)+1 because sa = ceil((cols-1)/2) and the gutter is
# the next display column. The right pane's text starts 4 columns later (one
# separator + a 3-wide line-number column). Both are computed in SHELL ARITHMETIC,
# not read back from the implementation's layout dump.
#
# This script is invoked by test/tty_m2_t5.sh at the end of that case so the
# delivery suite still registers 56 cases (M8 + M3-T1). It can also be run directly.
#
# Exit 77 = an UNVERIFIED part of this script could not run (no pty/python3,
# or the fixture premise is gone); run_all.sh reports 77 as FAIL on purpose.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/driver_image.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

TINYACTOR="${TINYACTOR:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)}"
if [ ! -x "$TINYACTOR" ]; then
    echo "SKIP: tinyactor not found or not executable: $TINYACTOR (TINYACTOR=/path/to/tinyactor)"
    exit 77
fi

ROWS=24
COLS=80
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m2t5c.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT

# B16: compile the test-only driver ONCE per run and have every pty exec the
# cached image (tinyactor run <img>.tabc = no compile); tty_driver_image
# rebuilds it when any app/lib/test .ta is newer than the image.
drv_img=$(tty_driver_image test/m1_driver.ta) || exit 1

ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

run_tty() { # $1=log tag, $2=cols, rest = pty_drive steps
    tag=$1; tcols=$2; shift 2
    drive_rc=0
    M1_FILE="$FIXTURE" \
    pty_drive --log "$d/$tag.log" --rows "$ROWS" --cols "$tcols" \
        "$@" \
        --shell "stty rows $ROWS cols $tcols
            '$TINYACTOR' run '$PWD/$drv_img' 2>'$d/$tag.err'
            echo M1-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
    if [ "$drive_rc" -ne 0 ]; then
        bad "pty session $tag rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null
        return 1
    fi
    if [ "$(cat "$d/rc" 2>/dev/null)" != "M1-RC=0" ]; then
        bad "driver run $(cat "$d/rc" 2>/dev/null)"; cat "$d/$tag.err"; return 1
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
for n, p in enumerate(parts[:-1], 1):
    open("%s%d" % (sys.argv[2], n), 'wb').write(p + marker)
print(len(parts) - 1)
PY
}

frame_grid() { # $1 = frame file, $2 = 1-based screen row
    python3 - "$1" "$2" <<'PY'
import re, sys, unicodedata
s = open(sys.argv[1], 'rb').read().decode('utf-8', 'replace')
want = int(sys.argv[2])
grid, row, col, inv = {}, 0, 0, False
i, n = 0, len(s)
# T5b parser holes fixed here: bare ESC[H (empty params => 1;1), combined SGR
# (a LIST of params, with 0/27 clearing inverse), and ESC[K (0/1/2 modes).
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
        sys.exit('frame_grid: unknown escape at %d' % i)
    params, final = m.groups()
    if final == 'H':
        ps = [int(x) if x else 1 for x in params.split(';')] if params.strip() else [1, 1]
        row = ps[0]
        col = (ps[1] if len(ps) > 1 else 1) - 1


    elif final == 'K':
        mode = int(params) if params.strip().isdigit() else 0
        if mode == 2:
            grid.pop(row, None)
        elif mode == 1:
            for c in [c for c in grid.get(row, {}) if c <= col]:
                del grid[row][c]
        else:
            for c in [c for c in grid.get(row, {}) if c >= col]:
                del grid[row][c]
    elif final == 'm':
        ps = [int(x) for x in params.split(';') if x.isdigit()] if params.strip() else [0]
        for p in ps:
            if p == 0 or p == 27:
                inv = False
            elif p == 7:
                inv = True
    i = m.end()
cells = grid.get(want, {})
g = sorted(c for c, (ch, _) in cells.items() if ch == '|')
if len(g) != 1:
    sys.exit('frame_grid: row %d has %d gutter cells' % (want, len(g)))
gc = g[0]
right = [c for c in sorted(cells) if c > gc and cells[c][0] != ' ']
if not right:
    sys.exit('frame_grid: no right-pane text on row %d' % want)
# M3.5: the first token right of the separator is the right pane's line-number
# digit; the next one is its first text cell (which is what these assertions
# have always been about).
if len(right) < 2 or not cells[right[0]][0].isdigit():
    sys.exit('frame_grid: right pane has no line-number cell on row %d' % want)
rc = right[1]
ng = sum(1 for c, (ch, _) in cells.items() if c < gc and ch == '\u6f22')
prev = cells.get(gc - 1) if gc > 0 else None
last = ord(prev[0]) if prev is not None else -1
# gutter(1-based), right text(1-based), inverse, right cp, #漢 before gutter,
# cp of the cell just left of the separator (-1 when the pane ends in blank)
print('%d %d %d %d %d %d' % (gc + 1, rc + 1, 1 if cells[gc][1] else 0,
                             ord(cells[rc][0]), ng, last))
PY
}

assert_grid() { # $1 frame, $2 row, $3 cols, $4 right cp, $5 #漢, $6 last cp, $7 label
    ag_file=$1; ag_row=$2; ag_cols=$3; ag_cp=$4; ag_ng=$5; ag_last=$6; ag_label=$7
    ag_got=$(frame_grid "$ag_file" "$ag_row" 2>&1)
    ag_rc=$?
    if [ "$ag_rc" -ne 0 ]; then
        bad "$ag_label — display-grid parse failed: $ag_got"
        return
    fi
    set -- $ag_got
    ag_want_right=$((ag_cols + 4))
    if [ "$1" = "$ag_cols" ] && [ "$2" = "$ag_want_right" ] && [ "$3" = "0" ] &&
       [ "$4" = "$ag_cp" ] && [ "$5" = "$ag_ng" ] && [ "$6" = "$ag_last" ]; then
        ok "$ag_label (gutter=$1, right text=$2, no SGR, cp=$4, 漢=$5, last=$6)"
    else
        bad "$ag_label — got gutter=$1 right text=$2 inv=$3 cp=$4 漢=$5 last=$6; want $ag_cols $ag_want_right 0 $ag_cp $ag_ng $ag_last"
    fi
}

say "== tty_m2_t5c (real SIGWINCH + odd-width CJK truncation)"

# ---- session r: the real signal path, 80 -> 60 -> 80 ---------------------
i=0; : > "$d/f.txt"
while [ "$i" -le 59 ]; do printf 'f%02d\n' "$i" >> "$d/f.txt"; i=$((i + 1)); done
FIXTURE="$d/f.txt"
if run_tty r "$COLS" \
        --send ' wv' --sleep 1 \
        --resize 24 60 --sleep 1 \
        --resize 24 80 --sleep 1 \
        --send ':q\r' --sleep 1; then
    nr=$(split_frames "$d/r.frames" "$d/r" 2> "$d/split.err")
    if [ -z "${nr:-}" ]; then
        bad "could not split the resize-session frames"; cat "$d/split.err"
    else
        say "   frames: $nr (initial + split + 2 real resizes + exit)"
        if [ "$nr" -ge 4 ]; then
            ok "resize session has at least the 4 expected drawn frames"
        else
            bad "resize session has only $nr frames; want >= 4"
        fi
        for spec in "2 80 f2-after-split" "3 60 f3-after-WINCH-60" "4 80 f4-back-to-80"; do
            set -- $spec
            rf=$1; rcols=$2; rlabel=$3
            # HAND COMPUTATION: sa = avail - floor(avail/2) = ceil((cols-1)/2);
            # the 1-based gutter display column is sa + 1 == cols/2 + 1.
            eg=$((rcols / 2 + 1))
            if grep -qF -- "[1/2]" "$d/r$rf"; then
                ok "$rlabel: header still reports the two-pane tree"
            else
                bad "$rlabel: no [1/2] focus marker in the frame"
            fi
            assert_grid "$d/r$rf" 2 "$eg" 102 0 32 \
                "$rlabel: hand-computed gutter=$eg, right text $((eg + 4))"
        done
        # 60 and 80 frames must be byte-identical: they used to be before the
        # shrink, so a passive resize that wrote a weight would show up here.
        if cmp -s "$d/r2" "$d/r4"; then
            ok "R4: the frame after 80->60->80 is byte-identical to the first 80"
        else
            bad "R4: 80->60->80 changed frame bytes (passive resize wrote state?)"
        fi
    fi
fi

# ---- session w: 79 columns, 20 漢 (60 bytes / 40 display columns) --------
WC=79
python3 - "$d/w.txt" <<'PY'
import sys
with open(sys.argv[1], 'w') as f:
    f.write(u'\u6f22' * 20 + '\n')
    for i in range(29):
        f.write('f%02d\n' % i)
PY
if [ "$(python3 -c 'import sys;print(len(open(sys.argv[1],"rb").read().split(b"\n")[0]))' "$d/w.txt")" != "60" ]; then
    bad "the CJK fixture's first line is not 60 bytes — truncation assertions are NOT verified"
else
    FIXTURE="$d/w.txt"
    if run_tty w "$WC" \
            --send ' wv' --sleep 1 \
            --send ':q\r' --sleep 1; then
        nw=$(split_frames "$d/w.frames" "$d/w" 2> "$d/split2.err")
        if [ -z "${nw:-}" ]; then
            bad "could not split the CJK-session frames"; cat "$d/split2.err"
        else
            # 20 漢 = 60 bytes = 40 display columns; a 39-column pane must show
            # 19 whole glyphs (38 cols) + one blank (col 39), then the gutter at
            # display col 40 (its text area is 39-3=36 columns, i.e. 18 glyphs). A byte-counting renderer put it at col 61.
            egw=$((WC / 2 + 1))
            if grep -qF -- "[1/2]" "$d/w2"; then
                ok "W1: 79-column vertical split reports [1/2]"
            else
                bad "W1: no [1/2] focus marker in the 79-column frame"
            fi
            assert_grid "$d/w2" 2 "$egw" 28450 18 -1 \
                "W2: 20 漢 truncates to 18 whole glyphs in the 36-column text area; gutter=$egw (no byte drift)"
            assert_grid "$d/w2" 3 "$egw" 102 0 32 \
                "W3: the ASCII line in the same frame has the same gutter=$egw"
        fi
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m2_t5c (real WINCH 80->60->80 gutter 41/31/41; 79x20漢 truncates at 18 glyphs after the M3.5 gutter)"
fi
exit "$fail"