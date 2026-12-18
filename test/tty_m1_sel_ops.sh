#!/bin/sh
# test/tty_m1_sel_ops.sh — task M1.1 acceptance (REAL pty): selection -> OPERATION.
#
# test/m1_sel_ops_test.ta pins the model (the bytes left in the buffer, the undo
# transactions, the register); only a real pty can pin what a user SEES after
# `d`/`c`/`x`, `SPC w c` and `:kill` (design §4.7.4). This script asserts on the
# bytes a terminal receives, frame by frame:
#
#   * `d` on an empty selection removes exactly ONE character on screen and
#     leaves no dot run; `x` draws the SAME bytes (it is an alias);
#   * `u` puts the character back, and the `d`/`u`/`x`/`u` sequence is
#     byte-symmetric (f3 == f5, the "alias" claim, f4 == f6);
#   * `v` shows the dot run on the character under the cursor, each `l`
#     GROWS it, and `v l l d` deletes exactly the selected characters (the
#     screen line gets shorter and no dot run survives);
#   * `V` shows the dot run, `V d` removes the whole line WITH its newline —
#     the next line moves up into row 2 and the run is gone;
#   * `V c` removes the same line WITH its newline and enters INSERT there
#     (header tag changes, the typed byte lands on the now-empty line), and ONE
#     `u` after Esc brings the line back AND drops the typed byte (§4.2);
#   * `c` on an empty selection replaces one character and enters INSERT (the
#     header tag changes), and ONE `u` after Esc brings the line back — the
#     delete and the typed bytes are one transaction (§4.2);
#   * a frame with `exec: killed` reaches the status line, the `+output` window
#     and its collected output SURVIVE the kill, no frame ever says
#     `exec: exit 0` (a killed child keeps 143), and the rest of the script
#     never prints (the whole tree was TERMed);
#   * `SPC w j` then `SPC w c` closes the focus window: the separator and the
#     pane's text leave the screen, the survivor takes the FULL body back, the
#     next append re-shows the SAME window with the text that was there before
#     (closing only hides) WITHOUT taking the focus (M1.5 U2 B: an append never
#     moves the focus, so the `SPC w j` is what a user would press), and the file
#     on disk is never touched.
#
# The pty runs test/m1_driver.ta (the same test-only program the other tty_m1_*
# scripts use: app/main.ta's assembly plus the 0x0e/0x0f injections) with
# M1_FILE/M1_INJ/M1_EXEC set; every step below is a real key batch from §5.1 —
# the injections only create `+output` / start the child without inventing a
# user-visible key.
#
# Fixture (4 lines: three of text + the script the kill phase runs):
#     hello world
#     second line
#     third line
#     printf AA; sleep 5; printf ZZ
# "AA" is on screen once (the script line) until the child prints it (twice);
# "ZZ" is built by the child from two single "Z" prints, so "ZZ" on screen can
# only mean the 2nd chunk arrived — that is what proves the kill reached the
# descendant tree instead of waiting for the child to finish.
#
# Phase 1 is deterministic: 22 single-byte batches = 22 frames after the first
# draw, so f2..f23 have fixed meanings (the `v`/`V c` batches are APPENDED, so
# f2..f13 keep the numbers they had). The child's chunks make the frame
# numbers of phase 2 unpredictable, so every phase-2 check SEARCHES for the
# frame that carries the evidence.
#
# The buffer is dirty by then (phase 1 edited it), so the session ends with
# `:q!` — `:q` correctly refuses, and that refusal is not what this test is about.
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
NPHASE1=22              # key batches whose frame numbers are fixed
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m1ops.XXXXXX) || exit 1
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
RST="${ESC}[0m"
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

CTRL_N=$(printf '\016')
CTRL_O=$(printf '\017')
INJ=$(printf 'o1\no2')
# The 2nd chunk is "ZZ" built from two single "Z" prints: the command TEXT (on
# screen, and echoed again by sh's "Terminated: 15 ( ... )" diagnostic) then
# never contains "ZZ" itself, so "ZZ on screen" can only come from the child.
XSC='printf AA; sleep 5; printf Z; printf Z'

# fixture: the three text lines the frame expectations name, then the script
printf 'hello world\n' > "$d/s.txt"
printf 'second line\n' >> "$d/s.txt"
printf 'third line\n' >> "$d/s.txt"
printf '%s\n' "$XSC" >> "$d/s.txt"
cp "$d/s.txt" "$d/s.want"
if [ "$(wc -l < "$d/s.txt" | tr -d ' ')" != "4" ]; then
    say "SKIP: fixture is not 4 lines — the expectations below are NOT verified"
    exit 77
fi

run_tty() {
    drive_rc=0
    M1_FILE="$d/s.txt" M1_INJ="$INJ" M1_EXEC="$XSC" \
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send 'l' --sleep 0.6 \
        --send 'd' --sleep 0.6 \
        --send 'u' --sleep 0.6 \
        --send 'x' --sleep 0.6 \
        --send 'u' --sleep 0.6 \
        --send 'V' --sleep 0.6 \
        --send 'd' --sleep 0.6 \
        --send 'u' --sleep 0.6 \
        --send 'c' --sleep 0.6 \
        --send 'Q' --sleep 0.6 \
        --send "$ESC" --sleep 0.6 \
        --send 'u' --sleep 0.6 \
        --send 'v' --sleep 0.6 \
        --send 'l' --sleep 0.6 \
        --send 'l' --sleep 0.6 \
        --send 'd' --sleep 0.6 \
        --send 'u' --sleep 0.6 \
        --send 'V' --sleep 0.6 \
        --send 'c' --sleep 0.6 \
        --send 'xyzw' --sleep 0.6 \
        --send "$ESC" --sleep 0.6 \
        --send 'u' --sleep 0.6 \
        --send "$CTRL_O" --wait '+output' \
        --send ':kill\r' --sleep 0.6 \
        --sleep 5.5 \
        --send ' wj' --sleep 0.6 \
        --send 'j' --sleep 0.6 \
        --send ' wc' --sleep 0.8 \
        --send "$CTRL_N" --sleep 0.8 \
        --send ':q!\r' \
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

first_frame_with() { # $1 = needle, $2 = start frame (default 1) -> number or empty
    i=${2:-1}
    while [ "$i" -le "$nf" ]; do
        if grep -qF -- "$1" "$d/f$i"; then printf '%s\n' "$i"; return 0; fi
        i=$((i + 1))
    done
    return 1
}

last_frame_with() { # $1 = needle -> highest frame number carrying it
    i=$nf
    while [ "$i" -ge 1 ]; do
        if grep -qF -- "$1" "$d/f$i"; then printf '%s\n' "$i"; return 0; fi
        i=$((i - 1))
    done
    return 1
}

first_frame_lacking() { # $1 = needle, $2 = start frame -> number or empty
    i=${2:-1}
    while [ "$i" -le "$nf" ]; do
        if ! grep -qF -- "$1" "$d/f$i"; then printf '%s\n' "$i"; return 0; fi
        i=$((i + 1))
    done
    return 1
}

count_str() { # $1 = frame no, $2 = needle -> number of occurrences
    grep -oF -- "$2" "$d/f$1" | wc -l | tr -d ' '
}

frame_has() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/f$1"; then
        ok "$3: '$2' on screen (f$1)"
    else
        bad "$3: '$2' missing from f$1"
        LC_ALL=C tail -c 200 "$d/f$1" | od -c | head -6
    fi
}

frame_lacks() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/f$1"; then
        bad "$3: '$2' is on screen (f$1) but must not be"
        LC_ALL=C tail -c 200 "$d/f$1" | od -c | head -6
    else
        ok "$3: no '$2' on screen (f$1)"
    fi
}

frame_same() { # $1 $2 = frame nos, $3 = label
    if cmp -s "$d/f$1" "$d/f$2"; then
        ok "$3: f$1 and f$2 are byte-identical"
    else
        bad "$3: f$1 and f$2 differ"
        cmp "$d/f$1" "$d/f$2" 2>&1 | head -2
    fi
}

frame_caret() { # $1 = frame no, $2 = expected CUP, $3 = label
    printf '%s\x1b[?25h' "$2" > "$d/want.cup"
    n=$(wc -c < "$d/want.cup" | tr -d ' ')
    tail -c "$n" "$d/f$1" > "$d/got.cup"
    if cmp -s "$d/got.cup" "$d/want.cup"; then
        ok "$3: caret CUP $2 (f$1)"
    else
        bad "$3: caret CUP != $2 in f$1 — got $(LC_ALL=C od -c "$d/got.cup" | head -1)"
    fi
}

check_count() { # $1 = frame no, $2 = needle, $3 = want, $4 = label
    g=$(count_str "$1" "$2")
    if [ "$g" = "$3" ]; then
        ok "$4: '$2' exactly $3 time(s) (f$1)"
    else
        bad "$4: '$2' appears $g time(s) in f$1, want $3"
    fi
}

say "== tty_m1_sel_ops (selection -> d/c/x, SPC w c, :kill; pty ${ROWS}x${COLS})"

if run_tty; then
    nf=$(split_frames "$d/t.frames" "$d/f" 2> "$d/split.err")
    if [ -z "${nf:-}" ]; then
        bad "could not split the frame region"; cat "$d/split.err"
    else
        say "   frames: $nf ($NPHASE1 key batches + first draw in phase 1; then"
        say "           the child's chunks, the kill, the close and the re-show)"
        if [ "$nf" -ge "$((1 + NPHASE1))" ]; then
            ok "phase 1 drew one frame per key batch (>= $((1 + NPHASE1)) frames)"
        else
            bad "only $nf frames: phase 1 alone needs $((1 + NPHASE1))"
        fi

        # ---------------- phase 1: d / u / x / V d / c ----------------
        frame_has 1 "NORMAL $d/s.txt" "f1 first draw (header names the file, NORMAL)"
        frame_has 1 "hello world" "f1 the first line is on screen"
        frame_has 1 "third line" "f1 ... and so is the last"
        frame_lacks 1 "$DOT_SGR" "f1 nothing is selected"
        frame_lacks 1 "+output" "f1 +output does not exist yet"

        frame_caret 2 "${ESC}[2;4H" "f2 'l' moved the caret (a motion alone selects nothing)"
        frame_lacks 2 "$DOT_SGR" "f2 ... no dot run"

        frame_has 3 "hllo world" "f3 'd' deleted exactly one character"
        frame_lacks 3 "hello world" "f3 ... and only that one (the rest of the line is intact)"
        frame_lacks 3 "$DOT_SGR" "f3 ... no dot run survives the operation"
        frame_caret 3 "${ESC}[2;4H" "f3 ... the caret stays at the deletion point"

        frame_has 4 "hello world" "f4 'u' put the character back"
        frame_same 3 5 "f5 'x' is an ALIAS: it draws the same bytes as 'd'"
        frame_same 4 6 "f6 'u' after 'x' is the symmetric frame of f4"

        frame_has 7 "${DOT}hello world${RST}" "f7 'V' dotted exactly the whole line"
        frame_lacks 8 "hello world" "f8 'V d' removed the line from the screen"
        frame_has 8 "second line" "f8 ... the next line took its place"
        frame_lacks 8 "$DOT_SGR" "f8 ... and the dot run is gone"
        frame_has 9 "hello world" "f9 'u' brought the line back"
        frame_lacks 9 "$DOT_SGR" "f9 ... with no selection left"

        frame_has 10 "INSERT $d/s.txt" "f10 'c' on an empty selection entered INSERT"
        frame_has 10 "ello world" "f10 ... after deleting exactly one character"
        frame_lacks 10 "hello world" "f10 ... (only the first one)"
        frame_has 11 "Qello world" "f11 the typed byte landed at the deletion point"
        frame_has 12 "NORMAL $d/s.txt" "f12 Esc left INSERT"
        frame_has 13 "hello world" "f13 ONE 'u' restored the delete AND the typed byte"
        frame_lacks 13 "Qello" "f13 ... both halves are gone (they were one transaction)"

        # v l l d: a charwise selection GROWS on screen, then it deletes
        frame_has 14 "${DOT}h${BASE}" "f14 'v' dotted exactly the character under the cursor"
        frame_has 14 "NORMAL $d/s.txt" "f14 ... and stayed in NORMAL (a pending operator only)"
        frame_has 15 "${DOT}he${BASE}" "f15 'l' grew the dot run to two characters"
        frame_has 16 "${DOT}hel${BASE}" "f16 a second 'l' grew it to three"
        frame_has 17 "lo world" "f17 'd' deleted exactly the three selected characters"
        frame_lacks 17 "hello world" "f17 ... and the screen line got shorter"
        frame_lacks 17 "$DOT_SGR" "f17 ... with the dot run gone"
        frame_caret 17 "${ESC}[2;3H" "f17 ... and the caret at the deletion start"
        frame_has 18 "hello world" "f18 ONE 'u' put all three characters back"
        frame_lacks 18 "$DOT_SGR" "f18 ... with no selection left"

        # V c: the line goes (with its newline) and INSERT starts there
        frame_has 19 "${DOT}hello world${RST}" "f19 'V' dotted exactly the whole line"
        frame_has 20 "INSERT $d/s.txt" "f20 'V c' deleted the line and entered INSERT"
        frame_lacks 20 "hello world" "f20 ... the line is on screen no longer"
        frame_has 20 "second line" "f20 ... the next line moved up into row 1"
        # The typed marker is FOUR bytes on purpose: a single byte would also
        # match the random mktemp suffix in the header path and make the
        # `frame_lacks` below vacuously red.
        frame_has 21 "xyzw" "f21 the typed bytes landed on the emptied line"
        frame_lacks 21 "hello world" "f21 ... which is still empty of the old text"
        frame_has 22 "NORMAL $d/s.txt" "f22 Esc left INSERT"
        frame_has 22 "xyzw" "f22 ... and kept the typed bytes"
        frame_has 23 "hello world" "f23 ONE 'u' restored the line AND dropped the typed bytes"
        frame_lacks 23 "xyzw" "f23 ... both halves are gone (they were one transaction)"

        # ---------------- phase 2: :kill on a real child ----------------
        # Frame numbering is the child's to decide (its chunks and the exit each
        # draw), so every claim below is anchored on a SEARCH, not an index:
        # `re` (the re-show) is the only frame carrying "o1", and the close is
        # the first frame after the kill with no "+output" on screen at all.
        if m=$(first_frame_with "+output"); then
            ok "f$m 0x0f ran the script: +output exists"
            frame_has "$m" "NORMAL $d/s.txt [1/2]" "f$m ... below the file window, and the FILE keeps the focus (U2 B)"
            check_count "$m" 'AA' 2 "f$m the child's first chunk is in the pane (AA twice: the line + the row)"
            if k=$(first_frame_with "exec: killed"); then
                ok "f$k ':kill' reached the status line"
                frame_has "$k" "+output" "f$k ... the output window is still there (a kill keeps windows)"
                if aft=$(last_frame_with "+output"); then :
                fi
                if re=$(last_frame_with "o1"); then
                    ok "f$re the next append RE-SHOWED the window closed by 'SPC w c'"
                    frame_has "$re" "NORMAL $d/s.txt [1/2]" "f$re ... as the second window again, without stealing the focus (U2 B)"
                    frame_has "$re" 'AA' "f$re ... with the text the child put there BEFORE the close"
                    frame_has "$re" 'o1' "f$re ... and the new append"
                    if s=$(first_frame_lacking '+output' $((k + 1))); then
                        ok "f$s 'SPC w c' closed the focus window (no '+output' left on screen)"
                        frame_has "$s" "third line" "f$s ... the file window has the full body back"
                        frame_lacks "$s" "$DOT_SGR" "f$s ... and it is a plain window (no dot run)"
                        if [ "$s" -lt "$re" ]; then
                            ok "'SPC w c' hid the window BEFORE the re-show (f$s < f$re)"
                        else
                            bad "the close frame (f$s) is not before the re-show (f$re)"
                        fi
                    else
                        bad "every frame after the kill still shows '+output': 'SPC w c' did nothing"
                    fi
                    # the frame right before the close is the one drawn 5.5s after
                    # the kill: the child is long dead there, and it still shows
                    # nothing beyond the 1st chunk.
                    if [ "$s" -gt "$((k + 1))" ]; then
                        check_count "$((s - 1))" 'ZZ' 0 \
                            "f$((s - 1)) 5.5s after the kill the 2nd chunk is STILL absent (the tree was TERMed, not awaited)"
                        frame_has "$((s - 1))" "exec: killed" "f$((s - 1)) ... the status line still says killed, never exit 0"
                    fi
                else
                    bad "no frame shows 'o1': closing +output threw its buffer away"
                fi
            else
                bad "no frame shows 'exec: killed': :kill did not report the kill"
            fi
        else
            bad "no frame shows '+output': the script never ran"
        fi
        if [ -z "$(first_frame_with 'exec: exit 0')" ]; then
            ok "no frame ever claims 'exec: exit 0' (a killed child is never faked green)"
        else
            bad "a frame shows 'exec: exit 0': the killed child's code was faked"
        fi

        # the file on disk must be untouched by all of this
        if cmp -s "$d/s.txt" "$d/s.want"; then
            ok "the file on disk is byte-identical (no operation wrote it)"
        else
            bad "the file changed"
            cmp "$d/s.txt" "$d/s.want" 2>&1 | head -2
        fi
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m1_sel_ops (d/c/x/v act on the selection on a real terminal, V d removes the line, c/V c enter INSERT with one undo, :kill reports exec: killed and keeps window+output, SPC w c hides without losing anything)"
fi
exit "$fail"