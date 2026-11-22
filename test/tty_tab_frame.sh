#!/bin/sh
# test/tty_tab_frame.sh — task B2 acceptance (real pty): a tab-bearing file
# must reach the terminal with every tab EXPANDED to the next 8-column stop,
# and the caret CUP column must be 1 + gutter width + the expanded display
# width of the bytes before the caret (M3.5: the line-number gutter shifts the
# caret right by its width — 2 for the 3-line fixture, 4 for the 660-line
# Makefile). Both sinks (real tty and --virtual/collect) must
# agree byte for byte, because both are produced by the same renderer and a
# tab is a DISPLAY-layer thing (design §4.4) — the buffer keeps its `\t`.
#
# The B2 defect this pins down: the frame carried the raw `\t` byte while the
# column model counted it as one column (text.char_width(9) == 1). The
# terminal expands it to its own 8-column stop, so on any tab-indented file
# (the repo's own Makefile) the drawn row shifted right while the caret CUP
# stayed on the model's column — the caret sat in the wrong cell.
#
# Cases:
#   1. tab fixture at the top of the file  -> first frame, caret on line 1
#      col 0 (CUP 1), rows expanded, zero raw tab bytes in the payload;
#   2. same fixture, 6 x `l`               -> caret one char PAST the tab:
#      "alpha"(5) + tab -> stop 8, so the expanded prefix is 8 columns and
#      the caret CUP is `ESC[2;11H` (row 2 = body row 1, gutter width 2);
#   3. the repo's real Makefile             -> `<n-1> x j` + 3 x `l` puts the
#      caret on the `\t@echo "  CC    $@"` recipe line (found by content, not by
#      number), byte 3 = past the leading tab + "@e": 8 + 2 = 10 expanded
#      columns, so the caret CUP is `ESC[22;15H` (gutter width 4; body row 21 -> screen row 22
#      after the minimal scroll for a 24x80 window with a 21-row body).
# Each case also asserts collect == tty (frame bytes) and that the row the
# terminal was handed is the expanded text, not the raw-tab text.
#
# Exit 77 = an UNVERIFIED part of this script did not run, in two cases:
#   * no real tty can be allocated (no python3 / no pty driver) — nothing ran;
#   * case 3's premise is gone (no tab-indented `CC` recipe line in Makefile)
#     — cases 1-2 ran, case 3 could NOT be verified.
# run_all.sh reports 77 as FAIL on purpose: an unverified part must never look
# green (same convention as tty_frame.sh / tty_u_after_open.sh). In particular
# the case-3 skip must NOT fall through to the whole-script PASS line below.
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

d=$(mktemp -d /tmp/adme-tab.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"

ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

TAB=$(printf '\t')
# fixture: tab lines at the very top so the FIRST frame already carries them.
#   line 1: alpha<TAB>beta        -> "alpha" + 3 spaces + "beta"
#   line 2: <TAB>indent line      -> 8 spaces + "indent line"
#   line 3: wide : 中<TAB>x       -> 中 is 2 columns, so the tab starts at
#                                    col 9 and runs to the stop 16 (7 spaces)
printf 'alpha\tbeta\n\tindent line\nwide : \344\270\255\tx\n' > "$d/tabs.txt" || exit 1

# virtual sink: motions on stdin, then a separate ':q!' batch (Enter = '\n');
# the collect sink joins frames by '\n'. The two writes are separated by a
# pause so the motion batch gets its own frame — motions and the quit in ONE
# batch coalesce into a single (pre-motion) frame.
run_virtual() { # $1 = file, $2 = motion keys ("" = none)
    { if [ -n "$2" ]; then printf '%s' "$2"; sleep 1; fi; printf ':q!\n'; } |
        sh scripts/adme --virtual "$1" > "$d/v.raw" 2> "$d/v.err"
    vrc=$?
    tr -d '\n' < "$d/v.raw" > "$d/v.frames"
    [ "$vrc" -eq 0 ] || { bad "$1: --virtual exited $vrc"; cat "$d/v.err"; }
}

# real tty sink: pty via test/lib/pty_drive.py, win size 24x80, same two writes
# (Enter = CR on a tty). Keys go out only after the readiness handshake
# (alt-screen + raw mode + first frame drawn), which replaces the old fixed
# `sleep 4`: a cold start (scripts/adme rebuilds the image, ~4.1s) outlived that
# guess, the keys were echoed by the line discipline, and the transcript no
# longer started with the enter sequence — a false FAIL that also skipped this
# case's remaining assertions (B3).
run_tty() { # $1 = file, $2 = motion keys ("" = none)
    drive_rc=0
    pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" \
        --send "$2" --sleep 1 --send ':q!\r' \
        --shell "stty rows $ROWS cols $COLS
            sh '$PWD/scripts/adme' '$1' 2>'$d/t.err'
            echo ADME-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
    if [ "$drive_rc" -ne 0 ]; then
        bad "$1: pty session rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null
    fi
    if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
        bad "$1: real tty run $(cat "$d/rc" 2>/dev/null)"; cat "$d/t.err"; return 1
    fi
    if [ ! -s "$d/t.log" ]; then
        bad "$1: empty pty transcript"; return 1
    fi
    head -c "$n_enter" "$d/t.log" > "$d/p.bin"
    tail -c "$n_leave" "$d/t.log" > "$d/s.bin"
    if ! cmp -s "$d/p.bin" "$d/enter.seq"; then
        bad "$1: transcript does not start with the enter sequence"; return 1
    fi
    if ! cmp -s "$d/s.bin" "$d/leave.seq"; then
        bad "$1: transcript does not end with the leave sequence"; return 1
    fi
    sz=$(wc -c < "$d/t.log" | tr -d ' ')
    tail -c "+$((n_enter + 1))" "$d/t.log" | head -c $((sz - n_enter - n_leave)) > "$d/t.frames"
    return 0
}

# common <name> <file> <keys>
# shared checks: same bytes on both sinks, no raw tab reaches the terminal.
common() { # $1 = name, $2 = file, $3 = keys
    run_tty "$2" "$3" || return 1
    run_virtual "$2" "$3"
    if cmp -s "$d/v.frames" "$d/t.frames"; then
        ok "$1: collect == tty frame bytes ($(wc -c < "$d/t.frames" | tr -d ' ')B)"
    else
        bad "$1: frame bytes differ (collect=$(wc -c < "$d/v.frames" | tr -d ' ')B tty=$(wc -c < "$d/t.frames" | tr -d ' ')B)"
        cmp "$d/v.frames" "$d/t.frames" 2>&1 | head -3
    fi
    nt=$(tr -cd '\011' < "$d/t.frames" | wc -c | tr -d ' ')
    if [ "$nt" -eq 0 ]; then
        ok "$1: no raw tab byte in the frame the terminal receives"
    else
        bad "$1: frame still carries $nt raw tab byte(s)"
    fi
    return 0
}

# has_row <name> <needle>: the expanded row text reached the terminal
has_row() {
    if grep -qF -- "$2" "$d/t.frames"; then
        ok "$1: row text = '$2'"
    else
        bad "$1: missing expanded row '$2'"
        say "   ---- last 200B of the frame ----"
        LC_ALL=C tail -c 200 "$d/t.frames" | od -c
    fi
}

# no_row <name> <needle>: the un-expanded text must NOT be on the wire
no_row() {
    if grep -qF -- "$2" "$d/t.frames"; then
        bad "$1: un-expanded row '$2' still on the wire"
    else
        ok "$1: un-expanded row (raw tab) is gone"
    fi
}

# caret <name> <expected CUP + ?25h>
caret() {
    printf '%s\x1b[?25h' "$2" > "$d/want.cup"
    n=$(wc -c < "$d/want.cup" | tr -d ' ')
    tail -c "$n" "$d/t.frames" > "$d/got.cup"
    if cmp -s "$d/got.cup" "$d/want.cup"; then
        ok "$1: caret CUP = $2 (tail of the last frame)"
    else
        bad "$1: caret CUP mismatch — got $(LC_ALL=C od -c "$d/got.cup" | head -1)"
    fi
}

say "== tty_tab_frame: tabs expanded at the display layer (pty $ROWS x $COLS)"

# ---- case 1: tab fixture, caret on line 1 col 0 ---------------------------
say "-- case 1: tabs.txt, no motion (caret: line 1, col 0)"
if common "tabs.txt" "$d/tabs.txt" ""; then
    has_row "tabs.txt" 'alpha   beta'
    no_row "tabs.txt" "alpha${TAB}beta"
    has_row "tabs.txt" '        indent line'
    # 中 takes 2 columns, so this tab starts at col 9 and runs to stop 16.
    has_row "tabs.txt" 'wide : 中       x'
    no_row "tabs.txt" "wide : 中${TAB}x"
    caret "tabs.txt" "${ESC}[2;3H"
fi

# ---- case 2: same fixture, caret past the tab -----------------------------
# 6 x `l`: byte 6 of "alpha\tbeta" = just past the tab. Expanded prefix =
# "alpha" + 3 spaces = 8 columns -> caret column 8 (0-based) -> CUP 9.
say "-- case 2: tabs.txt, 6 x l (caret past the tab: col 8 -> CUP 9)"
if common "tabs.txt+6l" "$d/tabs.txt" "llllll"; then
    has_row "tabs.txt+6l" 'alpha   beta'
    caret "tabs.txt+6l" "${ESC}[2;11H"
fi

# ---- case 3: the repo's own Makefile, a tab-indented recipe line -----------
# The line is LOCATED, not pinned to a number: comment lines get added above
# the rules regularly, and a hard-coded 91 silently turned this case into a SKIP
# (unverified) on every such edit instead of testing anything.
# `<n-1> x j` puts the caret on that line; 3 x `l` -> byte 3 = past the tab,
# "@" and "e". Expanded: tab (8) + '@' (1) + 'e' (1) = 10 columns -> CUP col 11.
# Scroll: 21-row body; a line below it lands on the last body row => screen row
# 22, a line inside it (n <= 21) keeps its own row n + 1.
RECIPE_LINE=$(printf '%s@echo "  CC    $@"' "$TAB")
n=$(grep -nF "$RECIPE_LINE" "$PWD/Makefile" | head -1 | cut -d: -f1)
say "-- case 3: Makefile line ${n:-?}, $((n - 1)) x j + 3 x l (tab-indented recipe line)"
if [ -z "$n" ]; then
    # The case pins how THIS repo's own Makefile recipe line reaches the
    # terminal; if that line is gone the premise is gone and case 3 CANNOT be
    # verified here. Say why and mark it UNVERIFIED (77), so it never looks
    # green: `elif` guarantees none of case 3's assertions — and none of their
    # PASS lines — run in this branch, and the `[ "$fail" -eq 0 ]` gate below
    # keeps the whole-script PASS line from printing. 77 ⇒ run_all.sh records
    # FAIL (unverified), the same convention as the pty_available check above.
    say "SKIP case 3: no tab-indented 'CC' recipe line left in Makefile — case 3 NOT verified"
    fail=77
else
    jkeys=$(printf '%0*d' "$((n - 1))" 0 | tr '0' 'j')
    if common "Makefile+$n" "$PWD/Makefile" "${jkeys}lll"; then
        has_row "Makefile+$n" '        @echo "  CC    $@"'
        no_row "Makefile+$n" "${TAB}@echo \"  CC    \$@\""
        if [ "$n" -gt 21 ]; then cup_row=22; else cup_row=$((n + 1)); fi
        caret "Makefile+$n" "${ESC}[$cup_row;15H"
    fi
fi

if [ "$fail" -eq 0 ]; then
    say "PASS tty_tab_frame (tabs expanded at 8-column stops; caret CUP on the expanded column; collect == tty)"
fi
exit "$fail"