#!/bin/sh
# test/term_restore.sh (spec L2 终端还原): on exit — including the panic
# (fatal error) path — raw mode / alt-screen / cursor must all be restored.
#
# Normal path: run adme under a real pty (test/lib/pty_drive.py, rows 24 cols
# 80 — the default 0-row pty trips "terminal too short"), capture stty -g
# before and after, and the pty transcript. Assert: clean exit, termios
# identical, enter triple ?1049h/?25l/?2004h present, restore sequence
# ?2004l/?25h/?1049l + DECSCUSR reset `ESC[0 q` (A1-R1') present exactly
# once and LAST, followed by nothing but the pty's own EOF echo (see
# EOT_ECHO below for the exact allowed bytes).
#
# Panic path: a probe .ta that term.init()+term.enter()s then divides by
# zero — atexit must still emit the restore triple after the CRASH line.
# The probe lives in its own throwaway project ($d/panic, was a fixed /tmp path): import
# resolves ONLY as <root>/vendor/<tree>/<path>.ta, root = the first ancestor of
# the entry file holding vendor/ — so the probe gets a `vendor` entry pointing
# at THIS repo's vendor/ (build step `make vendor` materializes it).
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

# 前置检查（B3-fix1 A）：缺 python3 / 驱动器不在位 ⇒ 一条可照抄的 SKIP 原因 + rc 77。
# 77 不是洗绿：run_all.sh 的 case_sh 把 77 记成 FAIL（未验证的部分绝不允许看起来是绿的），
# 也避免 python3 的 127 被下游误读成"握手/会话超时"。
# 放在任何 mktemp 之前：缺依赖时连临时文件都不写。
if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi
fail=0
say() { printf '%s\n' "$*"; }

# One temp dir for everything this test writes: term.tr (below), the pty logs
# and the panic probe. It used to be a fixed /tmp/adme-term.tr + /tmp/adme-term-
# panic, which two concurrent copies of this test delete out from under each
# other (B16: 17/24 runs lost the file to another run's EXIT trap).
d=$(mktemp -d /tmp/adme-tr.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT

# term.tr — the exact restore sequence term.leave() must emit. The tail
# assertion length is derived from the file (27B: ?2004l 8 + ?25h 6 +
# ?1049l 8 + DECSCUSR reset `ESC[0 q` 5), never hardcoded. The DECSCUSR
# reset (A1-R1') matters because frames set the cursor SHAPE per mode
# (NORMAL block / INSERT·CMD bar): the shell must get the default back.
printf '\033[?2004l\033[?25h\033[?1049l\033[0 q' > "$d/term.tr"
tr_len=$(wc -c < "$d/term.tr" | tr -d ' ')

# EOT_ECHO — the ONLY bytes tolerated after the restore sequence.
# When the driving pipe closes, the pty line discipline reads EOT (0x04) and,
# with ECHOCTL on (cooked mode is back once adme left raw mode), echoes it as
# the two PRINTABLE chars `^` `D` (0x5e 0x44) and then erases them with two
# backspaces (0x08 0x08). That echo races adme's atexit restore bytes, so the
# transcript can end with `^D\b\b` after the restore.
# Measured on this host (40 pty runs, A1-R1' tree): the restore sequence is
# emitted exactly once and contiguously in 40/40 runs; 5/40 runs append the
# full 4-byte `^D\b\b` and 0/40 append anything else. So the allowed tail is
# exactly one *suffix* of that echo: "", "\b", "\b\b", "D\b\b", "^D\b\b".
# A *suffix* (never a prefix) is the right shape: the erase always follows the
# echo, so a race at the boundary can only cut the echo's head, never its tail.
# It is a byte-exact allowlist, not a loosened match: every tolerated byte is
# from {0x5e, 0x44, 0x08}, so no ESC — hence no control sequence — may follow
# the restore sequence.
# (The pattern file itself is written in the normal-exit section below,
# where the temp dir exists.)

# ---- 1. normal exit: termios + alt-screen + cursor, restore last ---------
tty_home_init "$d"
printf 'hello t9\n' > "$d/f.txt"
# The keystroke leaves only after the readiness handshake (alt-screen + raw mode
# + first frame drawn), which replaces the old fixed `sleep 4`: a cold start
# (scripts/adme rebuilds the image, ~4.1s) outlived that guess and the echoed
# keys broke the transcript (B3). The driver also never writes EOT, so the
# `^D\b\b` echo documented below simply does not happen (trail_k = 0 = the
# empty suffix, already in the allowlist).
# B16 — PENDIN. termios field lflag carries one *transient kernel flag* on
# macOS: PENDIN (0x20000000, "redo the input"). The kernel sets it on the
# raw->cooked tcsetattr that term.leave() does at exit; it is NOT a setting the
# app changed, it never clears with time (still set after sleep 0.5s/2s), and
# tcgetattr (what `stty -g` uses) does not clear it either — only an
# input-processing op on the tty (a read, or the FIONREAD ioctl below) does.
# Isolated repro: a bare pty pair doing cooked->raw->cooked with **no app and
# an empty input queue** shows PENDIN=1 immediately after the switch, 0 pending
# bytes, and PENDIN=0 right after FIONREAD.
# So a single `stty -g` sampled the instant after exit can catch the flag
# mid-flight (0/6 idle, 5/8 under 8-way parallel load) — a sampling artifact,
# not a restore failure. Fix: sample twice, keep the assertion byte-exact.
#   after.state          = right after exit; may differ ONLY in PENDIN.
#   after_settled.state  = after one harmless FIONREAD ioctl; must be
#                          byte-identical to before.state (the real assertion).
# Plus: pend.txt = bytes still queued on the tty (must be 0 — no lost keys).
cat > "$d/pend.py" <<'PY'
import array, fcntl, os, sys, termios
fd = os.open("/dev/tty", os.O_RDONLY | os.O_NONBLOCK)
a = array.array("i", [0])
fcntl.ioctl(fd, termios.FIONREAD, a, 1)   # input-processing op: clears PENDIN
open(sys.argv[1], "w").write("%d\n" % a[0])
PY
drive_rc=0
pty_drive --log "$d/pty.log" --rows 24 --cols 80 --send ':q!\n' \
    --shell "stty rows 24 cols 80
    stty -g > '$d/before.state'
    sh '$PWD/scripts/adme' '$d/f.txt'
    echo ADME-RC=\$? > '$d/rc'
    stty -g > '$d/after.state'
    python3 '$d/pend.py' '$d/pend.txt'
    stty -g > '$d/after_settled.state'" 2> "$d/drive.err" || drive_rc=$?
say "== normal exit (pty)"
if [ "$drive_rc" -ne 0 ]; then
    say "FAIL normal: pty session rc=$drive_rc (readiness handshake or session timeout)"
    cat "$d/drive.err" 2>/dev/null
    fail=1
fi
if [ "$(cat "$d/rc" 2>/dev/null)" != "ADME-RC=0" ]; then
    say "FAIL normal: $(cat "$d/rc" 2>/dev/null)"
    fail=1
fi
# --- termios restored byte-for-byte (sampled after the ldisc has settled) ---
if ! cmp -s "$d/before.state" "$d/after_settled.state"; then
    say "FAIL normal: termios differs after exit"
    say "before:  $(cat "$d/before.state")"
    say "settled: $(cat "$d/after_settled.state")"
    fail=1
fi
# The sample taken the instant adme exited may differ from before.state in the
# single transient PENDIN bit (see the B16 note above) and in NOTHING else:
# mask that one bit out and require byte equality again.
lflag_of() { sed -e 's/.*lflag=\([0-9a-f][0-9a-f]*\).*/\1/' "$1" | tr -d '\n'; }
lf_a=$(lflag_of "$d/after.state")
lf_b=$(lflag_of "$d/before.state")
if [ -n "$lf_a" ] && [ -n "$lf_b" ]; then
    lf_masked=$(printf '%x' $(( 0x$lf_a & ~0x20000000 )))
    sed -e "s/lflag=$lf_a/lflag=$lf_masked/" "$d/after.state" > "$d/after.masked"
    if ! cmp -s "$d/before.state" "$d/after.masked"; then
        say "FAIL normal: termios differs after exit (beyond the transient PENDIN bit)"
        say "before: $(cat "$d/before.state")"
        say "after:  $(cat "$d/after.state")"
        fail=1
    fi
else
    say "FAIL normal: cannot read lflag from stty -g output"
    fail=1
fi
# Nothing may be left queued on the tty: the keystrokes went to adme, not to
# the shell (a leftover byte would really break the shell's next read). 
npend=$(tr -d '\n' < "$d/pend.txt" 2>/dev/null)
if [ "$npend" != "0" ]; then
    say "FAIL normal: $npend byte(s) still queued on the tty after exit, want 0"
    fail=1
fi
if ! LC_ALL=C grep -aFq "$(printf '\033[?1049h')" "$d/pty.log"; then
    say "FAIL normal: no alt-screen enter in transcript"
    fail=1
fi
# A1-R1': the restore must hand the cursor SHAPE back too (frames set
# DECSCUSR per mode; the shell prompt needs the default, ESC[0 q).
if ! LC_ALL=C grep -aFq "$(printf '\033[0 q')" "$d/pty.log"; then
    say "FAIL normal: no DECSCUSR cursor-shape reset in transcript"
    fail=1
fi
# restore sequence present exactly once (not truncated, not duplicated) —
# a single contiguous occurrence is what the peer verified in 40/40 runs.
seq_n=$(LC_ALL=C grep -aoF "$(cat "$d/term.tr")" "$d/pty.log" | wc -l | tr -d ' ')
if [ "$seq_n" != "1" ]; then
    say "FAIL normal: restore sequence occurs $seq_n time(s), want exactly 1"
    fail=1
fi
# ... and LAST: nothing after it but the tolerated pty EOT echo (EOT_ECHO
# above), which must match a suffix of that echo byte-for-byte.
# NOTE: the transcript is mostly init/enter/restore + frame bytes; frame
# write-through itself is asserted by test/tty_frame.sh.
size=$(wc -c < "$d/pty.log" | tr -d ' ')
printf '^D\b\b' > "$d/echo.pat"
echo_len=$(wc -c < "$d/echo.pat" | tr -d ' ')
trail_k=""
k=0
while [ "$k" -le "$echo_len" ]; do
    tail -c "$k" "$d/echo.pat" > "$d/echo.sfx"
    if [ "$size" -ge $((k + tr_len)) ] &&
       dd if="$d/pty.log" bs=1 skip=$((size - k - tr_len)) count="$tr_len" \
           2>/dev/null | cmp -s - "$d/term.tr" &&
       dd if="$d/pty.log" bs=1 skip=$((size - k)) count="$k" \
           2>/dev/null | cmp -s - "$d/echo.sfx"; then
        trail_k=$k
        break
    fi
    k=$((k + 1))
done
if [ -z "$trail_k" ]; then
    say "FAIL normal: restore sequence missing or not last:"
    tail -c 60 "$d/pty.log" | od -c
    fail=1
else
    say "   restore sequence last, pty EOT echo bytes after it: $trail_k"
fi
[ "$fail" -eq 0 ] && say "PASS normal exit (termios + restore triple at tail)"

# ---- 2. panic path: atexit restore after CRASH ---------------------------
pd=$d/panic
mkdir -p "$pd" || exit 1
ln -sfn "$PWD/vendor" "$pd/vendor" || exit 1
rm -f "$pd/term.ta"          # pre-contract probe: a bare-name term.ta copy
cat > "$pd/panic_probe.ta" <<'EOF'
import "tinyactor:lib/str"
import "adme:lib/term"

fn main() {
  let _i = term.init()
  let _e = term.enter()
  let _w = term.write("PANIC-PROBE-ENTERED")
  let a = 1
  let b = 0
  print(str.from_int(a / b))
}
EOF
say "== panic path (div-by-zero after term.enter)"
pout=$("$TINYACTOR" run "$pd/panic_probe.ta" 2>&1)
prc=$?
if [ "$prc" -eq 0 ]; then
    say "FAIL panic: probe exited 0, want crash"
    fail=1
fi
case $pout in
    *CRASH*) : ;;
    *) say "FAIL panic: no CRASH line:"; printf '%s\n' "$pout"; fail=1 ;;
esac
case $pout in
    *PANIC-PROBE-ENTERED*) : ;;
    *) say "FAIL panic: probe never entered raw mode"; fail=1 ;;
esac
case $pout in
    *"$(cat "$d/term.tr")") : ;;
    *) say "FAIL panic: no restore triple after crash:"; printf '%s\n' "$pout"; fail=1 ;;
esac
[ "$fail" -eq 0 ] && say "PASS panic path (atexit restore after CRASH, rc=$prc)"

[ "$fail" -eq 0 ] && say "PASS term_restore (2 paths)"
exit "$fail"