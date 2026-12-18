#!/bin/sh
# test/tty_m1_exec.sh — task M1-T3 acceptance (REAL pty): `@` runs the dot's
# script, and the child's output STREAMS into `+output` while keys keep working.
#
# The .ta-level test (test/m1_exec_test.ta) pins the exact BYTES `@` hands to
# the exec actor, using a fake actor. What only a real pty can pin is what a
# user actually sees (design §4.7.2's "child non-blocking", §2.5's lazy
# `+output`, spec-m1 Acceptance L2 #33/#42):
#
#   * a frame exists that already shows PART of the child's output and not the
#     rest — i.e. the output arrived in pieces, not in one lump at exit;
#   * a keystroke typed WHILE that child is alive is handled and drawn (the
#     editor never blocks on the child);
#   * `+output` does not exist before the child prints (lazy), and the file on
#     disk is never touched by the execution.
#
# The pty runs test/m1_driver.ta (the same test-only program tty_m1_win.sh and
# tty_m1_sel.sh use) with M1_FILE set and M1_INJ/M1_EXEC empty: this test only
# presses real keys from §5.1 — `V`, `@`, `SPC w k`, `j` — never an injection.
#
# Fixture (2 lines, so both windows fit on screen), exactly the task's:
#     sleep 1; echo a; sleep 1; echo b
#     zzz
#
# The child prints "a" at t≈1s and "b" at t≈2s, so a frame captured in that
# window has "a" on screen twice (the file line + the output row) and "b" only
# once (the file line): counting occurrences is what makes "the 2nd chunk has
# not arrived yet" a real assertion, because both letters are part of the
# command text too.
#
# Expected sequence (24x80):
#   f1  first draw     header "NORMAL <path>", NO dot SGR, no "+output" anywhere,
#                      "a" once and "b" once (both only in the file line)
#   f2  'V'            line 1 inside one dot run — the selection is visible
#                      '@' now draws exactly one frame of its own (the 2026-11-24
#                      ruling: the builtin path collapses the selection), so V and
#                      @ are sent as TWO batches — one write = one editor batch —
#                      otherwise no frame would ever catch the selection; the
#                      child's first chunk creates "+output" BELOW but does NOT
#                      take the focus (M1.5 U2 B): the header stays "<path> [1/2]",
#                      and THAT frame already has "a" twice, "b" still once
#   fk  'SPC w j' (t≈1s) typed while the child sleeps: focus moves INTO the
#                      output window ("[2/2]"), still no 2nd "b"
#   fk2 'j'     (t≈1.3s) the caret moved down a row IN THE OUTPUT PANE — two
#                      frames that differ, while the child is still alive
#   fz  after exit     a frame with "b" twice (the 2nd chunk), then a frame with
#                      "exec: exit 0" on the status line
#
# Exit 77 = an UNVERIFIED part of this script could not run (no pty/python3).
# run_all.sh reports 77 as FAIL on purpose: an unverified part must never look
# green.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/driver_image.sh
. test/lib/tty_home.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

ROWS=24
COLS=80
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

# A DIGIT-ONLY temp name on purpose: the frame assertions count the letters
# "a"/"b", so the path on screen must not contribute any.
d="/tmp/t3exec.$$"
rm -rf "$d"
mkdir -p "$d" || exit 1
trap 'rm -rf "$d"' EXIT

# B16: compile the test-only driver ONCE per run and have every pty exec the
# cached image (tinyactor run <img>.tabc = no compile); tty_driver_image
# rebuilds it when any app/lib/test .ta is newer than the image.
drv_img=$(tty_driver_image test/m1_driver.ta) || exit 1
tty_home_init "$d"
if [ ! -x "$TINYACTOR" ]; then
    echo "SKIP: tinyactor not found or not executable: $TINYACTOR (TINYACTOR=/path/to/tinyactor)"
    exit 77
fi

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

# fixture: the task's streaming line, then a second line (so `j` has somewhere
# to go and `V` has a line to select). It must not contain "a" or "b".
printf 'sleep 1; echo a; sleep 1; echo b\n' > "$d/e.txt"
printf 'zzz\n' >> "$d/e.txt"
cp "$d/e.txt" "$d/e.want"
if [ "$(wc -l < "$d/e.txt" | tr -d ' ')" != "2" ]; then
    say "SKIP: fixture is not 2 lines — the expectations below are NOT verified"
    exit 77
fi

run_tty() {
    drive_rc=0
    M1_FILE="$d/e.txt" M1_INJ="" M1_EXEC="" \
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send 'V' --sleep 0.3 \
        --send '@' --wait '+output' \
        --send ' wj' --sleep 0.3 \
        --send 'j' --sleep 2.5 \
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

# The frame numbers after `V` `@` are NOT fixed (the child's chunks decide how
# many frames there are), so every check below SEARCHES for the frame carrying
# the evidence, then asserts on that frame.
first_frame_with() { # $1 = needle, $2 = start frame (default 1) -> number or empty
    i=${2:-1}
    while [ "$i" -le "$nf" ]; do
        if grep -qF -- "$1" "$d/f$i"; then printf '%s\n' "$i"; return 0; fi
        i=$((i + 1))
    done
    return 1
}

count_of() { # $1 = frame no, $2 = needle -> number of byte occurrences
    tr -dc 'ab' < "$d/f$1" | grep -o "$2" | wc -l | tr -d ' '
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

check_count() { # $1 = frame no, $2 = needle, $3 = want, $4 = label
    got=$(count_of "$1" "$2")
    if [ "$got" = "$3" ]; then
        ok "$4: '$2' appears $got time(s) on screen (f$1)"
    else
        bad "$4: '$2' appears $got time(s) on screen (f$1), want $3"
    fi
}

frame_differs() { # $1 $2 = frame nos, $3 = label
    if cmp -s "$d/f$1" "$d/f$2"; then
        bad "$3: frames f$1 and f$2 are byte-identical (the key changed nothing)"
    else
        ok "$3: frames f$1 and f$2 differ (the key reached the screen)"
    fi
}

frame_caret() { # $1 = frame no, $2 = expected CUP, $3 = label
    printf '%s\x1b[?25h' "$2" > "$d/want.cup"
    n=$(wc -c < "$d/want.cup" | tr -d ' ')
    tail -c "$n" "$d/f$1" > "$d/got.cup"
    if cmp -s "$d/got.cup" "$d/want.cup"; then
        ok "$3: caret CUP $2 (f$1)"
    else
        bad "$3: caret CUP != $2 on f$1 — got $(LC_ALL=C od -c "$d/got.cup" | head -1)"
    fi
}

say "== tty_m1_exec (@ executes dot's selection, output streams, pty ${ROWS}x${COLS})"

if run_tty; then
    nf=$(split_frames "$d/t.frames" "$d/f" 2> "$d/split.err")
    if [ -z "${nf:-}" ]; then
        bad "could not split the frame region"; cat "$d/split.err"
    else
        say "   frames: $nf (first draw, V, the child's two chunks, two key batches, exit, ':q')"
        if [ "$nf" -ge 6 ] && [ "$nf" -le 60 ]; then
            ok "the child's output produced frames of its own ($nf frames > the 5 key batches)"
        else
            bad "frame count $nf outside 6..60"
        fi

        # f1: nothing has run yet — the control frame
        frame_has 1 "NORMAL $d/e.txt" "f1 first draw (header names the file)"
        frame_has 1 "sleep 1; echo a" "f1 the file's first line is on screen"
        frame_lacks 1 "$DOT_SGR" "f1 no selection => not one dot SGR in the frame"
        frame_lacks 1 "+output" "f1 +output does not exist before anything runs (lazy)"
        check_count 1 'a' 1 "f1 control: 'a' once, from the file line only"
        check_count 1 'b' 1 "f1 control: 'b' once, from the file line only"

        # the `V` frame: the line is selected, i.e. `@` had something to run
        if s=$(first_frame_with "${DOT}sleep"); then
            ok "f$s the V before @ dotted the line (the run had a selection)"
        else
            bad "no frame has an dot run starting at the line: V did not select"
        fi

        # fm: the first frame that shows the child's FIRST chunk (a second 'a')
        if m=$(first_frame_with "+output"); then
            ok "f$m the child's first chunk created +output (f$m-1 = @'s collapse frame)"
            frame_has "$m" "NORMAL $d/e.txt [1/2]" "fm ... below the file window, and the FILE keeps the focus (U2 B)"
            check_count "$m" 'a' 2 "fm the MID frame has 'a' twice (file line + output row)"
            check_count "$m" 'b' 1 "fm ... and 'b' only once: the 2nd chunk has NOT arrived (STREAMED)"

            # fk: a keystroke typed while the child was still sleeping
            if k=$(first_frame_with "NORMAL +output [2/2]" $((m + 1))); then
                ok "f$k a key typed DURING the run was served ('SPC w j' -> output window)"
                frame_has "$k" "+output" "fk ... the running child's window is still on screen"
                check_count "$k" 'b' 1 "fk ... and the child was still alive when that key was drawn"

                # fk2: one more key, one more visible change, still mid-run
                # M3.5-D: rows2/rows2_g now emit one Row per screen row, so a
                # rect row IS the screen row — no compaction inversion. The
                # +output rect starts at y=15, so `j` puts the caret on row 16
                # (CUP [17;3H). The old [7;3H encoded the M3.5-B compacted
                # geometry; that inversion is gone with compact_cursor.
                if k2=$(first_frame_with "${ESC}[17;3H" $((k + 1))); then
                    frame_caret "$k2" "${ESC}[17;3H" "fk2 'j' moved the caret down a row in the output pane"
                    frame_differs "$k2" "$k" "fk2 ... the two frames differ (the key reached the screen)"
                    check_count "$k2" 'b' 1 "fk2 ... still before the 2nd chunk: the editor never blocked"
                else
                    bad "no frame after f$k shows the caret on row 17: 'j' mid-run was not drawn"
                fi
            else
                bad "'SPC w j' during the run drew no frame (the editor blocked on the child)"
            fi

            # fz: after the child exited — the 2nd chunk, then the exit code
            if e=$(first_frame_with "exec: exit 0"); then
                ok "f$e the exit code reached the status line"
                check_count "$e" 'a' 2 "fz the final frame has the 1st chunk ('a' twice)"
                check_count "$e" 'b' 2 "fz ... and the 2nd chunk ('b' twice): nothing was lost at exit"
            else
                bad "no frame shows 'exec: exit 0': the child's exit never reached the editor"
            fi
        else
            bad "no frame shows '+output': @ did not run the line at all"
        fi

        # the execution must not touch the file
        if cmp -s "$d/e.txt" "$d/e.want"; then
            ok "the file on disk is byte-identical after the run (XAppend went to +output only)"
        else
            bad "the file changed: the run wrote to it"
            cmp "$d/e.txt" "$d/e.want" 2>&1 | head -2
        fi
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m1_exec (@ runs the selected line for real, +output is created lazily by the first chunk WITHOUT taking the focus, the middle frame has the 1st chunk and not the 2nd, keys typed mid-run reach the screen, the exit code is shown, and the file is untouched)"
fi
exit "$fail"