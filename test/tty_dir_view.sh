#!/bin/sh
# test/tty_dir_view.sh — opening a directory shows its entries as plain text,
# and K plumbs the entry under the caret relative to that directory.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

here=$(pwd)
adme="$here/scripts/adme"
d=$(mktemp -d /tmp/adme-dir-view.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
mkdir -p "$d/work" || exit 1
printf 'A-FILE\n' > "$d/work/a.txt"
printf 'B-FILE\n' > "$d/work/b.txt"
mkdir -p "$d/work/sub"
printf 'DECOY\n' > "$d/a.txt"

fail=0
say() { printf '%s\n' "$*"; }
bad() { say "FAIL $*"; fail=1; }

pty_drive --log "$d/t.log" --rows 24 --cols 100 \
  --shell "cd '$d'; sh '$adme' --no-9p '$d/work'; echo RC=\$? > '$d/rc'" \
  --wait '3 sub' \
  --send 'K' --wait 'A-FILE' \
  --send ':q!\r' > "$d/drive.log" 2>&1
if [ $? -ne 0 ] || [ "$(cat "$d/rc" 2>/dev/null)" != "RC=0" ]; then
    bad "pty session"; tail -20 "$d/drive.log"; tail -20 "$d/t.err" 2>/dev/null
    exit 1
fi

say "== directory entries are listed in sorted order"
for row in '1 a.txt' '2 b.txt' '3 sub'; do
    grep -aFq "$row" "$d/t.log" || bad "missing gutter row '$row'"
done

say "== K plumbs the first entry relative to the directory"
grep -aFq 'A-FILE' "$d/t.log" || bad "K did not open a.txt from the directory listing"
if grep -aFq 'DECOY' "$d/t.log"; then
    bad "K resolved a.txt against ADME_CWD instead of the shown directory"
fi
grep -aFq '/2]' "$d/t.log" || bad "the window counter did not show the opened file"

[ "$fail" -eq 0 ] && say "PASS tty_dir_view"
exit "$fail"