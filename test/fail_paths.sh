#!/bin/sh
# test/fail_paths.sh (spec L2 失败路径): readonly-path :w must report an
# error AND keep the buffer intact; opening a nonexistent file must error
# out with a non-zero exit code.
#
# Injection note: fileio uses temp+rename (atomic write), so a read-only
# FILE does not make :w fail — rename overwrites regardless of the target
# file's mode. The honest failure injection is a read-only DIRECTORY
# (rename needs dir write permission), which is what this test uses.
set -u
cd "$(dirname "$0")/.." || exit 1

fail=0
say() { printf '%s\n' "$*"; }

# ---- 1. read-only dir :w: error message + buffer intact + disk unchanged --
p=/tmp/adme-fail-ro/fail_ro.txt
msg="cannot write $p"
# 0:<col>:error — the message row cursor sits at the message length.
col=${#msg}
rm -rf /tmp/adme-fail-ro
mkdir -p /tmp/adme-fail-ro || exit 1
trap 'chmod 755 /tmp/adme-fail-ro 2>/dev/null; rm -rf /tmp/adme-fail-ro' EXIT
printf 'original line\n' > "$p" || exit 1
chmod 555 /tmp/adme-fail-ro || exit 1

# `h` after :w is required: a failed command renders no frame until the
# next input (editor.ta cmdline behaviour), and h shifts cursor 3 -> 2.
fx=/tmp/adme-fail-ro-fixture.jsonl
cat > "$fx" <<EOF
{"open": "$p"}
{"frame_next": true}
{"in": "iXYZ\u001b"}
{"frame_next": true}
{"in": ":w\n"}
{"in": "h", "dt": 120}
{"frame": "screen 24 80\nheader \"$p *\" -\nbody 2\nrow \"XYZoriginal line\" -\nrow \"\" -\ncmdline \"\"\ncursor 1 2\nmessage \"$msg\" 0:$col:error\n"}
{"file": "$p", "eq": "original line\n"}
{"alive": true}
{"in": ":q!\n"}
{"exit": 0}
EOF
say "== readonly :w (error row + buffer intact + disk unchanged)"
if ./scripts/adme --virtual --replay "$fx"; then
    say "PASS readonly :w"
else
    say "FAIL readonly :w (replay rc!=0)"
    fail=1
fi
rm -f "$fx"

# ---- 2. nonexistent file: readable error + non-zero exit ------------------
np=/tmp/adme-nonexistent-$$
err=$(./scripts/adme --virtual "$np" 2>&1)
rc=$?
say "== nonexistent file open"
if [ "$rc" -eq 0 ]; then
    say "FAIL nonexistent: exit 0, want non-zero"
    fail=1
elif ! printf '%s\n' "$err" | grep -q "cannot open $np"; then
    say "FAIL nonexistent: no 'cannot open' in output:"
    printf '%s\n' "$err"
    fail=1
else
    say "PASS nonexistent (rc=$rc): $(printf '%s\n' "$err" | grep 'cannot open')"
fi

[ "$fail" -eq 0 ] && say "PASS fail_paths (2 checks)"
exit "$fail"