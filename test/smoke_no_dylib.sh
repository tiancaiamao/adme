#!/bin/sh
# smoke_no_dylib.sh (spec L1): with lib/*.dylib moved away, startup must
# fail with a READABLE error and a NON-ZERO exit code — and the dylibs must
# be restored on every path (trap EXIT; mv, never rm).
set -u
cd "$(dirname "$0")/.." || exit 1
root=$(pwd)

fail=0
say() { printf '%s\n' "$*"; }

# 直跑 CLI 用的工具链：默认 = lock sha 安装根下的 tinyactor CLI（安装根里还有
# tavm 等其它产物，这里要执行的是 CLI 本身；与 Makefile/scripts/adme **同源
# 不同形**：那边是根目录，这边 + /tinyactor，改 lock 解析必须同步）。
TINYACTOR="${TINYACTOR:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)/tinyactor}"

mv_dylib() {
  for m in text term; do
    if [ -e "lib/$m.dylib" ]; then
      mv "lib/$m.dylib" "lib/$m.dylib.smoke_bak"
    fi
  done
}

restore() {
  for m in text term; do
    if [ -e "lib/$m.dylib.smoke_bak" ]; then
      mv "lib/$m.dylib.smoke_bak" "lib/$m.dylib"
    fi
  done
}
trap restore EXIT

mv_dylib

# 1) CLI path: scripts/adme must pre-flight the missing dylibs.
out=$(sh scripts/adme </dev/null 2>&1 >/dev/null); rc=$?

# 2) direct `tinyactor run` path: the TA self-check in app/main.ta runs;
#    the current tavm aborts on the first C call into a missing dylib
#    ("unknown C function ..." — readable, non-zero); older tavm returned
#    nil silently and the TA null?() check reports it (upstream #203).
out2=$(sh "$TINYACTOR" run app/main.ta </dev/null 2>&1 >/dev/null); rc2=$?

restore
trap - EXIT

if [ "$rc" -eq 0 ]; then
  say "FAIL: scripts/adme exited 0 with dylibs moved away"
  fail=1
fi
case "$out" in
  *dylib*) say "OK: scripts/adme readable error (exit $rc): $out" ;;
  *) say "FAIL: scripts/adme stderr not readable: [$out]"; fail=1 ;;
esac

if [ "$rc2" -eq 0 ]; then
  say "FAIL: tinyactor run app/main.ta exited 0 with dylibs moved away"
  fail=1
fi
case "$out2" in
  *text*|*term*|*module*) say "OK: direct run readable error (exit $rc2): $out2" ;;
  *) say "FAIL: direct run stderr not readable: [$out2]"; fail=1 ;;
esac

if [ ! -e lib/text.dylib ] || [ ! -e lib/term.dylib ]; then
  say "FAIL: dylibs not restored"
  fail=1
else
  say "OK: lib/text.dylib lib/term.dylib restored"
fi

if [ "$fail" -eq 0 ]; then
  say "PASS"
else
  exit 1
fi