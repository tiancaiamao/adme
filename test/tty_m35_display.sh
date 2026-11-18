#!/bin/sh
# test/tty_m35_display.sh — M3.5-A acceptance on a REAL pty.
#
# Four observations, no fixed sleeps for readiness (test/lib/pty_drive.py does
# the alt-screen/raw/first-frame handshake):
#   1. 80x24, one 200-column line plus short lines: repeated `l` must keep
#      revealing previously off-screen segments (horizontal scroll), and the
#      caret must stop at the right edge while the TEXT keeps moving;
#   2. `0` restores the left edge and lft=0 (caret in the first text column,
#      after the gutter); `$` reaches the logical end of the 200-column line
#      (the trailing END marker becomes visible, caret at the last column);
#   3. the line-number column is drawn (`1 `, `2 `, `3 `) and a CJK line's
#      first display column sits right after the gutter;
#   4. a 40x12 window must not panic and must still show the gutter: per
#      design.md §4.8 the column is hidden only when cols <= gutter width
#      (2 here), so hiding it at 40 columns would CONTRADICT the spec.
#
# Exit 77 = an unverified part could not run (no pty/python3/toolchain).
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi
TINYACTOR="${TINYACTOR:-${TA_PIN_DIR:-$HOME/project/tinyactor-pin}/tinyactor}"
if [ ! -x "$TINYACTOR" ]; then
    echo "SKIP: tinyactor not found or not executable: $TINYACTOR"
    exit 77
fi

ROWS=24
COLS=80
L20=$(printf 'l%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20)
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m35display.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT

ESC=$(printf '\033')

# Fixture: 10 unique 20-column segments (P01..P10) = 200 columns; the last
# segment ends with END so `$` has a byte-exact oracle in the frame text.
python3 - "$d/f.txt" <<'PY'
import sys
segs = ["P%02d" % i + "x" * 17 for i in range(1, 10)]
segs.append("P10" + "y" * 14 + "END")
line = "".join(segs)
assert len(line) == 200 and len(segs) == 10
with open(sys.argv[1], "wb") as f:
    f.write((line + "\nsecond\n第三行中文\n").encode("utf-8"))
PY

# Strip the enter/leave envelopes (build chatter may precede ENTER, so find
# the marker instead of assuming byte 0), then split on the frame terminator
# emitted by renderer.render(): ESC[?25h.
extract_frames() { # $1 = transcript, $2 = output prefix, prints frame count
    python3 - "$1" "$2" <<'PY'
import re, sys
blob = open(sys.argv[1], "rb").read()
start = blob.find(b"\x1b[?1049h")
end = blob.rfind(b"\x1b[?2004l")
if start < 0 or end <= start:
    sys.stderr.write("no enter/leave envelope in pty transcript\n")
    sys.exit(1)
region = blob[start:end]
parts = region.split(b"\x1b[?25h")
if not parts or parts[-1] != b"":
    sys.stderr.write("transcript does not end with a frame terminator\n")
    sys.exit(1)
for n, p in enumerate(parts[:-1], 1):
    raw = p + b"\x1b[?25h"
    open("%s%d" % (sys.argv[2], n), "wb").write(raw)
    plain = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", raw)
    open("%sp%d" % (sys.argv[2], n), "wb").write(plain)
print(len(parts) - 1)
PY
}

frame_has() { # $1 = frame, $2 = needle, $3 = label
    if LC_ALL=C grep -aFq -- "$2" "$d/fp$1"; then
        ok "$3"
    else
        bad "$3 (frame $1 lacks [$2])"
    fi
}
frame_lacks() { # $1 = frame, $2 = needle, $3 = label
    if LC_ALL=C grep -aFq -- "$2" "$d/fp$1"; then
        bad "$3 (frame $1 still has [$2])"
    else
        ok "$3"
    fi
}
frame_caret() { # $1 = frame, $2 = expected CUP, $3 = label
    printf '%s\x1b[?25h' "$2" > "$d/want.cup"
    n=$(wc -c < "$d/want.cup" | tr -d ' ')
    tail -c "$n" "$d/f$1" > "$d/got.cup"
    if cmp -s "$d/got.cup" "$d/want.cup"; then
        ok "$3: CUP $2"
    else
        bad "$3: CUP != $2"
    fi
}

say "== pty $ROWS x $COLS: 200-column line, horizontal scroll + gutter"
# 1 initial frame, 1 single-l frame, 9 batches of 20 l, then 0 / $ / jj0.
set -- --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
       --send 'l' --sleep 1
i=0
while [ "$i" -lt 9 ]; do
    set -- "$@" --send "$L20" --sleep 1
    i=$((i + 1))
done
set -- "$@" --send '0' --sleep 1 --send '$' --sleep 1 \
       --send 'jj0' --sleep 1 --send ':q!\r' \
       --shell "stty rows $ROWS cols $COLS
           sh '$PWD/scripts/adme' '$d/f.txt' 2>'$d/t.err'
           echo ADME-RC=\$? > '$d/rc'"
pty_drive "$@" > "$d/drive.log" 2>&1
if [ "$?" -ne 0 ]; then
    bad "pty session (readiness handshake or timeout)"
    cat "$d/drive.log" "$d/t.err" 2>/dev/null
else
    ok "pty session (readiness handshake + 13 key batches)"
fi
if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
    bad "editor exit status: $(cat "$d/rc" 2>/dev/null)"
    cat "$d/t.err" 2>/dev/null
fi

nf=$(extract_frames "$d/t.log" "$d/f" 2> "$d/split.err") || {
    bad "frame extraction"; cat "$d/split.err"; nf=0
}
say "   frames: $nf"
if [ "$nf" -ge 14 ]; then
    ok "one frame per settled key batch (f1 + 13 keys; :q! draws none)"
else
    bad "only $nf frames, expected >= 14"
fi

if [ "$nf" -ge 14 ]; then
    frame_has 1 "1 P01" "f1: gutter + first segment"
    frame_has 1 "2 second" "f1: second line number"
    frame_has 1 "3 第三行中文" "f1: CJK line aligned after the gutter"
    frame_lacks 1 "P05" "f1: right half off-screen"

    # Every fourth batch of 20 `l` uncovers a new 20-column segment. The
    # caret parks at the last column from f6 on while the TEXT still moves.
    frame_has 7 "P05" "f7: P05 became visible"
    frame_has 8 "P06" "f8: P06 became visible"
    frame_has 9 "P07" "f9: P07 became visible"
    frame_has 10 "P08" "f10: P08 became visible"
    frame_has 11 "P09" "f11: P09 became visible"
    frame_lacks 11 "P01" "f11: leftmost segment scrolled away"
    frame_caret 6 "${ESC}[2;80H" "f6: caret at the right edge"
    frame_caret 11 "${ESC}[2;80H" "f11: caret still at the right edge"

    frame_caret 12 "${ESC}[2;3H" "f12: 0 returns to the first text column"
    frame_has 12 "1 P01" "f12: left edge visible again"
    frame_lacks 12 "P10" "f12: right edge no longer visible"

    frame_caret 13 "${ESC}[2;80H" "f13: \$ reaches the logical end of the line"
    frame_has 13 "END" "f13: last bytes of the 200-column line are visible"
    frame_lacks 13 "P01" "f13: beginning scrolled out"

    frame_caret 14 "${ESC}[4;3H" "f14: CJK line caret starts after the gutter"
    frame_has 14 "3 第三行中文" "f14: CJK line number + text"
fi

say "== pty 12 x 40: small window does not panic; gutter follows §4.8"
d2="$d/small"
mkdir -p "$d2"
pty_drive --log "$d2/t.log" --rows 12 --cols 40 \
    --send 'l' --sleep 1 --send '$' --sleep 1 --send ':q!\r' \
    --shell "stty rows 12 cols 40
        sh '$PWD/scripts/adme' '$d/f.txt' 2>'$d2/t.err'
        echo ADME-RC=\$? > '$d2/rc'" > "$d2/drive.log" 2>&1
if [ "$?" -ne 0 ]; then
    bad "40x12 pty session"
    cat "$d2/drive.log" 2>/dev/null
fi
if [ "$(cat "$d2/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
    bad "40x12 editor exit status: $(cat "$d2/rc" 2>/dev/null)"
    cat "$d2/t.err" 2>/dev/null
else
    ok "40x12 editor exited 0 (no panic)"
fi
if LC_ALL=C grep -aqi 'panic\|fatal error' "$d2/t.err" 2>/dev/null; then
    bad "40x12 emitted a panic/fatal error"; cat "$d2/t.err"
else
    ok "40x12 no panic/fatal error"
fi
nf2=$(extract_frames "$d2/t.log" "$d2/f" 2> "$d2/split.err") || {
    bad "40x12 frame extraction"; cat "$d2/split.err"; nf2=0
}
if [ "$nf2" -ge 2 ]; then
    if LC_ALL=C grep -aFq '1 P01' "$d2/fp1"; then
        ok "40x12: gutter visible (cols=40 > gw=2, per §4.8)"
    else
        bad "40x12: gutter missing although cols=40 > gw=2"
    fi
    if [ "$nf2" -ge 3 ] && LC_ALL=C grep -aFq 'END' "$d2/fp3"; then
        ok "40x12: \$ still reveals the line end"
    else
        bad "40x12: \$ did not reveal the line end"
    fi
else
    bad "40x12: only $nf2 frames"
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m35_display (gutter + horizontal follow + 0/\$/CJK + 40x12)"
fi
exit "$fail"