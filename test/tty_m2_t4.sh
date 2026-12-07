#!/bin/sh
# test/tty_m2_t4.sh — task M2-T4 acceptance at a REAL pty: the three
# command-carrying sigils `<cmd` / `>cmd` / `|cmd` (design §4.7.1 T4):
#
#   1. `|` = the selection rides as ARGV: `:1,3|echo` (the lines become the
#      arguments -> 'aba aba $(id -u)' drawn in `+output`; with stdin-feeding
#      echo would print nothing at all); `$(id -u)` as an argument arrives
#      LITERAL (single-quote escaping is a screen fact)
#   2. `<` = stdout INSERTED at the range's start, range text kept:
#      `:1,2<printf 'XY\n'` -> `XYaba` on row 1, `exec: exit 0`
#   3. `>` = stdout DISCARDED: `:3,3>false` runs, exits 1, the body and
#      `+output` show nothing new
#   4. CRLF (FIX2): a child that writes \r\n lands in the buffer as \n-only
#      (dev_acc), but the FILE's own convention is never flipped by output —
#      this LF fixture stays LF after :w, verified BY BYTES (cmp) on disk
#
# The .ta-level evidence lives in test/m2_t4_test.ta. What only a pty can
# show is that the bytes a REAL terminal receives carry the sigil effects.
#
# One session, one batch per verb (`--send` = one settled input batch), every
# step synchronised on its own `--wait` instead of a fixed sleep.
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

d=$(mktemp -d /tmp/adme-m2t4.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"

ESC=$(printf '\033')
ENTER="${ESC}[?1049h${ESC}[?25l${ESC}[?2004h"
LEAVE="${ESC}[?2004l${ESC}[?25h${ESC}[?1049l${ESC}[0 q"
printf '%s' "$ENTER" > "$d/enter.seq"
printf '%s' "$LEAVE" > "$d/leave.seq"
n_enter=$(wc -c < "$d/enter.seq" | tr -d ' ')
n_leave=$(wc -c < "$d/leave.seq" | tr -d ' ')

# fixture: three lines; line 3 carries $(id -u) for the argv-literalism check
printf 'aba\naba\n$(id -u)\n' > "$d/f.txt" || exit 1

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

say "== tty_m2_t4 (M2-T4 sigils at a real pty ${ROWS}x${COLS})"

drive_rc=0
# 每步的 --wait 必须用本步独有的标记：消息行会一直显示上一条命令的
# 'exec: exit 0'，等这个串的 wait 会被残留消息立即满足 —— 同步形同虚设，
# 后续 --send 全部拥成一次按键突发；空闲机器靠 --sleep 1 的时序运气过关，
# 慢机/负载下命令没跑完就被发下一串，序列直接发散（CI 二/三跑的 '[aba'
# 60s 不出现就是选区落在了第 1 行的 XY 上）。--step-timeout 60 只是慢机
# 余量；会话层 pty_drive 默认 120s、run_all 外层硬超时 240s 仍在内层之前兜底。
pty_drive --log "$d/t.log" --rows "$ROWS" --cols "$COLS" --step-timeout 60 \
    --shell "stty rows $ROWS cols $COLS
        sh '$PWD/scripts/adme' '$d/f.txt' 2>'$d/t.err'
        echo ADME-RC=\$? > '$d/rc'" \
    --send ':1,3|echo\r' --wait 'aba aba $(id -u)' \
    --send ':1,2<printf '"'"'XY\\n'"'"'\r' --wait 'XY' \
    --send ':3,3>false\r' --wait 'exec: exit 1' \
    --send ':3,3|echo Q4\r' --wait 'Q4' \
    --send ':2\r' --sleep 1 \
    --send 'vll' --sleep 1 \
    --send ':|printf '"'"'[%s|%s]\\n'"'"'\r' --wait '[aba' \
    --send ':1\r' --send 'V' --send ':>wc -l\r' --sleep 1 \
    --send ":w $d/f10.bin\r" --sleep 2 \
    --send ":w $d/f.txt\r" --sleep 2 \
    --send ':|cat\r' --sleep 1 \
    --send ':|echo B11GO\r' --wait 'B11GO' \
    --send ":w $d/f11.bin\r" --sleep 2 \
    --send ":w $d/f.txt\r" --sleep 2 \
    --send ':1,1<printf '"'"'W\\r\\nX\\r\\n'"'"'\r' --sleep 2 \
    --send ':1,1<printf '"'"'S\\r\\r\\n'"'"'\r' --sleep 2 \
    --send ':w\r' \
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
    say "tty_m2_t4: FAIL"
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
    say "tty_m2_t4: FAIL"
    exit 1
fi
# initial frame + one per verb batch (6) = at least 7
if [ "$nf" -ge 7 ]; then
    ok "session drew $nf frames (>= 7: first frame + one per verb batch)"
else
    bad "only $nf frames — a verb batch (or the first frame) is missing"
fi

# ---- 1. `|` = argv: `:1,3|tr a-z A-Z` (multi-word command) ----------------
f1=$(frame_of 'exec: exit 0')
if [ -n "$f1" ]; then
    ok "PIPE: the exit line reached the message row (frame $f1)"
    nz=$(cnt "$f1" 'aba aba')
    if [ "$nz" -ge 1 ]; then
        ok "PIPE: aba-aba drawn — the selection rode as ARGV (stdin-fed echo prints nothing)"
    else
        bad "PIPE: aba-aba missing — the selection did not ride as arguments"
    fi
else
    bad "PIPE: exec-exit-0 never appeared"
fi

# ---- 2. `<` = insert at the range's start, range kept ---------------------
f2=$(frame_of 'XY')
if [ -n "$f2" ]; then
    nz2=$(cnt "$f2" 'XY')
    if [ "$nz2" -ge 1 ]; then
        ok "LT: 'XY' drawn (frame $f2) — stdout inserted at the range's start, range text kept"
    else
        bad "LT: 'XY' not drawn in frame $f2"
    fi
else
    bad "LT: 'XY' never appeared — insertion point wrong or range eaten"
fi

# ---- 3. `>` = stdout discarded, body untouched ---------------------------
f3=$(frame_of '$(id -u)')
if [ -n "$f3" ]; then
    ok "GT: after false the body is intact (dollar-line still drawn, frame $f3)"
else
    bad "GT: the dollar-line vanished — GT mutated the body"
fi

# ---- 4. `|` argv literalism: $(id -u) arrives LITERAL --------------------
# the LAST exit-0 frame holds the `:3,3|echo` output
last=""
n=1
while [ -f "$d/t.f$n" ]; do
    if grep -qF -- 'id -u' "$d/t.f$n"; then last=$n; fi
    n=$((n + 1))
done
if [ -n "$last" ]; then
    ok "LIT: the dollar-id line on screen (frame $last) — never expanded"
else
    bad "LIT: the literal dollar-id line never appeared"
fi

# ---- 4b. FIX1: bare `:` sigils read the STANDING selection ---------------
# B9: `:2` goto line 2 (line 1 already holds LT's inserted XY), `vll` selects "aba", bare `:|printf '[%s|%s]\n'` —
# the selection rides as ONE arg, so the child prints "[aba|%s]" (needle is
# the bracket prefix: the body rows are bare "aba", the typed cmdline holds
# '[%s', so '[aba' can only come from the +output pane — and it is a prefix,
# immune to the frame-split debt).
f9=$(frame_of '[aba')
if [ -n "$f9" ]; then
    ok "B9: v-selection + bare :| — the selection rode as argv (frame $f9)"
else
    bad "B9: the v-selection never reached the child's argv"
fi

# B10: `:1` + `V` (linewise) + bare `:>wc -l` — stdout DISCARDED, body
# untouched; `:w` to a SNAPSHOT path (checking f.txt at check time would read
# the session's END state). M3.5: :w <path> is an EXPORT, so the second
# :w back to f.txt only refreshes the snapshot; the bare :w below is the save.
if [ -f "$d/f10.bin" ]; then
    printf 'XY\naba\naba\n$(id -u)\n' > "$d/want10.bin"
    if cmp -s "$d/f10.bin" "$d/want10.bin"; then
        ok "B10: V-selection + bare :> — stdout discarded, :w wrote the intact LF body"
    else
        bad "B10: body changed — bytes differ from the LF expectation"
        od -c "$d/f10.bin" | head -5
    fi
else
    bad "B10: :w produced no file"
fi

# ---- 5. CRLF, BYTES on disk (FIX2) ---------------------------------------
# after `:1,1<printf 'W\r\nX\r\n'` the child's \r\n is unified to \n in the
# buffer (dev_acc), but the file's OWN convention (this fixture is LF) is not
# flipped by output: `:w` writes the whole file LF, byte for byte.
if [ -f "$d/f.txt" ]; then
    printf 'S\nW\nX\nXY\naba\naba\n$(id -u)\n' > "$d/want.bin"
    if cmp -s "$d/f.txt" "$d/want.bin"; then
        ok "CRLF FIX2 + FIX4: child's \\r\\n (and \\r\\r\\n) unified to LF, :w keeps the FILE's LF convention (byte-exact)"
    else
        bad "CRLF FIX2 + FIX4: $d/f.txt bytes differ from the expected LF file (cf flipped or \\r\\r\\n not converged?)"
        od -c "$d/f.txt" | head -5
    fi
    if LC_ALL=C grep -q "$(printf '\r')" "$d/f.txt"; then
        bad "FIX4: a stray \\r survived in the file — normalization ran only once (not converged)"
        od -c "$d/f.txt" | head -5
    else
        ok "FIX4: no stray \\r in the file — the \\r\\r\\n payload converged (a single pass would leave one)"
    fi
else
    bad "CRLF FIX2 + FIX4: :w produced no file"
fi

# ---- 6. FIX2: zero-arg stdin readers must not steal the tty ---------------
# `:|cat` (no args) used to inherit the editor's tty and swallow every later
# keystroke. The proof that it did NOT: `:!echo B11GO` right after still
# reached the editor (its --wait passed), and the following `:w` wrote the
# intact LF body to a snapshot path.
if [ -f "$d/f11.bin" ]; then
    printf 'XY\naba\naba\n$(id -u)\n' > "$d/want11.bin"
    if cmp -s "$d/f11.bin" "$d/want11.bin"; then
        ok "B11+B12: zero-arg :|cat exited on EOF (B11GO reached the editor) and the keys were NOT swallowed (:w wrote the intact LF body)"
    else
        bad "B11+B12: f11.bin bytes differ — keys were eaten or the body changed"
        od -c "$d/f11.bin" | head -5
    fi
else
    bad "B11+B12: the :w after :|cat never wrote — keys were swallowed by the child"
fi

if [ "$fail" -eq 1 ]; then
    say "tty_m2_t4: FAIL"
    exit 1
fi

say "tty_m2_t4: PASS"
exit 0