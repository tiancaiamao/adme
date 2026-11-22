#!/bin/sh
# test/tty_c2_theme.sh — C2 end-to-end: the REAL binary in a real pty must
# pick up $HOME/.adme/config.toml on the tty path only. Three sessions in one
# case: (1) inline colorscheme path -> bg #123456; (2) no config -> built-in
# bg #1B1720; (3) bad color -> one 'theme:' message + built-in fallback.
# Each session gets its own HOME under a temp dir, never the developer's.
set -u
cd "$(dirname "$0")/.." || exit 1
. test/lib/pty_ready.sh
. test/lib/tty_home.sh

if ! reason=$(pty_available); then
    echo "SKIP: $reason"
    exit 77
fi

fail=0
say() { printf '%s\n' "$*"; }
d=$(mktemp -d /tmp/adme-c2-theme.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"
printf 'c2 theme tty probe\n' > "$d/f.txt" || exit 1

mkdir -p "$d/with/.adme" "$d/none" "$d/bad/.adme" || exit 1
cat > "$d/with/.adme/scheme.toml" <<'EOF'
bg = "#123456"
fg = "#FEDCBA"
bar_bg = "#010101"
signcol_fg = "#020202"
minibuffer_hl = "#030303"
[syntax]
default = { fg = "#FEDCBA", bg = "#123456" }
dot = { bg = "#123456" }
EOF
cat > "$d/with/.adme/config.toml" <<'EOF'
colorscheme = "scheme.toml"
[editor]
tabstop = 9
EOF
cat > "$d/bad/.adme/config.toml" <<'EOF'
[colorscheme]
bg = "nope"
fg = "#FEDCBA"
bar_bg = "#010101"
signcol_fg = "#020202"
minibuffer_hl = "#030303"
[colorscheme.syntax]
default = { fg = "#FEDCBA" }
EOF

session() { # $1 = HOME, $2 = log prefix
    rc=0
    pty_drive --log "$2.log" --rows 24 --cols 80 --send ':q!\n' \
        --shell "stty rows 24 cols 80
        env HOME='$1' sh '$PWD/scripts/adme' '$d/f.txt'
        echo ADME-RC=\$? > '$2.rc'" 2> "$2.err" || rc=$?
    if [ "$rc" -ne 0 ]; then
        say "FAIL tty_c2_theme: session $2 rc=$rc"
        cat "$2.err"
        fail=1
    fi
    if [ "$(cat "$2.rc" 2>/dev/null)" != "ADME-RC=0" ]; then
        say "FAIL tty_c2_theme: session $2 $(cat "$2.rc" 2>/dev/null)"
        fail=1
    fi
}

ESC=$(printf '\033')
has_sgr() { # $1 = log, $2 = SGR body, $3 = label
    if LC_ALL=C grep -aFq "${ESC}[$2m" "$1"; then
        say "ok - $3"
    else
        say "FAIL tty_c2_theme: $3 (no ${ESC}[$2m in $1)"
        fail=1
    fi
}

say "== real tty C2: HOME config changes the frame; no config keeps the default"
session "$d/with" "$d/with"
session "$d/none" "$d/none"
session "$d/bad" "$d/bad"
has_sgr "$d/with.log" '48;2;18;52;86' 'config colorscheme = "scheme.toml" -> bg #123456'
has_sgr "$d/none.log" '48;2;27;23;32' 'no config -> built-in bg #1B1720'
has_sgr "$d/bad.log" '48;2;27;23;32' 'bad color -> built-in bg #1B1720'
LC_ALL=C sed "s/${ESC}\[[0-9;?]*[A-Za-z]//g" "$d/bad.log" > "$d/bad.plain" 2>/dev/null
if LC_ALL=C grep -aFq "theme: bg: invalid color 'nope'" "$d/bad.plain"; then
    say 'ok - bad color is reported on one theme: message line'
else
    say 'FAIL tty_c2_theme: no one-line theme: message in transcript'
    fail=1
fi

[ "$fail" -eq 0 ] && say "PASS tty_c2_theme (with/without/bad HOME config)"
exit "$fail"