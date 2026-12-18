#!/bin/sh
# test/tty_m1_e2e.sh — task M1-T5b acceptance (REAL pty): the spec-m1 L2
# closed loop, pressed END TO END on one session with §5.1 keys only:
#
#   open file -> INSERT the script -> Esc -> V -> @ -> +output appears BELOW
#   with the FIRST chunk only (streamed) and WITHOUT taking the focus (M1.5
#   U2 B) -> `SPC w j` mid-run is served (the focus the run no longer moves) ->
#   `SPC w k` back -> exit frame -> `V|tr a-z A-Z` replaces the line IN PLACE
#   (same length) -> `SPC w w` to +output -> `V@` re-runs a line of the OUTPUT
#   (the G1 loop closes: the child's error lands in +output).
#
# Fixture: the file starts EMPTY (the user types the command):
#   typed text:  sleep 1; echo hi; sleep 1; echo ok
# The child prints "hi" at t≈1s and "ok" at t≈2s, so a frame in that window
# shows "hi" twice (text row + output row) and "ok" once (text row only):
# counting is the streaming assertion, like tty_m1_exec.sh. The re-run runs
# the "hi" OUTPUT line as a script: sh answers "command not found" on stderr,
# which lands in +output (design §4.7.2) — the loop is closed by the child's
# own error appearing as new output.
#
# Keys (all in design §5.1): i <text> Esc V @ SPC w j SPC w k V | \r SPC w w V @ :q!
#
# Exit 77 = an UNVERIFIED part of this script could not run (no pty/python3).
# run_all.sh reports 77 as FAIL on purpose: an unverified part must never
# look green.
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
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d="/tmp/t5e2e.$$"
rm -rf "$d"
mkdir -p "$d" || exit 1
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

# fixture: EMPTY file — the script text is typed by the test (the L2 "user
# writes the command in the buffer" shape). No "a"/"b" tricks needed here;
# the streaming assertion counts "hi"/"ok" (each also in the text row once).
: > "$d/e.txt"

run_tty() {
    drive_rc=0
    M1_FILE="$d/e.txt" M1_INJ="" M1_EXEC="" \
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send 'i' --sleep 0.4 \
        --send 'sleep 1; echo hi; sleep 1; echo ok' --sleep 0.4 \
        --send '\e' --sleep 0.4 \
        --send 'V' --sleep 0.4 \
        --send '@' --wait '+output' --sleep 0.2 \
        --send ' wj' --sleep 0.4 \
        --send ' wk' --sleep 0.6 \
                --wait 'exec: exit 0' --sleep 0.4 \
        --send 'V' --sleep 0.4 \
        --send '|tr a-z A-Z' --sleep 0.4 \
        --send '\r' --wait 'exec: exit 0' --sleep 0.4 \
        --send ' ww' --sleep 0.4 \
        --send 'V' --sleep 0.3 \
        --send '@' --wait 'command not found' --sleep 0.4 \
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

count_of() { # $1 = frame no, $2 = needle -> byte occurrences
    grep -aoF -- "$2" "$d/f$1" | wc -l | tr -d ' '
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

say "== tty_m1_e2e (the spec-m1 L2 closed loop on one real pty, ${ROWS}x${COLS})"

if run_tty; then
    nf=$(split_frames "$d/t.frames" "$d/f" 2> "$d/split.err")
    if [ -z "${nf:-}" ]; then
        bad "could not split the frame region"; cat "$d/split.err"
    else
        say "   frames: $nf (first draw, INSERT, V, the child's chunks, mid-run key, exit, ww, pipe, ww, re-run, quit)"
        if [ "$nf" -ge 10 ] && [ "$nf" -le 80 ]; then
            ok "the loop produced its frames ($nf frames for ~15 key batches)"
        else
            bad "frame count $nf outside 10..80"
        fi

        # --- step 1-3: open, INSERT the script, Esc -------------------------
        f1=1
        frame_has "$f1" "NORMAL $d/e.txt" "e2e-1 first draw names the (empty) file"
        frame_lacks "$f1" "+output" "e2e-2 no +output before anything runs (lazy)"
        if s=$(first_frame_with "INSERT $d/e.txt"); then
            ok "e2e-3 'i' entered INSERT (f$s)"
        else
            bad "no INSERT frame: typing the script never happened"
        fi
        if s=$(first_frame_with "sleep 1; echo hi; sleep 1; echo ok"); then
            ok "e2e-4 the typed script text is on screen verbatim (f$s)"
        else
            bad "the typed script text never reached the screen"
        fi

        # --- step 4-5: V selects, @ runs, +output STREAMS -------------------
        if s=$(first_frame_with "${DOT}sleep"); then
            ok "e2e-5 the V before @ dotted the line (f$s)"
        else
            bad "no frame with an dot run: V did not select the script line"
        fi
        m=$(first_frame_with '+output')
        if [ -n "$m" ]; then
            ok "e2e-6 the child's first chunk created +output (f$m)"
            frame_has "$m" "NORMAL $d/e.txt [1/2]" "e2e-7 ... below the file window, and the FILE keeps the focus (U2 B)"
            check_count "$m" 'hi' 2 "e2e-8 STREAMED: mid frame has 'hi' twice (text + output row)"
            check_count "$m" 'ok' 1 "e2e-9 ... and 'ok' once: the 2nd chunk has NOT arrived"
        else
            bad "no +output frame: @ did not run the typed script"
        fi

        # --- step 6: a key typed mid-run is served --------------------------
        if k=$(first_frame_with "+output [2/2]" $(( ${m:-1} + 1 ))); then
            ok "e2e-10 a key typed DURING the run was served ('SPC w j' -> output window, f$k)"
            frame_lacks "$k" "exec: exit 0" "e2e-11 ... and the child was still alive (no exit code yet)"
        else
            bad "no mid-run focus frame: the editor blocked on the child"
        fi

        # --- step 7: the exit frame has BOTH chunks -------------------------
        if e=$(first_frame_with 'exec: exit 0'); then
            ok "e2e-12 the exit code reached the status line (f$e)"
            check_count "$e" 'ok' 2 "e2e-13 the exit frame has the 2nd chunk ('ok' twice): nothing lost"
        else
            bad "no 'exec: exit 0' frame: the child's exit never surfaced"
        fi

                # --- step 8-9: the pipe runs in the FILE window (the mid-run
        # 'SPC w k' left the focus there). The 2026-11-24 ruling: @'s
        # builtin path COLLAPSES the selection when it dispatches, so the
        # pipe needs a fresh V — a V here now OPENS a selection (there is
        # nothing left to toggle off).
        r=$(first_frame_with 'SLEEP 1; ECHO HI; SLEEP 1; ECHO OK')
        if [ -n "$r" ]; then
            ok "e2e-14 '|tr a-z A-Z' replaced the line IN PLACE (f$r)"
        else
                        bad "e2e-14 no frame with 'SLEEP 1; ECHO HI; ...': the pipe replace never landed"
            r=$nf      # fail-through: 15/16/17 still report on the last frame
        fi
        frame_has "$r" "$d/e.txt [1/2]" "e2e-15 ... in the FILE window (the mid-run 'SPC w k' focus)"
        check_count "$r" 'sleep 1; echo hi' 0 "e2e-16 ... the lowercase line is GONE (replaced, not appended)"
        frame_has "$r" '+output' "e2e-17 the run's +output is still on screen (stderr/stdout destination untouched)"

                # --- step 10: SPC w w back to +output, re-run a line of the OUTPUT --
        if o=$(first_frame_with '+output [2/2]' $(( r + 1 ))); then
            ok "e2e-18 'SPC w w' focused +output again (f$o)"
        else
            bad "no frame after the pipe shows +output focused: 'SPC w w' did nothing"
        fi
        c=$(first_frame_with 'command not found')
        if [ -n "$c" ]; then
            ok "e2e-19 re-running the OUTPUT line ('V@' on 'hi') closed the G1 loop (f$c)"
            frame_has "$c" "/bin/sh: hi: command not found" "e2e-20 the child's stderr is new +output content"
            if x=$(first_frame_with 'exec: exit 127' "$c"); then
                ok "e2e-21 ... with its exit code on the status line (f$x)"
            else
                bad "no 'exec: exit 127' frame after the re-run (f$c)"
            fi
        else
            bad "no 'command not found' frame: re-running the output line did nothing"
        fi

        # --- @ and | edit the BUFFER only; nothing was saved ----------------
        if [ ! -s "$d/e.txt" ]; then
            ok "e2e-22 the disk file is still empty (a :w-free run kept @ out of the file)"
        else
            bad "disk file is $(head -c 60 "$d/e.txt") — @/| wrote to disk without :w"
        fi
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m1_e2e (INSERT a script, @ streams it into a lazy +output, keys mid-run are served, SPC w w retargets the pipe replace in place, and re-running an output line closes the loop)"
fi
exit "$fail"