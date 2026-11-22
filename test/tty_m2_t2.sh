#!/bin/sh
# test/tty_m2_t2.sh — task M2-T2 acceptance at a REAL pty: the five verbs
# `:addr d|a|i|p|!` end to end at a real terminal.
#
# The .ta-level evidence (byte exact, undo transactions, messages) lives in
# test/m2_t2_test.ta; test/addr_test.ta pins the grammar. What only a pty can
# show is that the bytes a REAL terminal receives carry the verb's effect:
#
#   d  the deleted line is gone from the frame it was deleted in (§:2d)
#   a  the inserted line is drawn BELOW line 2 (byte order in the frame)
#   i  ... and for `i` ABOVE line 2 — the a/i distinction is a screen fact
#   p  the line lands in the `+output` window: it is drawn TWICE (file pane +
#      output pane), and the pane header says `+output`
#   !  the line's text runs as a command: `printf HH1` puts HH1 on screen a
#      SECOND time (the file row already shows the command text) and the
#      message row says `exec: exit 0`
#
# One session, one batch per verb (`--send` = one settled input batch = one
# frame, design §4.4), and every step is synchronised on the verb's own message
# (`--wait 'd: 4 bytes'` …) instead of a fixed `sleep` — no needle repeats in
# the session, so each `frame_of` hit is the frame that verb drew.
#
# Keys are sent only AFTER the readiness handshake (alt-screen + raw mode +
# first frame), never into the line discipline.
#
# Exit 77 = an UNVERIFIED part could not run (no pty/python3). run_all.sh
# reports 77 as FAIL on purpose: an unverified part must never look green.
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
fail=0
say() { printf '%s\n' "$*"; }
ok() { say "PASS $*"; }
bad() { say "FAIL $*"; fail=1; }

d=$(mktemp -d /tmp/adme-m2t2.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"

ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

# fixture: line 1 is a real command (for `!`), lines 2-4 are plain markers.
# `:2d` deletes aa2 (4 bytes); `:2a`/`:2i` then insert around line 2 = bb3.
printf 'printf HH1\naa2\nbb3\ncc4\n' > "$d/f.txt" || exit 1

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

frame_of() { # $1 = needle -> 1-based index of the FIRST frame holding it ("" if none)
    n=1
    while [ -f "$d/t.f$n" ]; do
        if grep -qF -- "$1" "$d/t.f$n"; then printf '%s' "$n"; return 0; fi
        n=$((n + 1))
    done
    printf ''
}

frame_has() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/t.f$1"; then
        ok "$3: '$2' on screen (frame $1)"
    else
        bad "$3: '$2' missing from frame $1"
        LC_ALL=C tail -c 200 "$d/t.f$1" 2>/dev/null | od -c | head -4
    fi
}

frame_lacks() { # $1 = frame no, $2 = needle, $3 = label
    if grep -qF -- "$2" "$d/t.f$1"; then
        bad "$3: '$2' is on frame $1 but must not be"
    else
        ok "$3: no '$2' on frame $1"
    fi
}

cnt() { # $1 = frame no, $2 = needle -> occurrences
    grep -o -F -- "$2" "$d/t.f$1" 2>/dev/null | wc -l | tr -d ' '
}

bpos() { # $1 = frame no, $2 = needle -> byte offset of its first occurrence
    grep -b -o -m1 -F -- "$2" "$d/t.f$1" 2>/dev/null | head -1 | cut -d: -f1
}

say "== tty_m2_t2 (M2-T2 verbs at a real pty ${ROWS}x${COLS})"

drive_rc=0
pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
    --shell "stty rows $ROWS cols $COLS
        sh '$PWD/scripts/adme' '$d/f.txt' 2>'$d/t.err'
        echo ADME-RC=\$? > '$d/rc'" \
    --send ':2d\r' --wait 'd: 4 bytes' \
    --send ':2a ZZ9\r' --wait 'a: 4 bytes' \
    --send ':2i YY8\r' --wait 'i: 4 bytes' \
    --send ':1p\r' --wait 'p: 11 bytes' \
    --send ':1!\r' --wait 'exec: exit 0' \
    --send ':q!\r' 2> "$d/drive.err" || drive_rc=$?

if [ "$drive_rc" -ne 0 ]; then
    bad "pty session rc=$drive_rc (readiness handshake, a --wait step or the session timed out)"
    cat "$d/drive.err" 2>/dev/null
fi
if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
    bad "editor $(cat "$d/rc" 2>/dev/null)"; cat "$d/t.err" 2>/dev/null
fi
if [ ! -s "$d/t.log" ]; then
    bad "empty pty transcript"
    say "tty_m2_t2: FAIL"
    exit 1
fi

head -c "$n_enter" "$d/t.log" > "$d/p.bin"
tail -c "$n_leave" "$d/t.log" > "$d/s.bin"
if cmp -s "$d/p.bin" "$d/enter.seq"; then
    ok "transcript starts with the enter sequence (alt-screen + raw mode)"
else
    bad "transcript does not start with the enter sequence"
fi
if cmp -s "$d/s.bin" "$d/leave.seq"; then
    ok "transcript ends with the leave sequence"
else
    bad "transcript does not end with the leave sequence"
fi

sz=$(wc -c < "$d/t.log" | tr -d ' ')
tail -c "+$((n_enter + 1))" "$d/t.log" | head -c $((sz - n_enter - n_leave)) > "$d/t.frames"
nf=$(split_frames "$d/t.frames" "$d/t.f" 2> "$d/t.spliterr")
if [ -z "${nf:-}" ]; then
    bad "could not split the frame region"; cat "$d/t.spliterr"
    say "tty_m2_t2: FAIL"
    exit 1
fi
# initial frame + one per verb batch (5) = at least 6; the quit batch may add one
if [ "$nf" -ge 6 ]; then
    ok "session drew $nf frames (>= 6: first frame + one per verb)"
else
    bad "only $nf frames — a verb batch (or the first frame) is missing"
fi

# ---- d: the deletion is a SCREEN fact, not just a buffer mutation ----
fd=$(frame_of 'd: 4 bytes')
if [ -n "$fd" ]; then
    ok "d: the verb's message reached the message row (frame $fd)"
    frame_has "$fd" 'bb3' 'd'
    frame_lacks "$fd" 'aa2' 'd'
else
    bad "d: 'd: 4 bytes' never appeared in the frame stream"
fi

# ---- a: the new line is drawn BELOW the addressed line ----
fa=$(frame_of 'ZZ9')
if [ -n "$fa" ]; then
    ok "a: the inserted text is on screen (frame $fa)"
    frame_has "$fa" 'a: 4 bytes' 'a'
    pa_bb=$(bpos "$fa" 'bb3')
    pa_zz=$(bpos "$fa" 'ZZ9')
    if [ -n "$pa_bb" ] && [ -n "$pa_zz" ] && [ "$pa_bb" -lt "$pa_zz" ]; then
        ok "a: 'ZZ9' is drawn BELOW 'bb3' (byte $pa_zz > $pa_bb) — a = after the range"
    else
        bad "a: 'ZZ9' (byte ${pa_zz:-none}) is not below 'bb3' (byte ${pa_bb:-none})"
    fi
else
    bad "a: 'ZZ9' never reached the terminal"
fi

# ---- i: and ABOVE it (the only difference between a and i on screen) ----
fi_=$(frame_of 'YY8')
if [ -n "$fi_" ]; then
    ok "i: the inserted text is on screen (frame $fi_)"
    frame_has "$fi_" 'i: 4 bytes' 'i'
    pi_yy=$(bpos "$fi_" 'YY8')
    pi_bb=$(bpos "$fi_" 'bb3')
    if [ -n "$pi_yy" ] && [ -n "$pi_bb" ] && [ "$pi_yy" -lt "$pi_bb" ]; then
        ok "i: 'YY8' is drawn ABOVE 'bb3' (byte $pi_yy < $pi_bb) — i = before the range"
    else
        bad "i: 'YY8' (byte ${pi_yy:-none}) is not above 'bb3' (byte ${pi_bb:-none})"
    fi
else
    bad "i: 'YY8' never reached the terminal"
fi

# ---- p: the line is drawn twice (file pane + the +output pane) ----
fp=$(frame_of 'p: 11 bytes')
if [ -n "$fp" ]; then
    ok "p: the verb's byte count reached the message row (frame $fp)"
    frame_has "$fp" '+output' 'p'
    np=$(cnt "$fp" 'printf HH1')
    if [ "$np" -ge 2 ]; then
        ok "p: 'printf HH1' is drawn $np times (file row + +output row)"
    else
        bad "p: 'printf HH1' is drawn $np time(s) — the +output append is missing"
    fi
else
    bad "p: 'p: 11 bytes' never appeared in the frame stream"
fi

# ---- !: the line's text ran as a command: HH1 appears a SECOND time ----
fx=$(frame_of 'exec: exit 0')
if [ -n "$fx" ]; then
    ok "!: the exit code reached the message row (frame $fx)"
    nx=$(cnt "$fx" 'HH1')
    if [ "$nx" -ge 2 ]; then
        ok "!: 'HH1' is on screen $nx times (the command row + the command's output)"
    else
        bad "!: 'HH1' is on screen $nx time(s) — the command did not run"
    fi
else
    bad "!: 'exec: exit 0' never appeared in the frame stream"
fi

if [ "$fail" -eq 0 ]; then
    say "tty_m2_t2: PASS"
    exit 0
fi
say "tty_m2_t2: FAIL"
exit 1