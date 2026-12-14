#!/bin/sh
# toolchain_bootstrap_test — make toolchain 的冷启动契约（不真编译 tinyactor）：
#   1. lock 安装根还没建时，TINYACTOR=<新根> 被当成**树根**而不是 CLI 路径；
#   2. bootstrap CLI 可以是任意版本，且不必在 lock 根里；
#   3. TA_BOOTSTRAP 显式 / 自动发现（~/tools/ta-*/tinyactor）都能指到它；
#   4. 装的是 lock 那版（由 vendor/tinyactor 决定），不是 bootstrap CLI 的版本；
#   5. TINYACTOR=<root>/tinyactor 兼容形态也装进 <root>，不会撞 CLI 文件。
# 用沙箱 Makefile + 假 CLI/vendor 树；每次新建临时目录，绝不碰真工具链。
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/adme-ta-boot-test.XXXXXX")
trap 'rm -r "$tmp" 2>/dev/null || true' EXIT HUP INT TERM

mkdir -p "$tmp/repo/vendor/tinyactor" "$tmp/home/tools/ta-19d8609"
cp "$here/Makefile" "$here/tinyactor.deps" "$here/tinyactor.lock" "$tmp/repo/"

# 假 bootstrap CLI：--version 可跑（发现逻辑的准入条件），vendor 记一笔。
cat > "$tmp/home/tools/ta-19d8609/tinyactor" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then
    echo 'tavm 19d8609 (TA_ABI_VERSION 5, TA_BC_VERSION 4)'
    exit 0
fi
printf 'bootstrap=%s args=%s\n' "$0" "$*" >> "$BOOT_LOG"
EOF
chmod +x "$tmp/home/tools/ta-19d8609/tinyactor"

# 假 vendor 树：install 把「lock 版」的 CLI 和 PREFIX 标记落到安装根。
cat > "$tmp/repo/vendor/tinyactor/Makefile" <<'EOF'
all:
	@:
install:
	@mkdir -p "$(PREFIX)"
	@printf '#!/bin/sh\necho "tavm f8b56a4 (TA_ABI_VERSION 4, TA_BC_VERSION 4)"\n' > "$(PREFIX)/tinyactor"
	@chmod +x "$(PREFIX)/tinyactor"
	@printf '%s\n' "$(PREFIX)" > "$(PREFIX)/.installed"
EOF

boot_cli="$tmp/home/tools/ta-19d8609/tinyactor"
boot_log="$tmp/boot.log"
: > "$boot_log"

fail() { echo "FAIL toolchain_bootstrap: $*" >&2; exit 1; }

run_boot() { # $1 = 期望安装根, $2 = 传给 make 的 TINYACTOR, 其余 = make 变量覆盖
    install_root=$1; shift
    ta_arg=$1; shift
    ( cd "$tmp/repo" && HOME="$tmp/home" BOOT_LOG="$boot_log" PATH=/usr/bin:/bin \
        make toolchain TINYACTOR="$ta_arg" "$@" ) > "$tmp/make.log" 2>&1 \
        || { cat "$tmp/make.log" >&2; fail "make toolchain 失败"; }
    [ -x "$install_root/tinyactor" ] || fail "$install_root/tinyactor 没装出来"
    [ "$( "$install_root/tinyactor" --version )" = \
      'tavm f8b56a4 (TA_ABI_VERSION 4, TA_BC_VERSION 4)' ] \
        || fail "装出来的不是 lock 版"
    [ "$(cat "$install_root/.installed")" = "$install_root" ] || fail "PREFIX 不是树根"
    grep -q 'args=vendor' "$boot_log" || fail "bootstrap CLI 没跑 vendor"
}

# 1) 显式 TA_BOOTSTRAP（树根形态）+ 尚未存在的树根
run_boot "$tmp/root-explicit" "$tmp/root-explicit" \
    "TA_BOOTSTRAP=$tmp/home/tools/ta-19d8609"
# 2) TINYACTOR 兼容形态（已存在的 CLI 路径）：树根由 dirname 得出
mkdir -p "$tmp/root-cli-shape"
printf '#!/bin/sh\necho stale\n' > "$tmp/root-cli-shape/tinyactor"
chmod +x "$tmp/root-cli-shape/tinyactor"
run_boot "$tmp/root-cli-shape" "$tmp/root-cli-shape/tinyactor" \
    "TA_BOOTSTRAP=$boot_cli"
# 3) 不传 TA_BOOTSTRAP：从 HOME/tools/ta-*/tinyactor 自动发现
: > "$boot_log"
run_boot "$tmp/home/tools/ta-f8b56a4" "$tmp/home/tools/ta-f8b56a4"


echo "PASS toolchain_bootstrap: 任意版本 CLI 可 bootstrap；装 lock 版；树根/CLI 形态都对（3 组）"