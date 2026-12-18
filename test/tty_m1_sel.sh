#!/bin/sh
# test/tty_m1_sel.sh — task M1-T2 acceptance (REAL pty): the selection is VISIBLE.
#
# The .ta-level assertions (test/m1_sel_test.ta) pin the model and the exact
# column interval per body row; only a real pty can pin the BYTES a terminal
# receives — that is what "反显" means (design §4.7.3: the hard requirement of
# this task, not an option):
#
#     the selected cells must be inside one dot SGR ... ESC[0m run, and the
#     cells just outside it must NOT be.
#
# So every needle below is a complete dot run — `${DOT}` + the exact
# expected text + `${ESC}[0m`. One column too many and the run's text no longer
# matches the needle; one column too few and it does not match either.
#
# The pty runs test/m1_driver.ta (the same test-only program tty_m1_win.sh uses:
# app/main.ta's editor assembly plus the 0x0e/0x0f injections, neither of which
# is used here — this test only presses real keys from §5.1).
#
# Fixture (3 lines, so the whole body fits in 24 rows):
#     echo hi
#     "quoted txt" here
#     src/exec.ta:12 x
#
# Expected sequence (24x80; body = rows-3 = 21 rows, body starts at screen row 2):
#   f1  first draw     header "NORMAL <path>", NO dot SGR anywhere, caret [2;3H
#   f2  'V'            line 1 fully dot: dot SGRecho hi ESC[0m
#   f3  'j'            lines 1 and 2 dot (linewise both ends)
#   f4  'k'            back to line 1 only — line 2's run is gone
#   f5  ESC            no run at all, and the frame is BYTE-IDENTICAL to f1
#   f6  'll'           caret [2;5H, no run (a motion alone selects nothing)
#   f7  '0vll'         charwise from column 0: exactly 3 columns — dot SGRech ESC[0m
#   f8  '*'            already a Range => no-op, byte-identical to f7
#   f9  ESC            back to Cur, byte-identical to f6 (same caret, no run)
#   f10 'j*'           on the quote: exactly the 10 bytes inside — dot SGRquoted txt ESC[0m
#   f11 ESC            back to Cur, no run (the caret stays on the moving end)
#   f12 'j*'           the path with its :address — dot SGRsrc/exec.ta:12 ESC[0m
#
# Exit 77 = an UNVERIFIED part of this script could not run (no pty/python3).
# run_all.sh reports 77 as FAIL on purpose: an unverified part must never look
# green.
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
NKEY=11                 # key batches after readiness (they become f2..f12)
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m1sel.XXXXXX) || exit 1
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

# fixture: the three lines the frame expectations name
printf 'echo hi\n' > "$d/s.txt"
printf '"quoted txt" here\n' >> "$d/s.txt"
printf 'src/exec.ta:12 x\n' >> "$d/s.txt"
if [ "$(wc -l < "$d/s.txt" | tr -d ' ')" != "3" ]; then
    say "SKIP: fixture is not 3 lines — the row expectations below are NOT verified"
    exit 77
fi

run_tty() {
    drive_rc=0
    M1_FILE="$d/s.txt" M1_INJ="" \
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send 'V' --sleep 1 \
        --send 'j' --sleep 1 \
        --send 'k' --sleep 1 \
        --send "$ESC" --sleep 1 \
        --send 'll' --sleep 1 \
        --send '0vll' --sleep 1 \
        --send '*' --sleep 1 \
        --send "$ESC" --sleep 1 \
        --send 'j*' --sleep 1 \
        --send "$ESC" --sleep 1 \
        --send 'j*' --sleep 1 \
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
    python3 -u - "$1" "$2" <<'PY'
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
        LC_ALL=C tail -c 200 "$d/f$1" | od -c | head -6
    fi
}

frame_lacks() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/f$1"; then
        bad "$3: '$2' is on screen but must not be"
        LC_ALL=C tail -c 200 "$d/f$1" | od -c | head -6
    else
        ok "$3: no '$2' on screen"
    fi
}

frame_same() { # $1 $2 = frame nos, $3 = label
    if cmp -s "$d/f$1" "$d/f$2"; then
        ok "$3: frames f$1 and f$2 are byte-identical"
    else
        bad "$3: frames f$1 and f$2 differ"
        cmp "$d/f$1" "$d/f$2" 2>&1 | head -2
    fi
}

say "== tty_m1_sel (selection dot style, pty ${ROWS}x${COLS}, real keys only)"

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

        # f1: nothing selected => the frame is the pre-T2 frame, with NO dot
        # run anywhere (that is also §4.4's "选区基线帧" — the byte-identical
        # baseline seen from the terminal side)
        frame_has 1 "NORMAL $d/s.txt" "f1 first draw (header names the file)"
        frame_has 1 "echo hi" "f1 first draw"
        frame_lacks 1 "$DOT_SGR" "f1 no selection => not one dot SGR in the frame"
        frame_caret 1 "${ESC}[2;3H" "f1 first draw"

        # f2: `V` — the whole line, inside ONE dot run
        frame_has 2 "${DOT}echo hi${RST}" "f2 V dots exactly the whole line"
        frame_caret 2 "${ESC}[2;3H" "f2 the cursor stayed on the line"

        # f3: `j` — linewise both ends, so line 2 joins the selection
        frame_has 3 "${DOT}echo hi${RST}" "f3 V+j keeps line 1 dot"
        frame_has 3 "${DOT}\"quoted txt\" here${RST}" "f3 ... and dots line 2 too"

        # f4: `k` — the range shrinks: line 2 is plain again
        frame_has 4 "${DOT}echo hi${RST}" "f4 V+j+k still dots line 1"
        frame_lacks 4 "${DOT}\"quoted txt\" here" "f4 ... and line 2 is NOT dot any more"

        # f5: ESC drops the range — back to the very frame of f1
        frame_same 5 1 "f5 ESC leaves the selection (and only the selection)"
        frame_lacks 5 "$DOT_SGR" "f5 no dot SGR at all"

        # f6: two motions, no selection — control for f7/f9
        frame_caret 6 "${ESC}[2;5H" "f6 ll moved the caret"
        frame_lacks 6 "$DOT_SGR" "f6 ... and a motion alone selects nothing"

        # f7: the charwise proof — 3 COLUMNS, not the line
        frame_has 7 "${DOT}ech${BASE}" "f7 vll dots exactly 3 columns (0:3)"
        frame_lacks 7 "${DOT}echo" "f7 ... not 4 columns (an off-by-one would show echo)"
        frame_lacks 7 "${DOT}echo hi" "f7 ... and not the whole line"
        frame_caret 7 "${ESC}[2;5H" "f7 the moving end is the caret"

        # f8: `*` on an existing Range changes nothing — not a single byte
        frame_same 8 7 "f8 * on an existing Range is a no-op"

        # f9: ESC again — same caret, no run
        frame_same 9 6 "f9 ESC back to Cur (same caret, no run)"

        # f10: `*` on `"quoted txt"` — exactly the bytes INSIDE the quotes
        frame_has 10 "${DOT}quoted txt${BASE}" "f10 * dots exactly the 10 bytes inside the quotes"
        frame_lacks 10 "${DOT}\"quoted txt\"" "f10 ... the quotes themselves are NOT inverted"
        frame_has 10 "${BASE}\" here" "f10 ... and the closing quote + text stay outside the run"

        # f11: ESC on that range — the row is plain again, caret where it was
        frame_lacks 11 "$DOT_SGR" "f11 ESC leaves the selection (no dot SGR)"
        frame_caret 11 "${ESC}[3;13H" "f11 ... the caret stays on the object's last char (display col 12)"

        # f12: `*` on the path — the :address stays inside the selection
        frame_has 12 "${DOT}src/exec.ta:12${BASE}" "f12 * dots the path WITH its :address"
        frame_has 12 "${BASE} x" "f12 ... and stops before the blank"
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m1_sel (V/V+j linewise runs, charwise 3-column run, ESC restores the exact frame, * dots exactly the quoted bytes and the path, no dot SGR without a selection)"
fi
exit "$fail"