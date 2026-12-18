#!/bin/sh
# test/tty_m1_pipe.sh — task M1-T4 acceptance (REAL pty): `|` feeds the dot to
# a shell command's stdin and replaces the dot with its stdout, in place.
#
# The .ta-level test (test/m1_pipe_test.ta) pins the exact BYTES of the
# ExecReqIn (command + stdin) against a fake actor, and the buffer-level
# semantics against real sh. What only a real pty can pin is what a user
# actually sees (design §4.7.1/§4.7.2, spec-m1 Acceptance L2):
#
#   * the command is typed into the EXISTING minibuffer with the `|` prompt
#     visible, verbatim (spaces and `;` as typed) — no new UI;
#   * while the child runs the editor keeps drawing: a key typed mid-run is
#     served and shown on screen (the V-selection extends over line 2);
#   * the replacement is IN PLACE: the exit frame has "HELLO WORLD" and the
#     lowercase line is GONE (not appended, not duplicated);
#   * the exit code is on the status line and the selection is cleared;
#   * ONE `u` brings the original line back; after it the buffer is back at
#     the saved state, so per M1.5 U1 G3/G7 (dirty = len(closed) != saved)
#     `:q` is NOT refused any more — no refusal frame may appear;
#   * the file on disk is byte-identical (nothing was saved).
#
# Fixture (2 lines):
#     echo hello world
#     zzz
# Keys: `V` `|sleep 1; tr a-z A-Z` ⏎  `j` (mid-run)  `u`  `:q` ⏎ (the
# editor leaves at `:q`: after the `u` the buffer is at the saved state)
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
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d="/tmp/t4pipe.$$"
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

# fixture: lowercase line to pipe through tr(1), plus a second line for `j` to
# extend the selection onto. The disk copy must survive the run untouched.
printf 'echo hello world\n' > "$d/p.txt"
printf 'zzz\n' >> "$d/p.txt"
cp "$d/p.txt" "$d/p.want"
if [ "$(wc -l < "$d/p.txt" | tr -d ' ')" != "2" ]; then
    say "SKIP: fixture is not 2 lines — the expectations below are NOT verified"
    exit 77
fi

# The child sleeps for 1s BEFORE tr runs, so there is a real window in which
# the child is alive and the screen must still show the ORIGINAL text.
run_tty() {
    drive_rc=0
    M1_FILE="$d/p.txt" M1_INJ="" M1_EXEC="" \
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send 'V' --sleep 0.4 \
        --send '|sleep 1; tr a-z A-Z' --sleep 0.5 \
        --send '\r' --sleep 0.3 \
        --send 'j' --sleep 1.8 \
        --send 'u' --sleep 0.4 \
        --send ':q\r' --sleep 0.4 \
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

# The frame count is decided by the key batches (the child prints only at
# exit), so every check SEARCHES for the frame carrying the evidence.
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

frame_differs() { # $1 $2 = frame nos, $3 = label
    if cmp -s "$d/f$1" "$d/f$2"; then
        bad "$3: frames f$1 and f$2 are byte-identical (the key changed nothing)"
    else
        ok "$3: frames f$1 and f$2 differ (the key reached the screen)"
    fi
}

say "== tty_m1_pipe (| pipes the dot through a shell command, pty ${ROWS}x${COLS})"

if run_tty; then
    nf=$(split_frames "$d/t.frames" "$d/f" 2> "$d/split.err")
    if [ -z "${nf:-}" ]; then
        bad "could not split the frame region"; cat "$d/split.err"
    else
        say "   frames: $nf (first draw, V, the cmdline, mid-run keys, exit, u, :q)"
        if [ "$nf" -ge 6 ] && [ "$nf" -le 60 ]; then
            ok "the key batches produced their frames ($nf frames)"
        else
            bad "frame count $nf outside 6..60"
        fi

        # f1: the control frame — nothing typed yet
        frame_has 1 "NORMAL $d/p.txt" "f1 first draw (header names the file)"
        frame_has 1 "echo hello world" "f1 the file's first line is on screen"
        frame_lacks 1 "$DOT_SGR" "f1 no selection => not one dot SGR in the frame"
        frame_lacks 1 "+output" "f1 no +output: | never creates one on pure stdout"

        # the V frame: the range | will replace
        if s=$(first_frame_with "${DOT}echo"); then
            ok "f$s the V before | dotted line 1 (the command had a range to replace)"
        else
            bad "no frame has an dot run over line 1: V did not select"
        fi

        # the cmdline frame: the EXISTING minibuffer echoes prompt + command
        if c=$(first_frame_with "|sleep 1; tr a-z A-Z"); then
            ok "f$c the cmdline echoes the | prompt and the command VERBATIM (spaces and ; as typed)"
        else
            bad "no frame shows the | cmdline: the command line never opened"
        fi

        # mid-run: the selection extended onto line 2 while the child slept —
        # a key was served AND drawn during the run, and the text is untouched
        if k=$(first_frame_with "${DOT}zzz"); then
            ok "f$k 'j' typed DURING the run extended the selection onto line 2 (the editor never blocked)"
            frame_has "$k" "echo hello world" "fk ... the replacement has NOT landed while the child runs"
            frame_lacks "$k" "HELLO WORLD" "fk ... and no uppercase text exists yet"
        else
            bad "no frame shows line 2 dotted: a mid-run key was not drawn"
        fi

        # the replacement: IN PLACE — uppercase line present, lowercase gone
        if e=$(first_frame_with "HELLO WORLD"); then
            ok "f$e the stdout replaced the line: HELLO WORLD is on screen"
            frame_lacks "$e" "echo hello world" "fe ... the original line is GONE (in place, not appended)"
            frame_has "$e" "exec: exit 0" "fe ... the child's exit code is on the status line"
            frame_lacks "$e" "$DOT_SGR" "fe ... the selection is cleared (no dot run left)"
        else
            bad "no frame shows HELLO WORLD: the replacement never reached the screen"
        fi

        # ONE undo reverts the whole replacement
        if r=$(first_frame_with "exec: exit 0"); then
            : # anchor already found; search the undo AFTER it
        fi
        if u=$(first_frame_with "echo hello world" "$((e + 1))"); then
            ok "f$u ONE u brought the original line back (the replace was one undo transaction)"
        else
            bad "no frame after the replace shows the original line: u did not revert"
        fi

        # :q is NOT refused any more: the `u` walked the undo log back to the
        # saved state, and M1.5 U1 G3/G7 compute dirty from the log depth —
        # undo-to-saved is clean, so the refusal frame must NOT appear
        # (before U1 the dirty bit was a stale flag that ignored undo).
        if first_frame_with "No write since last change" "$((u + 1))" >/dev/null; then
            bad "a frame still shows the :q refusal after the undo (the dirty bit ignored undo-to-saved)"
        else
            ok "no :q refusal after the undo (M1.5 U1 G3: undo back to the saved state is clean)"
        fi
        frame_differs "$nf" 1 "the last frame (the :q leave) differs from the first draw"

        # nothing was saved
        if cmp -s "$d/p.txt" "$d/p.want"; then
            ok "the file on disk is byte-identical after the run (the replace was never saved)"
        else
            bad "the file on disk changed"
            cmp "$d/p.txt" "$d/p.want" 2>&1 | head -2
        fi
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m1_pipe (| feeds the dot to a shell command and replaces it in place, the cmdline echoes |command verbatim, mid-run keys are drawn, one u reverts, and undo-to-saved leaves :q unrefused)"
fi
exit "$fail"