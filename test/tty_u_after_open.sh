#!/bin/sh
# test/tty_u_after_open.sh (R3-FIX1): pin the REAL-TUI open path
# (app/main.ta `open_and_go`) on the R3 `u-after-open` contract — a file LOAD
# is not an edit, so `u` immediately after open must leave the buffer alone and
# `:w` must write the original bytes back (§5.1 u-after-open).
#
# Why this file exists (R3-FIX1): the evaluator's mutation M8 — `open_and_go`
# back to the pre-R3 `BInsert` branch — left the whole delivery suite green.
# Both other open paths are already pinned: `test/r3_keys_test.ta` seeds the
# buffer through BufMsg itself (it never calls open_and_go) and
# `test/replay/r3-vimops.jsonl` uses replay.ta's own open_sess. main.ta's path
# — the one a real user's `adme file.txt` goes through — had no delivery test.
#
# One observable, two drivers (both: open -> u -> :w must leave the file
# byte-identical to the original):
#   part 1 (always runs, headless, deterministic): `--record` is main.ta's own
#     session driver (run_collect -> open_and_go, virtual term). It pins the
#     same function without needing a pty, and lets us read the frames back.
#   part 2 (real tty): the same keystrokes into the real terminal ("term" sink)
#     through test/lib/pty_drive.py (readiness handshake) — the tty_frame.sh
#     convention. If no pty can be
#     allocated this part prints an explicit `SKIP ... NOT verified` line and
#     run_all reports a SKIP; it never reports PASS for a part it did not run.
#
# Keys are paced in separate chunks on purpose: one chunk is one editor batch
# (tty_frame.sh), so `u` and the following `:w` are distinct transactions.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

fail=0
say() { printf '%s\n' "$*"; }

d=$(mktemp -d /tmp/adme-uo.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
printf 'alpha\nbeta\ngamma\n' > "$d/want.txt" || exit 1

# ---------------------------------------------------------------- part 1 ----
# headless: --record drives main.ta's session (run_collect -> open_and_go).
# TMO: 便携超时 —— timeout 不在 macOS 系统自带（brew coreutils 叫 gtimeout，
# CI runner 两者皆无）；PERL 兜底用 alarm（alarm 跨 exec 保留，POSIX 行为）。
TMO() {
    if command -v timeout >/dev/null 2>&1; then timeout "$@"
    elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$@"
    else perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!"' "$@"
    fi
}
say "== part 1/2 (headless, main.ta --record): open -> u -> :w"
cp "$d/want.txt" "$d/rec.txt" || exit 1
{ printf 'u'; sleep 1; printf ':w\r'; sleep 1; printf ':q!\r'; sleep 1; } |
    TMO 120 ./scripts/adme --virtual --record "$d/rec.jsonl" "$d/rec.txt" \
    > "$d/rec.out" 2>&1
rc1=$?
if [ "$rc1" -ne 0 ]; then
    say "FAIL tty_u_after_open(1): session exit $rc1"
    sed -n '1,20p' "$d/rec.out"
    fail=1
fi
# (a) the core contract: the bytes on disk must survive open -> u -> :w
if ! cmp -s "$d/rec.txt" "$d/want.txt"; then
    say "FAIL tty_u_after_open(1): file changed by open -> u -> :w"
    say "  want: $(od -An -c "$d/want.txt" | tr -s ' ' | tr -d '\n')"
    say "  got : $(od -An -c "$d/rec.txt" | tr -s ' ' | tr -d '\n')"
    fail=1
fi
# (b) frames: the loaded text was rendered and `u` reported the oldest change
# (the recorded frame is jsonl, so the embedded Screen quotes appear as \").
if ! LC_ALL=C grep -aqF 'row \"alpha\"' "$d/rec.jsonl"; then
    say "FAIL tty_u_after_open(1): no frame row \"alpha\" in the recording"
    fail=1
fi
uoframe=$(LC_ALL=C grep -aF 'Already at oldest change' "$d/rec.jsonl" | head -1)
if [ -z "$uoframe" ]; then
    say "FAIL tty_u_after_open(1): after open, u did not report 'Already at oldest change'"
    fail=1
elif ! printf '%s' "$uoframe" | LC_ALL=C grep -qF 'row \"alpha\"' ||
     ! printf '%s' "$uoframe" | LC_ALL=C grep -qF 'row \"gamma\"'; then
    say "FAIL tty_u_after_open(1): the u frame lost the loaded text:"
    say "  $uoframe"
    fail=1
fi

# ---------------------------------------------------------------- part 2 ----
# real tty: the same session through the "term" sink on a pty.
say "== part 2/2 (real tty, pty + readiness handshake): open -> u -> :w"
skip_reason=""
if ! reason=$(pty_available); then
    skip_reason="$reason"
else
    cp "$d/want.txt" "$d/tty.txt" || exit 1
    # Keys go out only after the readiness handshake (alt-screen + raw mode +
    # first frame drawn), which replaces the old fixed `sleep 3`: a cold start
    # (scripts/adme rebuilds the image, ~4.1s) outlived that guess and the
    # echoed keys broke the transcript (B3). `:w` additionally waits for the
    # very message this test asserts ("Already at oldest change") — a real
    # synchronisation point instead of a sleep.
    drive_rc=0
    pty_drive --log "$d/pty.log" --rows 24 --cols 80 \
        --send 'u' --wait 'Already at oldest change' \
        --send ':w\n' --sleep 1 --send ':q!\n' \
        --shell "stty rows 24 cols 80
        sh '$PWD/scripts/adme' '$d/tty.txt'
        echo ADME-RC=\$? > '$d/rc'" 2> "$d/drive.err" || drive_rc=$?
    if [ "$drive_rc" -ne 0 ]; then
        say "FAIL tty_u_after_open(2): pty session rc=$drive_rc (readiness handshake or session timeout)"
        cat "$d/drive.err" 2>/dev/null
        fail=1
    fi
    if [ "$drive_rc" -eq 0 ] && [ ! -s "$d/pty.log" ]; then
        skip_reason="no pty transcript produced (pty unavailable?)"
    fi
fi

if [ -n "$skip_reason" ]; then
    say "SKIP tty_u_after_open(2): $skip_reason — real-tty open -> u -> :w NOT verified in this run"
fi

ESC=$(printf '\033')
if [ -z "$skip_reason" ]; then
    PLAIN="$d/plain.log"
    LC_ALL=C sed "s/${ESC}\[[0-9;?]*[A-Za-z]//g" "$d/pty.log" > "$PLAIN" 2>/dev/null
    if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
        say "FAIL tty_u_after_open(2): $(cat "$d/rc" 2>/dev/null)"
        fail=1
    fi
    # the session really opened the file (else the checks below prove nothing)
    if ! LC_ALL=C grep -aqF "alpha" "$PLAIN"; then
        say "FAIL tty_u_after_open(2): file content never drawn on the real tty"
        fail=1
    fi
    # (a) the core contract, this time on the real terminal
    if ! cmp -s "$d/tty.txt" "$d/want.txt"; then
        say "FAIL tty_u_after_open(2): file changed by open -> u -> :w on the real tty"
        say "  want: $(od -An -c "$d/want.txt" | tr -s ' ' | tr -d '\n')"
        say "  got : $(od -An -c "$d/tty.txt" | tr -s ' ' | tr -d '\n')"
        fail=1
    fi
    # (b) the user-visible half of the contract
    if ! LC_ALL=C grep -aqF "Already at oldest change" "$PLAIN"; then
        say "FAIL tty_u_after_open(2): real tty never showed 'Already at oldest change' after u"
        fail=1
    fi
fi

# ----------------------------------------------------------------- verdict --
# Exit codes: 0 = every part ran and held; 1 = a part ran and failed;
# 77 = part 1 held but part 2 could not run (pty unavailable) — the
# autotools SKIP convention, recognised by run_all.sh so a skip is reported
# as a skip and never as a pass.
if [ "$fail" -ne 0 ]; then
    say "FAIL tty_u_after_open (see the FAIL lines above)"
    exit 1
fi
if [ -n "$skip_reason" ]; then
    say "SKIP tty_u_after_open (part 2 real tty: $skip_reason) — part 1 (headless main.ta path) PASSED"
    exit 77
fi
say "PASS tty_u_after_open (open -> u -> :w byte-identical, headless + real tty)"
exit 0