#!/bin/sh
# test/tty_c3_hl.sh — C3b end-to-end: the REAL binary in a real pty must turn
# tree-sitter captures into coloured runs only on the tty path, and degrade
# silently (or with at most one explicit-config message) when assets are gone.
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
d=$(mktemp -d /tmp/adme-c3-hl.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
tty_home_init "$d"

cp test/fixtures/ts/sample.json "$d/sample.json" || exit 1
cp test/fixtures/ts/json.so "$d/json.so" || exit 1
cp test/fixtures/ts/highlights.scm "$d/highlights.scm" || exit 1
cp test/fixtures/ts/bad_query.scm "$d/bad_query.scm" || exit 1

# with: full assets, no explicit [filetypes.*] (silent path)
mkdir -p "$d/with/.adme/tree-sitter/parsers" "$d/with/.adme/tree-sitter/queries/json" || exit 1
cp "$d/json.so" "$d/with/.adme/tree-sitter/parsers/json.so" || exit 1
cp "$d/highlights.scm" "$d/with/.adme/tree-sitter/queries/json/highlights.scm" || exit 1
cat > "$d/with/.adme/config.toml" <<'EOF'
[tree_sitter]
parser_dir = "~/.adme/tree-sitter/parsers"
syntax_query_dir = "~/.adme/tree-sitter/queries"
EOF

# none: config present but no assets at all — completely silent
mkdir -p "$d/none/.adme" || exit 1
cp "$d/with/.adme/config.toml" "$d/none/.adme/config.toml" || exit 1

# noso: explicit language, parser missing
mkdir -p "$d/noso/.adme/tree-sitter/queries/json" || exit 1
cp "$d/with/.adme/config.toml" "$d/noso/.adme/config.toml" || exit 1
cp "$d/highlights.scm" "$d/noso/.adme/tree-sitter/queries/json/highlights.scm" || exit 1
cat >> "$d/noso/.adme/config.toml" <<'EOF'
[filetypes.json]
extensions = ["json"]
EOF

# noq: explicit language, parser present, query missing
mkdir -p "$d/noq/.adme/tree-sitter/parsers" "$d/noq/.adme/tree-sitter/queries/json" || exit 1
cp "$d/with/.adme/config.toml" "$d/noq/.adme/config.toml" || exit 1
cp "$d/json.so" "$d/noq/.adme/tree-sitter/parsers/json.so" || exit 1
cat >> "$d/noq/.adme/config.toml" <<'EOF'
[filetypes.json]
extensions = ["json"]
EOF

# badq: explicit language, query file does not compile
mkdir -p "$d/badq/.adme/tree-sitter/parsers" "$d/badq/.adme/tree-sitter/queries/json" || exit 1
cp "$d/with/.adme/config.toml" "$d/badq/.adme/config.toml" || exit 1
cp "$d/json.so" "$d/badq/.adme/tree-sitter/parsers/json.so" || exit 1
cp "$d/bad_query.scm" "$d/badq/.adme/tree-sitter/queries/json/highlights.scm" || exit 1
cat >> "$d/badq/.adme/config.toml" <<'EOF'
[filetypes.json]
extensions = ["json"]
EOF

# a syntax-error file: has_error must NOT extinguish the other captures
printf '{\n  "n": 42\n  "bad":\n}\n' > "$d/bad.json" || exit 1
# binary + single 1MB line: no crash, no hang
python3 -c 'import os,sys; open(sys.argv[1],"wb").write(bytes(range(256))*512)' "$d/bin.dat" || exit 1
python3 -c 'import sys; open(sys.argv[1],"wb").write(b"{\"n\":42,\"s\":\"" + b"x"*1048550 + b"\"}")' "$d/long.json" || exit 1
# Large valid JSON (>=3000 lines, >=100KB) to exercise a full 512-line context
# window with only 24 visible rows. Some entries carry comment-shaped strings.
python3 - "$d/big.json" <<'PY' || exit 1
import sys
with open(sys.argv[1], "w") as f:
    f.write("{\n")
    for i in range(5000):
        if i % 17 == 0:
            f.write('  "comment_%05d": "/* block %d */",\n' % (i, i))
        else:
            f.write('  "key_%05d": %d,\n' % (i, i))
    f.write('  "last": 1\n}\n')
PY

if [ "$(wc -l < "$d/big.json")" -lt 3000 ] || [ "$(wc -c < "$d/big.json")" -lt 100000 ]; then
    say "FAIL tty_c3_hl: big fixture too small"
    fail=1
fi


session() { # $1 = HOME, $2 = log prefix, $3 = file, $4... = extra pty args
    rc=0
    home=$1; prefix=$2; file=$3
    shift 3
    pty_drive --log "$prefix.log" --rows 24 --cols 80 --session-timeout 30 "$@" --send ':q!\n' \
        --shell "stty rows 24 cols 80
        env HOME='$home' sh '$PWD/scripts/adme' '$file'
        echo ADME-RC=\$? > '$prefix.rc'" 2> "$prefix.err" || rc=$?
    if [ "$rc" -ne 0 ]; then
        say "FAIL tty_c3_hl: session $prefix rc=$rc"
        cat "$prefix.err"
        fail=1
    fi
    if [ "$(cat "$prefix.rc" 2>/dev/null)" != "ADME-RC=0" ]; then
        say "FAIL tty_c3_hl: session $prefix $(cat "$prefix.rc" 2>/dev/null)"
        fail=1
    fi
}

ESC=$(printf '\033')
has_sgr() { # $1 = log, $2 = SGR body, $3 = label
    if LC_ALL=C grep -aFq "${ESC}[$2m" "$1"; then
        say "ok - $3"
    else
        say "FAIL tty_c3_hl: $3 (no ${ESC}[$2m in $1)"
        fail=1
    fi
}
no_sgr() { # $1 = log, $2 = SGR body, $3 = label
    if LC_ALL=C grep -aFq "${ESC}[$2m" "$1"; then
        say "FAIL tty_c3_hl: $3 (unexpected ${ESC}[$2m)"
        fail=1
    else
        say "ok - $3"
    fi
}
plain() { LC_ALL=C sed "s/${ESC}\[[0-9;?]*[A-Za-z]//g" "$1" > "$1.plain" 2>/dev/null; }
has_bytes() { # $1 = log, $2 = literal bytes, $3 = label
    if LC_ALL=C grep -aFq "$2" "$1"; then
        say "ok - $3"
    else
        say "FAIL tty_c3_hl: $3 (no '$2' in transcript)"
        fail=1
    fi
}
has_msg() { # $1 = log, $2 = message, $3 = label
    plain "$1"
    if LC_ALL=C grep -aFq "$2" "$1.plain"; then
        say "ok - $3"
    else
        say "FAIL tty_c3_hl: $3 (no '$2' in transcript)"
        fail=1
    fi
}
frame_has_sgr() { # $1 = log, $2 = frame index, $3 = SGR body, $4 = label
    if python3 - "$1" "$2" "$3" <<'PY'
import re, sys
s = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
frames = re.split(r"\x1b\[[0-9;]* q", s)[1:]
idx = int(sys.argv[2])
needle = "\x1b[" + sys.argv[3] + "m"
raise SystemExit(0 if idx < len(frames) and needle in frames[idx] else 1)
PY
    then
        say "ok - $4"
    else
        say "FAIL tty_c3_hl: $4 (no $3 in frame $2)"
        fail=1
    fi
}


say "== real tty C3b: assets -> colour; no assets -> silent; explicit failures -> one line"
session "$d/with" "$d/with" "$d/sample.json"
session "$d/none" "$d/none" "$d/sample.json"
session "$d/noso" "$d/noso" "$d/sample.json"
session "$d/noq" "$d/noq" "$d/sample.json"
session "$d/badq" "$d/badq" "$d/sample.json"
session "$d/with" "$d/badjson" "$d/bad.json"
session "$d/with" "$d/bin" "$d/bin.dat"
session "$d/with" "$d/long" "$d/long.json"
session "$d/with" "$d/big_first" "$d/big.json"
session "$d/with" "$d/big_mid" "$d/big.json" --send ':2000\r' --sleep 0.6
session "$d/with" "$d/big_eof" "$d/big.json" --send 'G' --sleep 0.6

# Same explicit-failure config, but exercise the editor verbs that must be
# unaffected: cursor/scroll, dirty marker, :w, search, +output, q exit code.
session "$d/noso" "$d/ops" "$d/sample.json" \
    --send 'x' --sleep 0.2 --send 'G' --sleep 0.1 --send 'gg' --sleep 0.1 \
    --send ':w\r' --sleep 0.2 --send '/name\r' --sleep 0.2 --send 'n' --sleep 0.2 \
    --send ':1|echo C3BOK\r' --sleep 0.5

# 38;2;255;158;59 = constant.builtin; 38;2;97;220;165 = string;
# 38;2;156;171;202 = punctuation, present on every generated JSON line.

has_sgr "$d/with.log" '38;2;255;158;59' 'json constant.builtin capture gets the constant tag colour'
has_sgr "$d/with.log" '38;2;97;220;165' 'json string capture gets the string tag colour'
has_sgr "$d/with.log" '48;2;27;23;32' 'plain text keeps the default background'
has_sgr "$d/with.log" '38;2;230;210;158' 'plain text keeps the default foreground'
no_sgr "$d/none.log" '38;2;255;158;59' 'no parser/query -> no syntax colour'
has_sgr "$d/none.log" '48;2;27;23;32' 'no assets still enters the editor normally'
has_msg "$d/noso.log" 'syntax: json: missing parser' 'explicit missing parser -> one syntax message'
has_msg "$d/noq.log" 'syntax: json: missing query' 'explicit missing query -> one syntax message'
has_msg "$d/badq.log" 'syntax: json: bad query' 'explicit bad query -> one syntax message'
has_sgr "$d/badjson.log" '38;2;156;171;202' 'root.has_error() keeps other captures coloured'
has_bytes "$d/bin.log" '?25h' 'binary file does not wedge the editor'
has_bytes "$d/long.log" '?25h' 'single 1MB line does not wedge the editor'
no_sgr "$d/long.log" '38;2;97;220;165' '1MB single line degrades: no syntax run'
frame_has_sgr "$d/big_first.log" 0 '38;2;156;171;202' 'large file first screen keeps syntax colour'
frame_has_sgr "$d/big_mid.log" 1 '38;2;156;171;202' 'large file middle keeps syntax colour'
frame_has_sgr "$d/big_eof.log" 1 '38;2;156;171;202' 'large file EOF keeps syntax colour'

plain "$d/ops.log"

has_msg "$d/ops.log" '*' 'explicit failure: dirty marker still works'
has_msg "$d/ops.log" '[1/2]' 'explicit failure: search still works'
has_msg "$d/ops.log" 'C3BOK' 'explicit failure: +output still works'

[ "$fail" -eq 0 ] && say "PASS tty_c3_hl (assets/silent/3 failures/has_error/big/binary/ops)"

exit "$fail"