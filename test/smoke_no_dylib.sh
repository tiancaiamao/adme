#!/bin/sh
# smoke_no_dylib.sh (spec L1): with a C module library missing, startup must
# fail with a READABLE error and a NON-ZERO exit code — and the repo must be
# left exactly as found on every path (mv, never rm; trap EXIT).
#
# tavm resolves lazy C modules ONLY next to the host executable
# (<dir of tavm>/lib/<mod>.<ext>, host_module_path — upstream #653), so a
# missing module has to be produced where the loader actually looks:
#   (1) repo lib/<mod>.<ext> gone  → scripts/adme's own pre-flight is the guard
#       (it judges the repo product; that IS its L1 contract).
#   (2) host lib/<mod>.<ext> gone  → tavm's load-failure diagnostic. Moving the
#       repo's lib/ can no longer produce it (the loader never looks there), so
#       this half runs from a TEMP INSTALL ROOT: its own copy of tavm + the
#       tinyactor CLI (TAVM=$SCRIPT_DIR/tavm, lib/* seeds from $SCRIPT_DIR) + a
#       lib/ of symlinks with the modules left out. Same shape as upstream
#       vendor/tinyactor/test/run_crash_tests.sh; nothing in the repo moves.
set -u
cd "$(dirname "$0")/.." || exit 1
root=$(pwd)

fail=0
say() { printf '%s\n' "$*"; }

# 直跑 CLI 用的工具链：默认 = lock sha 安装根下的 tinyactor CLI（安装根里还有
# tavm 等其它产物，这里要执行的是 CLI 本身；与 Makefile/scripts/adme **同源
# 不同形**：那边是根目录，这边 + /tinyactor，改 lock 解析必须同步）。
TINYACTOR="${TINYACTOR:-$HOME/tools/ta-$(awk -F"\t" '$1 == "tinyactor" {print substr($4,1,7)}' tinyactor.lock 2>/dev/null)/tinyactor}"
# 安装根 = CLI 所在目录（tavm 与 lib/ 都在它下面），临时安装根照它的形状造。
tree=$(dirname "$TINYACTOR")
# 运行期库扩展名：与 Makefile / scripts/adme 的 uname 分支同源。
case "$(uname -s)" in
  Darwin) ext=dylib ;;
  *) ext=so ;;
esac
mods="text term"

tmp=
mv_dylib() {
  for m in $mods; do
    if [ -e "lib/$m.$ext" ]; then
      mv "lib/$m.$ext" "lib/$m.$ext.smoke_bak"
    fi
  done
}

restore() {
  for m in $mods; do
    if [ -e "lib/$m.$ext.smoke_bak" ]; then
      mv "lib/$m.$ext.smoke_bak" "lib/$m.$ext"
    fi
  done
  [ -n "$tmp" ] && rm -rf "$tmp"
}
trap restore EXIT

mv_dylib

# 1) CLI path: scripts/adme must pre-flight the missing dylibs.
out=$(sh scripts/adme </dev/null 2>&1 >/dev/null); rc=$?

# 2) direct `tinyactor run` path (temp install root, see the header): tavm
#    aborts on the first C call into a module its host lib/ lacks
#    ("cannot load C module 'text' from <tmp>/lib/text.<ext>" — readable,
#    non-zero).
tmp=$(mktemp -d "${TMPDIR:-/tmp}/adme-no-dylib-XXXXXX") || { say "FAIL: mktemp -d failed"; exit 1; }
mkdir -p "$tmp/lib" || { say "FAIL: cannot create $tmp/lib"; exit 1; }
for f in "$tree"/lib/*; do
  case "$(basename "$f")" in
    text."$ext"|term."$ext") continue ;;
  esac
  ln -s "$f" "$tmp/lib/$(basename "$f")" || { say "FAIL: symlink $f failed"; exit 1; }
done
cp "$tree/tavm" "$tmp/tavm" && chmod +x "$tmp/tavm" || { say "FAIL: cannot copy $tree/tavm"; exit 1; }
cp "$TINYACTOR" "$tmp/tinyactor" || { say "FAIL: cannot copy $TINYACTOR"; exit 1; }
out2=$(sh "$tmp/tinyactor" run app/main.ta </dev/null 2>&1 >/dev/null); rc2=$?

restore
trap - EXIT

if [ "$rc" -eq 0 ]; then
  say "FAIL: scripts/adme exited 0 with dylibs moved away"
  fail=1
fi
case "$out" in
  *dylib*|*so*) say "OK: scripts/adme readable error (exit $rc): $out" ;;
  *) say "FAIL: scripts/adme stderr not readable: [$out]"; fail=1 ;;
esac

if [ "$rc2" -eq 0 ]; then
  say "FAIL: tinyactor run app/main.ta exited 0 with no host dylibs"
  fail=1
fi
case "$out2" in
  *text*|*term*|*module*) say "OK: direct run readable error (exit $rc2): $out2" ;;
  *) say "FAIL: direct run stderr not readable: [$out2]"; fail=1 ;;
esac

if [ ! -e "lib/text.$ext" ] || [ ! -e "lib/term.$ext" ]; then
  say "FAIL: dylibs not restored"
  fail=1
else
  say "OK: lib/text.$ext lib/term.$ext restored"
fi

if [ "$fail" -eq 0 ]; then
  say "PASS"
else
  exit 1
fi