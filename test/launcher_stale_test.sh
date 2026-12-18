#!/bin/sh
# launcher_stale_test — scripts/adme 的**过期判定契约**（沙箱：假 make + 假 tavm，
# 不真编译、不碰真工具链）。契约三条（见 scripts/adme 的 stale_targets 注释）：
#   A. **控制面（9p 客户端）永不编译**：`-9p write /ctl` / `-9p read <path>`
#      即使源码真的变了也不重建 —— 否则按键（SPC f f / SPC b b / SPC y /
#      contrib/*）会把「源码变了」翻译成一次全量 make -B。
#   B. **新增无关 .ta 不算过期**：import 只有 `import "<树>:<路径>"` 一种形态，
#      新文件不进镜像 ⇒ 别人（agent / 测试探针）在仓库里建一个 .ta，不该让
#      下一次启动白等一次全量重建。
#   C. **仍然 fail-closed**：清单内文件变新、清单条目消失（删/改名）、工具链换树
#      ⇒ 真启动必须重建；绝不静默跑旧镜像（BLOCKER-1）。
#   D. **宿主旁的安装副本缺/旧 ⇒ 重建**（stale_targets 的 (d)，上游 #653）：
#      tavm 只在 <tavm 所在目录>/lib/ 找 C 模块，那一份缺了/与仓库产物不同就
#      必须让 make 装回去（判定在 launcher、安装执行在 Makefile 的 INSTALL_LIB）。
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/adme-stale-test.XXXXXX")
trap 'rm -r "$tmp" 2>/dev/null || true' EXIT HUP INT TERM

case "$(uname -s)" in Darwin) ext=dylib ;; *) ext=so ;; esac
repo="$tmp/repo"
tree="$tmp/home/tools/ta-f8b56a4"
makelog="$tmp/make.log"
tavmlog="$tmp/tavm.log"

fail() { echo "FAIL launcher_stale: $*" >&2; exit 1; }

# ---- 沙箱仓库 -------------------------------------------------------------
mkdir -p "$repo/scripts" "$repo/app" "$repo/lib" "$repo/src" \
         "$repo/vendor/tinyactor" "$repo/.build" "$tmp/bin" "$tree/lib"
cp "$here/scripts/adme" "$repo/scripts/adme"
cp "$here/tinyactor.lock" "$repo/tinyactor.lock"
printf 'fn main() {\n  1\n}\n' > "$repo/app/main.ta"
printf 'fn helper() {\n  2\n}\n' > "$repo/app/helper.ta"
# MODS 与 Makefile 的 `MODS :=` 逐字同源（scripts/adme 的 mods 变量同上）。
MODS="text term unixsock ts outq"
for m in $MODS; do
    printf '/* %s */\n' "$m" > "$repo/src/$m.c"
done
printf '/* ta.h */\n' > "$repo/vendor/tinyactor/ta.h"
printf '/* ta_inline.h */\n' > "$repo/vendor/tinyactor/ta_inline.h"
for m in $MODS; do
    printf 'fakedylib\n' > "$repo/lib/$m.$ext"
done

printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$TAVM_LOG"\n' > "$tree/tavm"
printf '#!/bin/sh\nexit 0\n' > "$tree/tinyactor"
printf 'seed\n' > "$tree/lib/bootstrap.tabc"
printf 'fn str() { 1 }\n' > "$tree/lib/str.ta"
printf 'fn list() { 1 }\n' > "$tree/lib/list.ta"
# 宿主旁的安装副本（与仓库产物同内容 ⇒ 稳态不重建；见 case D）。
for m in $MODS; do
    cp "$repo/lib/$m.$ext" "$tree/lib/$m.$ext"
done
chmod +x "$tree/tavm" "$tree/tinyactor"

# 假 make：只记账 + 模拟 recipe 的效果（touch 目标；镜像则连清单一起重落）。
cat > "$tmp/bin/make" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$MAKE_LOG"
gate=0; force=0
for a in "$@"; do
    case "$a" in
        ta-gate) gate=1 ;;
        -B) force=1 ;;
    esac
done
[ "$gate" = 1 ] && exit 0
[ "$force" = 1 ] || exit 0
for a in "$@"; do
    case "$a" in
        -*) ;;
        *=*) ;;
        app/main.tabc)
            sh scripts/adme --print-image-srcs > .build/main.tabc.src.tmp \
                && mv .build/main.tabc.src.tmp .build/main.tabc.src
            printf "image\n" > app/main.tabc ;;
                # lib/<mod>.<ext>：假装 CC 出产物，再**装**到宿主旁（Makefile 的
        # INSTALL_LIB 的等价物；TINYACTOR 传来的是树根）。
        lib/*) : > "$a"; cp "$a" "$TINYACTOR/lib/${a##*/}" 2>/dev/null || true ;;
    esac
done
EOF
chmod +x "$tmp/bin/make"

# 清单 + 产物：image 最后落（mtime 最新于全部输入）。
( cd "$repo" && TINYACTOR="$tree" sh scripts/adme --print-image-srcs > .build/main.tabc.src )
printf "image\n" > "$repo/app/main.tabc"

# ---- 驱动 ----------------------------------------------------------------
# adme <args...>：在沙箱仓库里跑 launcher；把 make/tavm 的记账清空后返回 rc。
adme() {
    : > "$makelog"; : > "$tavmlog"
    ( cd "$repo" && HOME="$tmp/home" PATH="$tmp/bin:$PATH" TINYACTOR="$tree" \
        MAKE_LOG="$makelog" TAVM_LOG="$tavmlog" sh scripts/adme "$@" ) \
        > "$tmp/out.log" 2> "$tmp/err.log"
}
rebuilt() { grep -q -- '-B' "$makelog"; }          # 有没有跑过重建
ran_editor() { grep -q -- '-q app/main.tabc' "$tavmlog"; }
clean_logs() { : > "$makelog"; : > "$tavmlog"; }

# --- A. 控制面永不编译（源码真的改了也不编） --------------------------------
adme -9p write /ctl "echo hi" || { cat "$tmp/err.log" >&2; fail "A1 9p write rc!=0"; }
rebuilt && fail "A1 9p write 触发了重建（记到: $(cat "$makelog")）"
grep -q -- '-9p write /ctl' "$tavmlog" || fail "A1 9p write 没把参数交给 tavm"

touch "$repo/app/main.ta"
adme -9p read /index || { cat "$tmp/err.log" >&2; fail "A2 9p read rc!=0"; }
rebuilt && fail "A2 源码变新后 9p read 仍然触发了重建"
adme -9p="$tmp/x.sock" write /ctl "echo hi"
rebuilt && fail "A3 -9p=<sock> 形态触发了重建"
touch "$repo/src/text.c"
adme -9p write /ctl "echo hi"
rebuilt && fail "A4 9p write 触发了 C 库重建"

# --- C. 真启动在「源码变新」时必须重建（A 没把 fail-closed 弄坏）-------------
adme "$tmp/note.txt" || { cat "$tmp/err.log" >&2; fail "C1 启动 rc!=0"; }
rebuilt || fail "C1 清单内 .ta 变新，真启动却没重建"
ran_editor || fail "C1 启动没 exec tavm"

# --- B. 新增无关 .ta 不算过期（真启动也不重建）------------------------------
adme "$tmp/note.txt"
rebuilt && fail "B0 稳态启动不该重建"
printf "image\n" > "$repo/app/main.tabc"   # 让 image 重新成为最新（等同刚重建过）
mkdir -p "$repo/test"
printf 'fn probe() { 1 }\n' > "$repo/test/probe.ta"
printf 'fn probe2() { 1 }\n' > "$repo/test/probe2.ta"
adme "$tmp/note.txt" || { cat "$tmp/err.log" >&2; fail "B1 启动 rc!=0"; }
rebuilt && fail "B1 新增无关 .ta 触发了重建（这正是 agent 探针把你按在 22s 编译上的路径）"
mkdir -p "$repo/test/emptydir"
adme "$tmp/note.txt"
rebuilt && fail "B2 新增空目录触发了重建"

# --- C2. 清单条目消失（删/改名）⇒ 必须重建：fail-closed ---------------------
rm -f "$repo/app/helper.ta"
adme "$tmp/note.txt" >/dev/null 2>&1 || true
rebuilt || fail "C2 删掉清单内 .ta 却没重建（BLOCKER-1 回来了）"

# --- C3. 工具链换树/换种子 ⇒ 必须重建（R8） ---------------------------------
printf "image\n" > "$repo/app/main.tabc"
printf 'fn str() { 2 }\n' > "$tree/lib/str.ta"   # 内容变新（工具链那条 -newer）
adme "$tmp/note.txt"
rebuilt || fail "C3 工具链 stdlib 变新却没重建"
printf "image\n" > "$repo/app/main.tabc"
rm -f "$tree/lib/list.ta"                        # 换树/换种子的等价物：工具链集合变
adme "$tmp/note.txt" >/dev/null 2>&1 || true
rebuilt || fail "C3 工具链集合变了却没重建"

# --- A6/A7. 快速路径**窄**：带 -9p 旗标但那不是 9p 客户端调用 ⇒ 照旧走慢路径判过期 --
printf 'fn list() { 1 }\n' > "$tree/lib/list.ta"  # 还原工具链集合（C3 拿掉了它）
adme "$tmp/note.txt" >/dev/null 2>&1 || true      # 让清单重新对齐工具链集合（一趟重建）
clean_logs
touch "$repo/app/main.ta"
adme -9p "$tmp/note.txt" || { cat "$tmp/err.log" >&2; fail "A6 启动 rc!=0"; }
rebuilt || fail "A6 \`-9p <file>\` 是正常启动（不是 9p 客户端），却没判过期重建"
grep -qF -- "-q app/main.tabc -9p $tmp/note.txt" "$tavmlog" \
    || fail "A6 参数没原样透传给 tavm: $(cat "$tavmlog")"
printf "image\n" > "$repo/app/main.tabc"
touch "$repo/app/main.ta"
adme -- -9p write >/dev/null 2>&1 || true
rebuilt || fail "A7 \`--\` 之后是位置参数（app has_9p_token 同口径），却没判过期重建"
printf "image\n" > "$repo/app/main.tabc"

# --- D. 宿主旁的安装副本缺/旧 ⇒ 判过期重建（(d)；上游 #653） --------------
# 只删安装副本（仓库产物不动）：判定必须命中，且报的 target 仍是仓库产物名
# lib/text.$ext（make -B 重建它时顺手装回去）。
printf "image\n" > "$repo/app/main.tabc"
rm -f "$tree/lib/text.$ext"
adme "$tmp/note.txt" || { cat "$tmp/err.log" >&2; fail "D1 启动 rc!=0"; }
rebuilt || fail "D1 宿主旁的安装副本缺失却没重建（tavm 会直接 cannot load C module）"
grep -qF "lib/text.$ext" "$makelog" \
    || fail "D1 缺安装副本时报的 target 不对: $(cat "$makelog")"
# 内容被换过（不是缺失）同样算过期 —— 判据是逐字节比对，不是 mtime。
printf "image\n" > "$repo/app/main.tabc"
printf 'other dylib\n' > "$tree/lib/text.$ext"
adme "$tmp/note.txt" || { cat "$tmp/err.log" >&2; fail "D2 启动 rc!=0"; }
rebuilt || fail "D2 安装副本内容与仓库产物不同却没重建"
# 装回与仓库产物一致 ⇒ 稳态（B1 语义不会被 (d) 弄坏）。
clean_logs
adme "$tmp/note.txt" || { cat "$tmp/err.log" >&2; fail "D3 启动 rc!=0"; }
rebuilt && fail "D3 内容已一致，稳态不该重建"

# --- A5. 镜像缺失时 client 走可读错误（不静默） -----------------------------
rm -f "$repo/app/main.tabc"
if adme -9p write /ctl "echo hi" 2>/dev/null; then
    fail "A5 镜像缺失时 9p write 竟然成功"
fi
grep -q 'main.tabc missing' "$tmp/err.log" || fail "A5 镜像缺失没有可读错误"

echo "PASS launcher_stale: 控制面永不编译 + 新增不触发 + 删改/换树仍 fail-closed"