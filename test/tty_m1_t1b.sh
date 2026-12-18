#!/bin/sh
# test/tty_m1_t1b.sh — task M1-T1b acceptance (real pty): what a REAL terminal
# receives while the exec actor runs /bin/sh children behind the editor.
#
# The .ta-level evidence lives in test/exec_test.ta (actor contract, exact byte
# counts) and test/m1_t1b_test.ta (the editor's own state machine: +output
# appends, live keys, queueing). This script pins the three things only a pty
# can: the bytes the terminal is really sent when
#
#   A. a child streams        (`printf AX1; <3s pause>; printf BX2`) — a frame
#      exists that shows AX1 and NOT BX2 (streaming, acceptance 2), and the
#      frame drawn by a REAL KEY (focus move + `iQ`, acceptance 3) comes before
#      the frame carrying BX2, i.e. while the child was still alive: a frozen
#      actor (blocked in a 3s wait) cannot draw a key frame before the tail.
#   B. a child FAILS          (`exit 3`): the frame shows the child's output AND
#      `exec: exit 3` in the message row (acceptance 5).
#   C. a child floods ~200KB  (4000 lines, unique last one): the frame shows the
#      bulk in +output with `exec: exit 0`, and `G` in the focused +output window
#      brings the LAST line back on screen (acceptance 4 at terminal level).
#
# The pty runs test/m1_driver.ta, a TEST-ONLY program (spec §2.6): main.ta's
# editor assembly plus one rule — the byte 0x0e is swallowed and becomes
# `send(ed, EdOutput(M1_INJ))` (M1-T1a), and 0x0f becomes `send(ed, EdExec(
# M1_EXEC))` (M1-T1b). So the injections below are real keystrokes at a real pty
# and every frame they produce is asserted on, but no user-visible key or `:`
# command was invented for them (0x0e/0x0f never reach the editor's decoder).
#
# Keys are sent only AFTER the readiness handshake (alt-screen + raw mode + the
# first frame), so a --send is its own settled input batch and §4.4's "one frame
# per settled batch" keeps the frame stream countable; --wait steps are used
# instead of sleeps wherever a sync point exists.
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
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m1t1b.XXXXXX) || exit 1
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

# fixture: 30 lines "f00".."f29" (the edit pane is 13 rows with two windows, so
# the pane is full and `Qf00` below can only come from the key, not from the file)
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

XINJ=$(printf '\017')               # 0x0f: m1_driver's "run M1_EXEC" byte
INJ="m1inj"                         # only used if a batch carries 0x0e; these do not

# A: stream, with a real key in the middle of the child's 3s pause
SC_A='printf AX1; sleep 3; printf BX2'
# B: a failing child
SC_B='printf FX3; exit 3'
# C: ~200KB in one go, last line a unique marker
SC_C="awk 'BEGIN{for(i=0;i<4000;i++){if(i==3999)print \"ZZLAST\"; else print \"0123456789012345678901234567890123456789\"}}'"
PAT=0123456789012345678901234567890123456789

split_frames() { # $1 = blob, $2 = output prefix; prints the frame count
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

run_session() { # $1 = tag, $2 = M1_EXEC, rest = pty_drive steps (in order)
    tag=$1
    sc=$2
    shift 2
    rc=0
    M1_FILE="$d/f.txt" M1_INJ="$INJ" M1_EXEC="$sc" \
    pty_drive --log "$d/$tag.log" --rows "$ROWS" --cols "$COLS" "$@" \
        --shell "stty rows $ROWS cols $COLS
            '$TINYACTOR' run '$PWD/$drv_img' 2>'$d/$tag.err'
            echo M1-RC=\$? > '$d/$tag.rc'" 2> "$d/$tag.driveerr" || rc=$?
    if [ "$rc" -ne 0 ]; then
        bad "$tag: pty session rc=$rc (readiness handshake, a --wait step or the session timed out)"
        cat "$d/$tag.driveerr" 2>/dev/null
        return 1
    fi
    if [ "$(cat "$d/$tag.rc" 2>/dev/null)" != "M1-RC=0" ]; then
        bad "$tag: driver $(cat "$d/$tag.rc" 2>/dev/null)"; cat "$d/$tag.err"; return 1
    fi
    if [ -s "$d/$tag.err" ]; then
        bad "$tag: driver wrote to stderr"; cat "$d/$tag.err"
    fi
    if [ ! -s "$d/$tag.log" ]; then
        bad "$tag: empty pty transcript"; return 1
    fi
    head -c "$n_enter" "$d/$tag.log" > "$d/$tag.p.bin"
    tail -c "$n_leave" "$d/$tag.log" > "$d/$tag.s.bin"
    if ! cmp -s "$d/$tag.p.bin" "$d/enter.seq"; then
        bad "$tag: transcript does not start with the enter sequence"; return 1
    fi
    if ! cmp -s "$d/$tag.s.bin" "$d/leave.seq"; then
        bad "$tag: transcript does not end with the leave sequence"; return 1
    fi
    sz=$(wc -c < "$d/$tag.log" | tr -d ' ')
    tail -c "+$((n_enter + 1))" "$d/$tag.log" |
        head -c $((sz - n_enter - n_leave)) > "$d/$tag.frames"
    nf=$(split_frames "$d/$tag.frames" "$d/$tag.f" 2> "$d/$tag.spliterr")
    if [ -z "${nf:-}" ]; then
        bad "$tag: could not split the frame region"; cat "$d/$tag.spliterr"
        return 1
    fi
    eval "NF_$tag=$nf"
    ok "$tag: session rc=0, enter/leave byte-identical, $nf frames"
    return 0
}

frame_of() { # $1 = tag, $2 = needle -> 1-based index of the FIRST frame holding it ("" if none)
    n=1
    while [ -f "$d/$1.f$n" ]; do
        if grep -qF -- "$2" "$d/$1.f$n"; then printf '%s' "$n"; return 0; fi
        n=$((n + 1))
    done
    printf ''
}

frame_has() { # $1 = tag, $2 = frame no, $3 = needle, $4 = label
    if grep -qF -- "$3" "$d/$1.f$2"; then
        ok "$4: '$3' on screen (frame $2)"
    else
        bad "$4: '$3' missing from frame $2"
        LC_ALL=C tail -c 200 "$d/$1.f$2" 2>/dev/null | od -c | head -4
    fi
}

frame_lacks() { # $1 = tag, $2 = frame no, $3 = needle, $4 = label
    if grep -qF -- "$3" "$d/$1.f$2"; then
        bad "$4: '$3' is on frame $2 but must not be"
    else
        ok "$4: no '$3' on frame $2"
    fi
}

say "== tty_m1_t1b (exec actor at a real pty ${ROWS}x${COLS}, injection via 0x0f)"

# ---- A: streaming + a real key while the child runs (acceptance 2 and 3) ----
# Steps: run the script; wait for the FIRST chunk (a real sync point: the frame
# exists at all only if output was appended while the child was alive); move the
# focus back to the file window (` wk`, one frame); press `iQ` (one frame) and
# wait for its edit to be drawn; then let the child finish and quit.
if run_session A "$SC_A" \
    --send "$XINJ" --wait AX1 \
    --send ' wk' --wait ' [1/2]' \
    --send 'iQ' --wait Qf00 \
    --sleep 2 \
    --send "$ESC" --sleep 1 --send ':q!\r'; then
    fa_ax=$(frame_of A AX1)
    fa_bx=$(frame_of A BX2)
    fa_key=$(frame_of A Qf00)
    fa_all=$(frame_of A AX1BX2)

    if [ -n "$fa_ax" ]; then
        frame_has A "$fa_ax" AX1 "A acceptance 2: the first chunk reached a frame"
        frame_lacks A "$fa_ax" BX2 "A acceptance 2: ... and the 2nd chunk did not"
    else
        bad "A acceptance 2: no frame shows AX1 — nothing streamed before the child exited"
    fi

    if [ -n "$fa_key" ] && [ -n "$fa_bx" ]; then
        if [ "$fa_key" -lt "$fa_bx" ]; then
            ok "A acceptance 3: the key's frame ($fa_key) precedes the child's tail frame ($fa_bx)"
        else
            bad "A acceptance 3: the key's frame ($fa_key) came at/after the tail frame ($fa_bx) — the editor was frozen"
        fi
        frame_has A "$fa_key" INSERT "A acceptance 3: the key put the editor in INSERT"
        frame_has A "$fa_key" Qf00 "A acceptance 3: ... and its EDIT reached the buffer"
        frame_lacks A "$fa_key" BX2 "A acceptance 3: ... while the child was still running"
    else
        bad "A acceptance 3: no key frame (Qf00) and/or no tail frame (BX2) to order"
    fi

    if [ -n "$fa_all" ]; then
        frame_has A "$fa_all" AX1BX2 "A: a later frame shows both chunks in order"
    else
        bad "A: no frame shows AX1BX2 — the tail never reached the pane"
    fi
    fb_ok=$(frame_of A 'exec: exit 0')
    if [ -n "$fb_ok" ]; then
        frame_has A "$fb_ok" 'exec: exit 0' "A acceptance 5: the child's exit code is visible"
    else
        bad "A acceptance 5: no frame shows 'exec: exit 0'"
    fi
fi

# ---- B: a failing child's code is visible (acceptance 5) ----
if run_session B "$SC_B" \
    --send "$XINJ" --wait 'exec: exit 3' \
    --sleep 1 --send "$ESC" --sleep 1 --send ':q!\r'; then
    fbf=$(frame_of B 'exec: exit 3')
    if [ -n "$fbf" ]; then
        frame_has B "$fbf" 'exec: exit 3' "B acceptance 5: 'exec: exit 3' on screen"
        frame_has B "$fbf" FX3 "B acceptance 5: ... together with the child's output"
    else
        bad "B acceptance 5: no frame shows 'exec: exit 3'"
    fi
fi

# ---- C: ~200KB, bulk + exit code + the tail after `G` (acceptance 4) ----
# U2 B: the run's `+output` is created BELOW but does NOT take the focus, so the
# `G` that scrolls to the output's last line needs `SPC w j` first (the file
# fixture is 30 lines, so a `G` in the FILE window can never show ZZLAST).
if run_session C "$SC_C" \
    --send "$XINJ" --wait 'exec: exit 0' \
    --send ' wj' --sleep 0.5 --send 'G' --wait ZZLAST \
    --sleep 1 --send "$ESC" --sleep 1 --send ':q!\r'; then
    fc_bulk=$(frame_of C "$PAT")
    fc_tail=$(frame_of C ZZLAST)
    if [ -n "$fc_bulk" ]; then
        frame_has C "$fc_bulk" "$PAT" "C acceptance 4: the bulk of the 200KB is in +output"
    else
        bad "C acceptance 4: no frame shows the bulk of the output"
    fi
    if [ -n "$fc_tail" ]; then
        frame_has C "$fc_tail" ZZLAST "C acceptance 4: ... and its LAST line comes back on screen"
        frame_has C "$fc_tail" 'exec: exit 0' "C acceptance 4: ... with exit code 0 still visible"
        if [ -n "$fc_bulk" ] && [ "$fc_bulk" -lt "$fc_tail" ]; then
            ok "C acceptance 4: the bulk frame ($fc_bulk) precedes the scrolled tail frame ($fc_tail)"
        fi
    else
        bad "C acceptance 4: no frame shows ZZLAST — the tail was lost"
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_m1_t1b (streamed chunks before exit, a real key drew a frame with its edit while the child ran, exit codes 0/3 visible, 200KB bulk + tail on a real pty)"
fi
exit "$fail"