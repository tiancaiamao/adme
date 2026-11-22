#!/bin/sh
# test/tty_m2_t3.sh — task M2-T3 acceptance at a REAL pty: the `s` verb
# (`:addr s/pat/repl/[g]`) end to end at a real terminal, pinning the §4
# supplementing ruling:
#
#   1. substitution scans PER LINE, left to right (line = the text before \n)
#   2. without `g` only the FIRST match per line is replaced
#   3. `g` only widens NON-zero-width matches; a zero-width match fires at
#      most once per line
#   4. `^` anchors the line start, `$` anchors the line slice end
#
# The .ta-level evidence lives in test/m2_t3_test.ta. What only a pty can
# show is that the bytes a REAL terminal receives carry the substitution:
#
#   s/a/Z/g  every `a` on all three lines: `aba`→`ZbZ` drawn 3x, `s: 6 subs`
#   s/Z/X/   FIRST `Z` per line only: `ZbZ`→`XbZ` (trailing Z survives) 3x,
#            `s: 3 subs` — no-g = one hit per line is a screen fact
#   s/^/# /  the `# ` lands at the START of lines 2,3 (`# XbZ`), message
#            `s: 2 subs` — the ^ anchor is a screen fact
#   s/$/;/   the `;` lands at the END of every line (`XbZ;`, `# XbZ;`)
#
# One session, one batch per verb (`--send` = one settled input batch = one
# frame, design §4.4), and every step is synchronised on the verb's own
# message (`--wait 's: 6 subs'` …) instead of a fixed `sleep`.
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

d=$(mktemp -d /tmp/adme-m2t3.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"

ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

# fixture: three identical lines, two `a` and one `z` each (6 a-hits, 3 z-hits)
printf 'aba\naba\naba\n' > "$d/f.txt" || exit 1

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

cnt() { # $1 = frame no, $2 = needle -> occurrences
    grep -o -F -- "$2" "$d/t.f$1" 2>/dev/null | wc -l | tr -d ' '
}

say "== tty_m2_t3 (M2-T3 s-verb at a real pty ${ROWS}x${COLS})"

drive_rc=0
pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
    --shell "stty rows $ROWS cols $COLS
        sh '$PWD/scripts/adme' '$d/f.txt' 2>'$d/t.err'
        echo ADME-RC=\$? > '$d/rc'" \
    --send ':1,3s/a/Z/g\r' --wait 's: 6 subs' \
    --send ':1,3s/Z/X/\r' --wait 's: 3 subs' \
    --send ':2,3s/^/# /\r' --wait 's: 2 subs' \
    --send ':1,3s/$/;/\r' --wait 's: 3 subs' \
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
    say "tty_m2_t3: FAIL"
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
    say "tty_m2_t3: FAIL"
    exit 1
fi
# initial frame + one per verb batch (4) = at least 5; the quit batch may add one
if [ "$nf" -ge 5 ]; then
    ok "session drew $nf frames (>= 5: first frame + one per verb)"
else
    bad "only $nf frames — a verb batch (or the first frame) is missing"
fi

# ---- g: every non-zero-width `a` on every line is replaced (`aba`→`Zbz` 3x) ----
fg=$(frame_of 's: 6 subs')
if [ -n "$fg" ]; then
    ok "s/a/Z/g: the count message reached the message row (frame $fg)"
    nz=$(cnt "$fg" 'ZbZ')
    if [ "$nz" -ge 3 ]; then
        ok "s/a/Z/g: 'ZbZ' is drawn $nz times — every 'a' on every line is gone"
    else
        bad "s/a/Z/g: 'ZbZ' drawn $nz time(s), want >= 3 — g did not widen all matches"
    fi
else
    bad "s/a/Z/g: 's: 6 subs' never appeared in the frame stream"
fi

# ---- no g: only the FIRST match per line (`ZbZ`→`XbZ`, the trailing Z stays) ----
fn=$(frame_of 's: 3 subs' | head -1)
if [ -n "$fn" ]; then
    ok "s/Z/X/: the count message reached the message row (frame $fn)"
    nw=$(cnt "$fn" 'XbZ')
    if [ "$nw" -ge 3 ]; then
        ok "s/Z/X/: 'XbZ' is drawn $nw times — only the first match per line is replaced"
    else
        bad "s/Z/X/: 'XbZ' drawn $nw time(s), want >= 3"
    fi
else
    bad "s/Z/X/: 's: 3 subs' never appeared in the frame stream"
fi

# ---- ^: the `# ` lands at the line START of lines 2 and 3 only ----
fh=$(frame_of 's: 2 subs')
if [ -n "$fh" ]; then
    ok "s/^/# /: the ^-anchor count reached the message row (frame $fh)"
    nh=$(cnt "$fh" '# XbZ')
    if [ "$nh" -eq 2 ]; then
        ok "s/^/# /: '# XbZ' drawn exactly $nh times — ^ anchored lines 2,3 only"
    else
        bad "s/^/# /: '# XbZ' drawn $nh time(s), want exactly 2"
    fi
else
    bad "s/^/# /: 's: 2 subs' never appeared in the frame stream"
fi

# ---- $: the `;` lands at the line END of every line ----
fd=$(frame_of 'XbZ;')
if [ -n "$fd" ]; then
    ok "s/$/;: the ; reached the end of a line (frame $fd)"
    nd=$(cnt "$fd" 'XbZ;')
    if [ "$nd" -ge 3 ]; then
        ok "s/$/;: 'XbZ;' drawn $nd times — \$ anchored every line slice end"
    else
        bad "s/$/;: 'XbZ;' drawn $nd time(s), want >= 3"
    fi
else
    bad "s/$/;: the substituted text never reached the terminal"
fi

# ---- FIX1: the EMPTY line must be substituted too (line address, not point) ----
# fixture with an empty middle line; `:1,$s/^/# /` then `:wq`; the DISK bytes are
# checked with cmp (`od -c` view shown on failure).
printf 'aba\n\naba\n' > "$d/g.txt" || exit 1

drive2_rc=0
pty_drive --log "$d/g.log" --rows "$ROWS" --cols "$COLS" \
    --shell "stty rows $ROWS cols $COLS
        sh '$PWD/scripts/adme' '$d/g.txt' 2>'$d/g.err'
        echo ADME-RC=\$? > '$d/grc'" \
    --send ':1,$s/^/# /\r' --wait 's: 3 subs' \
    --send ':wq\r' 2> "$d/gdrive.err" || drive2_rc=$?

if [ "$drive2_rc" -ne 0 ]; then
    bad "FIX1: pty session rc=$drive2_rc (a --wait step or the session timed out)"
    cat "$d/gdrive.err" 2>/dev/null
fi
if [ "$(cat "$d/grc" 2>/dev/null)" != "ADME-RC=0" ]; then
    bad "FIX1: editor $(cat "$d/grc" 2>/dev/null)"; cat "$d/g.err" 2>/dev/null
fi
fg=$(grep -a -c 's: 3 subs' "$d/g.log" 2>/dev/null)
if [ "${fg:-0}" -ge 1 ]; then
    ok "FIX1: the empty line counted — 's: 3 subs' reached the pty transcript"
else
    bad "FIX1: 's: 3 subs' never appeared (empty line was skipped or the verb failed)"
    grep -a -oE 's: [0-9]+ subs|Pattern not found' "$d/g.log" 2>/dev/null | head -3
fi
printf '# aba\n# \n# aba\n' > "$d/g.want"
if cmp -s "$d/g.want" "$d/g.txt"; then
    ok "FIX1: disk bytes are exact: '# aba / # / # aba' (od: $(head -3 "$d/g.txt" | od -c | head -2 | tr '\n' ' '))"
else
    bad "FIX1: disk bytes differ from '# aba\n# \n# aba\n'"
    od -c "$d/g.txt" 2>/dev/null | head -6
fi

if [ "$fail" -eq 0 ]; then
    say "tty_m2_t3: PASS"
    exit 0
fi
say "tty_m2_t3: FAIL"
exit 1