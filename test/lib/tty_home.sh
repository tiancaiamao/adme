#!/bin/sh
# test/lib/tty_home.sh — HOME isolation for pty cases that start the REAL
# binary in term mode (test/lib/pty_ready.sh style: source it, call one function).
#
# Why: C2 reads $HOME/.adme/config.toml only on the tty path. If a case inherits
# the developer's HOME, its SGR assertions silently depend on that machine's
# config. Each script already has its own `d=$(mktemp -d)` + `trap 'rm -rf "$d"'
# EXIT`, so we put the sandbox HOME at "$d/home" — no second lifetime to manage,
# and a standalone `HOME=/tmp/xxx sh test/tty_*.sh` is deterministic too.
#
# Usage (after cd to the repo root and after the script created $d):
#   . test/lib/tty_home.sh
#   tty_home_init "$d"
#
# The toolchain is resolved BEFORE HOME is replaced: a caller may have already
# overridden HOME (the C2 reproduction does exactly that), so the default pin
# tree comes from the real account home (~user, not $HOME). An explicit absolute
# TINYACTOR is always respected.
tty_home_init() {
  tty_home_d=${1:-}
  if [ -z "$tty_home_d" ]; then
    echo "tty_home_init: missing temp dir (call tty_home_init \"\$d\")" >&2
    return 2
  fi

  tty_home_real=$(eval echo ~"$(id -un)" 2>/dev/null) || tty_home_real=$HOME
    case "${TINYACTOR:-}" in
    ""|"$HOME/project/tinyactor-pin/tinyactor")
      TINYACTOR="${TA_PIN_DIR:-$tty_home_real/project/tinyactor-pin}/tinyactor" ;;
  esac
  case "$TINYACTOR" in
    /*) ;;
    *) TINYACTOR=$(CDPATH= cd -- "$(dirname -- "$TINYACTOR")" && pwd)/$(basename -- "$TINYACTOR") ;;
  esac
  export TINYACTOR

  mkdir -p "$tty_home_d/home" || return 1
  HOME="$tty_home_d/home"
  export HOME
  unset tty_home_d tty_home_real
}