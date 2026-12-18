#!/bin/sh
# test/tty_launcher_cwd.sh — CLI paths are relative to the CALLER's cwd, not to
# the repo root the launcher must cd into for `app/main.tabc` and the compile
# half. (The old reason given here — cwd-relative dlopen — is obsolete: since
# upstream #653 tavm resolves C modules next to its own executable, see
# docs/c-module.md §6.2. The assertion itself is about CLI path semantics and
# is unaffected.)
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
adme="$here/scripts/adme"
d=$(mktemp -d /tmp/adme-launcher-cwd.XXXXXX) || exit 1
trap 'rm -rf "$d"' EXIT
fail=0
say() { printf '%s\n' "$*"; }

# 1. relative file positional: the file exists ONLY in the caller's cwd.
name="only-in-caller-$$.txt"
printf 'caller marker\n' > "$d/$name" || exit 1
(cd "$d" && printf ':q!\n' | "$adme" --virtual "$name" >/dev/null 2>"$d/err1")
rc=$?
say "== relative file from another cwd"
if [ "$rc" -eq 0 ]; then
    say "PASS relative file"
else
    say "FAIL relative file (rc=$rc)"
    sed -n '1,5p' "$d/err1"
    fail=1
fi

# 2. relative --record output lands in the caller's cwd too.
rec="rec-$$.jsonl"
(cd "$d" && printf ':q!\n' | "$adme" --virtual --record "$rec" >/dev/null 2>"$d/err2")
rc=$?
say "== relative --record from another cwd"
if [ "$rc" -eq 0 ] && [ -s "$d/$rec" ]; then
    say "PASS relative --record"
else
    say "FAIL relative --record (rc=$rc, present=$([ -s "$d/$rec" ] && echo yes || echo no))"
    sed -n '1,5p' "$d/err2"
    fail=1
fi

[ "$fail" -eq 0 ] && say "PASS tty_launcher_cwd (2 checks)"
exit "$fail"