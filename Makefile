# adme — 三个构建产物：
#   1. C 模块：src/<mod>.c → lib/<mod>.dylib（macOS）/ lib/<mod>.so（Linux）
#   2. 字节码镜像：仓库树内**任意目录** *.ta + 工具链 → app/main.tabc（G1 覆盖范围）
#   3. 镜像的源码集合清单：.build/main.tabc.src（BLOCKER-1 / G1；只列路径不读内容）
#      ——`.gitignore` 已含 `.build/`
#
# C 模块契约：tinyactor docs/c-module.md（模板 lib/demo.c）；运行期由 tavm
# 从「进程 cwd」懒加载 dlopen lib/<mod>.dylib —— 因此本 Makefile 产出必须
# 位于项目根的 lib/，且 tinyactor 命令要从项目根跑（核实结论见
# .pge/progress.md）。dylib 不含 tinyactor 符号，宿主在 dlopen 时提供
# （macOS -undefined dynamic_lookup / Linux 由 VM 可执行导出）。
#
# 镜像契约（task R2 / design.md §4.6）：scripts/adme 稳态 = 直接
# `tavm -q app/main.tabc`（无编译半程）；产物缺失/过期时它调
# `make -B TINYACTOR=<树根> <目标>` 重建。**过期判定的依赖集合在两端各写
# 一遍**（本文件的 prerequisite + scripts/adme 的 stale_targets()）——判定的
# 权威在 scripts/adme（GNU make 3.81 的 mtime 只到秒，看不见同秒改动，
# 实测见 design §4.6），本文件的重建只负责执行；改一边必须同步另一边。
# 唯一的例外是**集合清单**：它的生成入口只有 scripts/adme --print-image-srcs
# （见下面 $(MANIFEST) 规则），两端用同一个函数 ⇒ 清单与判定不会漂移。
#
# 原子性：产物都先写临时文件再 mv —— 中断/并发不会留下半写产物，也不会让正在
# 跑的 tavm（可能正在 dlopen lib/*.dylib）读到半个文件；清单在镜像 mv **之后**
# 才落盘，所以中途死掉只会让下次启动多重建一次（安全方向），不会反过来。

CC ?= cc
UNAME_S := $(shell uname -s)

# ---------------------------------------------------------------------------
# 工具链钉版本（task TOOLCHAIN-PIN）—— 「默认可复现」的落点
#
# 上游工具链在 adme 这里不是 import 依赖，是**我们要用的工具**：tavm + tinyactor
# CLI + lib/*.dylib 二进制。它漂一下，同一份交付就跑在两套工具链上（2026-11-05
# 实测 5 小时漂 5 次）。上游 #441 的 `tinyactor.lock` 钉的是「要被 import 的 .ta
# 源所在的 git 树」，而 adme 的 tinyactor.deps 两行来源**都是本地目录** ⇒ lock 里
# 没有可锁的行（`tinyactor vendor` 在无 git 树时不产生 lock 文件），而且它也不覆盖
# 「工具链二进制」这一层。所以钉在 adme 这边：
#
#   $HOME/project/tinyactor-pin = 上游主仓库的一个 **git worktree**，detached 在
#   `toolchain.pin` 记的 commit 上，并且**自己 make 过一遍**（源码 ≠ 工具链）。
#   放在 adme 仓库之外 ⇒ `make clean` / `git clean -xdf` 带不走它。
#
# 四个动作（细节见 README「工具链钉版本」与「哪些入口守门、哪些放行」）：
#   make ta-check   查状态：树在不在 / HEAD==pin / 脏不脏 / 消费面哈希对不对 / path 对不对
#                   （**报告为主**：人手查时不该被拦死；要看非零判定用 make ta-gate）
#   make ta-gate    门禁：构建/测试入口（make、make test*）的 prerequisite —— 非 PASS
#                   即非零退出，并给出下一步；TA_LOOSE=1 显式降级（只提示不拦）
#   make ta-pin     升级：一条命令，且**必须**把「升了什么」摆出来（提交清单 +
#                   消费面哈希变化），构建失败就不改钉记录
#   make ta-canary  跟进：拿比 pin 新的上游跑构建 + 6 件核心用例，**不动 pin**
TA_PIN_DIR    ?= $(HOME)/project/tinyactor-pin
TA_PIN_ORIGIN ?= $(HOME)/project/tinyactor
TA_PIN_FILE   ?= toolchain.pin
# 编译宿主（driver）同时持有整个程序的多种 lisp 表示：驻留 ≈ 5 KiB × 闭包源码行数；
# 实测 13.7k 行 → 58 MiB floor、15.9k → 64 MiB floor（默认 64 MiB 已贴天花板），
# 256 MiB ≈ 5 万行余量，只抬高天花板（根治：逐模块/增量编译 tinyactor#511）；不设时工具链行为与重钉前逐字节相同。
export TA_COMPILE_HEAP ?= 268435456
TA_STRICT     ?=
# 门禁降级开关（TCHAIN-FIX-2 / S1）：`make` / `make test*` 默认 **fail-closed**
# —— 工具链不是 PASS 就非零退出。`TA_LOOSE=1` 是**显式**降级：放行，但在 stderr
# 打一行"我知道我在降级"。它不改变判定（判定仍是 make ta-check），只改变"要不要
# 拦下来"。交互启动路径（scripts/adme 的重建）也走 TA_LOOSE=1 —— 用户想改代码
# 却被门禁拦在编辑器门外是荒谬的，见 README「哪些入口守门、哪些放行」。
TA_LOOSE      ?=
# canary 跑哪几件（task 指定的 6 件；tty 组不在 canary 里跑，见 ta-canary 输出）
TA_CANARY_CASES := buffer editor m1_exec m1_pipe m1_sel_ops r3_keys

# tinyactor 只读 checkout。**默认 = 钉住的 pin worktree**（活树降级为 canary 对照）；
# TINYACTOR=... 仍可覆盖（临时对照、或在别的机器上指别处的同名 checkout）。
# 同一个默认值在**三处**：这里（TA_PIN_DIR）、scripts/adme、test/*.sh 的
#   TINYACTOR="${TINYACTOR:-${TA_PIN_DIR:-$HOME/project/tinyactor-pin}/tinyactor}"
# —— 改一处必须同步另两处（TCHAIN-FOLLOW-1：test 侧曾是活树，直跑脚本会绕过 pin）。
# TINYACTOR 语义（R2-FIX / DEFECT-2）——与 scripts/adme 的同名规则**逐字同源**
# （改一边必须同步另一边；两边注释互相点名）：
#   规范形态 = 工具链**树根**（<root>/tavm、<root>/tinyactor、<root>/lib/…）；
#   兼容形态 = CLI 可执行文件路径 <root>/tinyactor（test/run_all.sh、
#              test/term_restore.sh 的既有约定，不能作废）。
#   消解二义只有一条规则：<TINYACTOR>/tavm 存在 ⇒ 它就是树根；否则取
#   dirname 当树根。两种形态都可用；都不是 ⇒ 可读错误（下面的 $(error)），
#   不再掉进 make 的 “No rule to make target '<tree>/tavm'”（复现见 design §4.6）。
TINYACTOR ?= $(TA_PIN_DIR)
ifeq ($(wildcard $(TINYACTOR)/tavm),)
TA_ROOT := $(patsubst %/,%,$(dir $(TINYACTOR)))
else
TA_ROOT := $(TINYACTOR)
endif
# 校验/状态目标盯哪棵树：正常情形 = TA_ROOT。但「pin 还没建」时上面的二义消解会把
# TA_ROOT 推成 dirname(TINYACTOR)（默认 /tmp），报 `@ /tmp [MISSING]` 误导人 ——
# 此时盯 TINYACTOR 本身（= pin worktree 该在的位置）才对。
TA_CHECK_ROOT := $(if $(filter $(TA_PIN_DIR),$(TINYACTOR)),$(TA_PIN_DIR),$(TA_ROOT))

ifeq ($(wildcard $(TA_ROOT)/tavm),)
# 例外：钉版本相关目标与 clean/help **必须**在「pin 还没建起来」时也能跑 —— 否则
# 首次 clone（或 pin 被删）时连 `make ta-pin` 都被这条 $(error) 挡在门外。
# ta-check/ta-status 也要能跑：它们正是用来报 MISSING 的。
TA_NO_TREE_OK := $(filter ta-pin ta-canary ta-check ta-status ta-gate clean help help_check,$(MAKECMDGOALS))
ifeq ($(strip $(TA_NO_TREE_OK)),)
$(error TINYACTOR='$(TINYACTOR)' 不成工具链树根也不是 <root>/tinyactor: '$(TINYACTOR)/tavm' 与 '$(TA_ROOT)/tavm' 都不存在; 默认用的是钉住的 pin worktree '$(TA_PIN_DIR)' —— 没建就 `make ta-pin` 一次（它会 git worktree add + make 出工具链）；临时换工具链: make TINYACTOR=<树根>；跟进上游: make ta-canary)
endif
endif

ifeq ($(UNAME_S),Darwin)
EXT := dylib
SHARED_FLAGS := -undefined dynamic_lookup
else
EXT := so
SHARED_FLAGS :=
endif

# ---------------------------------------------------------------------------
# 工具链钉版本的 shell 库：每个 ta-* recipe 前置 $(TA_LIB) 使用。
# （make 的 `$$` 在这里是 shell 的 `$`；define 内不能写 `#` —— make 会当注释。）
#
# 消费面 = 我们**真正吃进构建的字节**（不是整棵树，所以要快）：
#   tavm + tinyactor CLI + lib/bootstrap.tabc（编译半程种子）
#   + lib/*.ta（stdlib 声明，import 的实体）
#   + lib/*.$(EXT) 的**灰名单外**那些（运行期 dlopen 的 C 模块；sanitizer/coverage
#     变体 *_asan/_tsan/_cov 永不被 plain tavm 加载，排除掉免得白哈希）
# 只要 commit 比对一份哈希不够：worktree 里手改产物照样骗过 commit。
# 实测代价见 README「代价」一节（单次 shasum，不逐文件 fork）。
define TA_LIB
TA_EXT='$(EXT)'; TA_PIN_FILE='$(TA_PIN_FILE)'; \
ta_pin_get() { sed -n "s/^$$1[[:space:]]*//p" "$${2:-$$TA_PIN_FILE}" 2>/dev/null | head -1; }; \
ta_short() { printf '%s' "$$1" | cut -c1-7; }; \
ta_sha() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$$@"; else sha256sum "$$@"; fi; }; \
ta_surface() { ( cd "$$1" 2>/dev/null || exit 1; \
  _f=$$( { printf '%s\n' tavm tinyactor lib/bootstrap.tabc; \
           find lib -maxdepth 1 -name '*.ta' -print; \
           find lib -maxdepth 1 -name "*.$$TA_EXT" ! -name '*_asan.*' ! -name '*_tsan.*' ! -name '*_cov.*' -print; \
         } 2>/dev/null | LC_ALL=C sort -u | while IFS= read -r _p; do [ -f "$$_p" ] && printf '%s\n' "$$_p"; done ); \
  [ -n "$$_f" ] || exit 1; \
  ta_sha $$_f | awk '{ print "file", $$2, $$1 }' ); }; \
ta_delta() { if [ -s "$$1" ]; then \
    awk 'NR==FNR { if ($$1 == "file") h[$$2] = $$3; next } \
      $$1 == "file" { if ($$2 in h) { if (h[$$2] != $$3) print "CHANGED", $$2; delete h[$$2] } else print "NEW", $$2 } \
      END { for (k in h) print "GONE", k }' "$$1" "$$2"; \
  else awk '$$1 == "file" { print "NEW", $$2 }' "$$2"; fi | LC_ALL=C sort -k2; }; \
ta_calc() { \
  _t=$$1; TASTAT=PASS; : > "$$TA_DETAIL"; \
  _pc=$$(ta_pin_get commit); \
  if [ -z "$$_pc" ]; then TASTAT=NOPIN; \
    printf '  %s 里没有 commit 行 —— 先跑 make ta-pin（首次钉）\n' "$$TA_PIN_FILE" >>"$$TA_DETAIL"; return 1; fi; \
  _head=$$(git -C "$$_t" rev-parse HEAD 2>/dev/null); \
  if [ -z "$$_head" ] || [ ! -x "$$_t/tavm" ] || [ ! -x "$$_t/tinyactor" ]; then TASTAT=MISSING; \
    if [ -z "$$_head" ]; then printf '  MISSING 工具链树不存在（不是 git checkout）: %s\n' "$$_t" >>"$$TA_DETAIL"; \
    else printf '  MISSING 树在但没建（缺 tavm 或 tinyactor）: %s\n' "$$_t" >>"$$TA_DETAIL"; fi; \
    printf '         修复: make ta-pin [TA_REF=<sha|branch|tag>]（默认上游 main head）\n' >>"$$TA_DETAIL"; \
    return 1; fi; \
    _pp=$$(ta_pin_get path); \
  _tp=$$( (cd "$$_t" 2>/dev/null && pwd -P) || printf '%s' "$$_t" ); \
  _ppp=$$( [ -n "$$_pp" ] && cd "$$_pp" 2>/dev/null && pwd -P ); \
  if [ -n "$$_pp" ] && [ "$$_ppp" != "$$_tp" ]; then TASTAT=PATH; \
    printf '  PATH 消费的树 %s != pin 记录的 path %s（两侧都做过物理路径规范化）\n' "$$_tp" "$$_pp" >>"$$TA_DETAIL"; \
    printf '         修法: 用记录里那棵树（TA_PIN_DIR=%s，别另传 TINYACTOR）；或 make ta-pin 重钉到当前树；临时对照: TA_LOOSE=1\n' "$$_pp" >>"$$TA_DETAIL"; fi; \
  if [ "$$_head" != "$$_pc" ]; then TASTAT=DRIFT; \
    _n=$$(git -C "$$_t" rev-list --count "$$_pc..$$_head" 2>/dev/null || echo '?'); \
    _m=$$(git -C "$$_t" rev-list --count "$$_head..$$_pc" 2>/dev/null || echo '?'); \
    { printf '  DRIFT 工具链 HEAD %s != pin %s（pin..HEAD %s 条 / HEAD..pin %s 条）\n' \
        "$$(ta_short "$$_head")" "$$(ta_short "$$_pc")" "$$_n" "$$_m"; \
      git -C "$$_t" log --oneline -5 "$$_pc..$$_head" 2>/dev/null | sed 's/^/         + /'; \
      git -C "$$_t" log --oneline -5 "$$_head..$$_pc" 2>/dev/null | sed 's/^/         - /'; } >>"$$TA_DETAIL"; fi; \
    _d=$$(git -C "$$_t" status --porcelain --untracked-files=no 2>/dev/null); \
    _pd=$$(sed -n 's/^dirty yes$$/yes/p; s/^dirty no$$/no/p' "$$TA_PIN_FILE" 2>/dev/null | head -1); \
  if [ -n "$$_d" ]; then \
    _nowd=$$(printf '%s\n' "$$_d" | sed 's/^...//' | LC_ALL=C sort); \
    _pind=$$(sed -n 's/^dirtyfile //p' "$$TA_PIN_FILE" 2>/dev/null | LC_ALL=C sort); \
    if [ "$$_pd" = yes ] && [ "$$_nowd" = "$$_pind" ]; then \
            printf '  NOTE 这条 pin 记录**钉的就是脏字节**（dirty yes，%s 个文件，清单与当前一致）：记录里的消费面哈希 = 当时那些手改字节的哈希，不是上游干净树的哈希。所以“树上有这几个手改”不构成新问题；反过来，一旦还原或重建过，消费面内容**对不上记录是正常的**（上面的 STALE 正是这么来的），不等于又坏了。要一个语义干净的 pin：还原（git -C %s checkout -- .）后 make ta-pin 重钉。\n' \
        "$$(printf '%s\n' "$$_nowd" | wc -l | tr -d ' ')" "$$_t" >>"$$TA_DETAIL"; \
    else \
      [ "$$TASTAT" = PASS ] && TASTAT=DIRTY; \
      { printf '  DIRTY 已跟踪文件有未提交改动（手改会骗过 commit 比对）:\n'; \
        printf '%s\n' "$$_d" | head -10 | sed 's/^/         /'; \
                if [ "$$_pd" = yes ]; then \
          printf '         注: pin 记录说它钉时就是脏的（%s 个文件），但当前清单不同（现在 %s 个）⇒ 钉完之后又被改过\n' \
            "$$(printf '%s\n' "$$_pind" | wc -l | tr -d ' ')" "$$(printf '%s\n' "$$_nowd" | wc -l | tr -d ' ')"; \
        elif [ "$$_pd" = no ]; then \
          printf '         注: pin 记录是**干净树**钉的（dirty no）⇒ 这些手改让"我们吃的字节"不再等于记录\n'; \
        else \
          printf '         注: 这条 pin 记录没有 dirty 行（旧格式，没记来源）⇒ 按脏树处理；make ta-pin 重钉会补上 dirty 行\n'; fi; \
        printf '         修法: 还原（git -C %s checkout -- .）；或 make ta-pin 把当前字节当新记录\n' "$$_t"; } >>"$$TA_DETAIL"; \
    fi; fi; \
  _surf=$$(ta_surface "$$_t"); _now="$$TA_DETAIL.now"; \
  if [ -z "$$_surf" ]; then [ "$$TASTAT" = PASS ] && TASTAT=STALE; \
    printf '  STALE 算不出消费面哈希（%s 里没有可哈希的产物）\n' "$$_t" >>"$$TA_DETAIL"; \
  else \
    printf '%s\n' "$$_surf" > "$$_now"; _dl=$$(ta_delta "$$TA_PIN_FILE" "$$_now"); \
    if [ -n "$$_dl" ]; then [ "$$TASTAT" = PASS ] && TASTAT=STALE; \
      { printf '  STALE 消费面内容与 pin 记录不符（%s 个文件）:\n' "$$(printf '%s\n' "$$_dl" | wc -l | tr -d ' ')"; \
        printf '%s\n' "$$_dl" | head -10 | sed 's/^/         /'; } >>"$$TA_DETAIL"; fi; \
  fi; \
  _po=$$(ta_pin_get origin); \
  if [ -n "$$_po" ] && [ -e "$$_po/.git" ]; then \
    _oh=$$(git -C "$$_po" rev-parse HEAD 2>/dev/null); \
    if [ -n "$$_oh" ] && [ "$$_oh" != "$$_pc" ]; then \
      _oa=$$(git -C "$$_po" rev-list --count "$$_pc..$$_oh" 2>/dev/null || echo 0); \
      if [ "$$_oa" != 0 ]; then printf '  NOTE 上游 origin 已到 %s（领先 pin %s 条）—— 跟进: make ta-canary；要跟上去: make ta-pin\n' \
        "$$(ta_short "$$_oh")" "$$_oa" >>"$$TA_DETAIL"; fi; \
    fi; \
  fi; \
  [ "$$TASTAT" = PASS ]; }; \
ta_report() { TA_DETAIL=$$(mktemp "$${TMPDIR:-/tmp}/adme-tastat.XXXXXX") || TA_DETAIL=/dev/null; \
  ta_calc "$$1"; _rc=$$?; cat "$$TA_DETAIL" 2>/dev/null; \
  printf 'toolchain: %s @ %s [%s]\n' "$$(ta_short "$$(ta_pin_get commit)")" "$$1" "$$TASTAT"; \
  rm -f "$$TA_DETAIL" "$$TA_DETAIL.now"; [ "$$_rc" = 0 ]; }; \
ta_status_line() { TA_DETAIL=$$(mktemp "$${TMPDIR:-/tmp}/adme-tastat.XXXXXX") || TA_DETAIL=/dev/null; \
  ta_calc "$$1"; _rc=$$?; \
  printf 'toolchain: %s @ %s [%s]\n' "$$(ta_short "$$(ta_pin_get commit)")" "$$1" "$$TASTAT"; \
  rm -f "$$TA_DETAIL" "$$TA_DETAIL.now"; [ "$$_rc" = 0 ]; }; \
ta_gate() { TA_DETAIL=$$(mktemp "$${TMPDIR:-/tmp}/adme-tastat.XXXXXX") || TA_DETAIL=/dev/null; \
  ta_calc "$$1"; _rc=$$?; \
  printf 'toolchain: %s @ %s [%s]\n' "$$(ta_short "$$(ta_pin_get commit)")" "$$1" "$$TASTAT"; \
  [ "$$_rc" = 0 ] || cat "$$TA_DETAIL" 2>/dev/null; \
  rm -f "$$TA_DETAIL" "$$TA_DETAIL.now"; \
  if [ "$$_rc" = 0 ]; then return 0; fi; \
  if [ -n '$(TA_LOOSE)' ]; then \
    printf 'make: WARNING TA_LOOSE=1 —— 工具链 [%s] 不是 PASS；我明确知道我在降级（这次的绿不构成可复现性证据）\n' "$$TASTAT" >&2; \
    return 0; fi; \
  { printf 'make: ERROR 工具链 [%s] 不是 PASS —— 拒绝继续（默认 fail-closed）\n' "$$TASTAT"; \
    printf 'make:   看细节: make ta-check\n'; \
    case "$$TASTAT" in \
      MISSING|NOPIN) printf 'make:   修法: make ta-pin [TA_REF=<sha|branch|tag>]（建 pin worktree + 建工具链 + 写记录）\n' ;; \
      PATH) printf 'make:   修法: 用记录里那棵树（TA_PIN_DIR=%s，别另传 TINYACTOR）；或 make ta-pin 重钉到当前树\n' "$$(ta_pin_get path)" ;; \
      *) printf 'make:   修法: 手改就还原（git -C %s checkout -- .）；要换版本就 make ta-pin 重钉\n' "$$1" ;; \
    esac; \
    printf 'make:   确认要带病跑一次: TA_LOOSE=1 make <同一个目标>\n'; } >&2; \
  return 1; }; \

endef


# tree-sitter 0.25 dev files: brew on macOS, distro package on Linux
# (apt install libtree-sitter-dev). Override with TS_PREFIX=<prefix> make.
ifeq ($(UNAME_S),Darwin)
TS_PREFIX ?= /opt/homebrew/opt/tree-sitter@0.25
else
# Distro packages install under /usr; a user-local prefix works without sudo.
TS_PREFIX ?= $(if $(wildcard /usr/include/tree_sitter/api.h),/usr,$(HOME)/.local)
endif
TS_INCLUDE := $(TS_PREFIX)/include
# Linux multiarch puts the static lib under lib/<triplet>/; brew uses lib/.
TS_STATIC := $(firstword $(wildcard $(TS_PREFIX)/lib/libtree-sitter.a $(TS_PREFIX)/lib/*/libtree-sitter.a) $(TS_PREFIX)/lib/libtree-sitter.a)

CFLAGS := -Wall -Wextra -std=c99 -O2 -I$(TA_ROOT) -I$(TS_INCLUDE)
# -std=c99 hides POSIX declarations on glibc; upstream tinyactor defines the
# same macro for non-Darwin builds.
ifneq ($(UNAME_S),Darwin)
CFLAGS += -D_DEFAULT_SOURCE
endif

MODS := text term unixsock ts outq
DYLIBS := $(MODS:%=lib/%.$(EXT))
IMAGE := app/main.tabc
# 镜像的「源码集合清单」（R2-FIX / BLOCKER-1）：mtime 只能看出“变新”，看不出
# “少了一个文件”—— `rm app/buffer.ta` 后所有 `-newer` 都不命中，launcher 就
# 会静默跑旧镜像。这份清单把“集合”变成可核对产物：生成入口与启动核对
# （scripts/adme 的 image_srcs）是**同一个函数**，所以不会两头漂移。
MANIFEST := .build/main.tabc.src
SRCS_DUMP := TINYACTOR='$(TA_ROOT)' ./scripts/adme --print-image-srcs

# 镜像输入 1/2：本仓 TA 源 —— **仓库树内任意目录**的 *.ta（递归）**+ 目录条目**。
# 与 scripts/adme 的 image_srcs() **同集合**（同一 find；新增/删除/改名/新目录都进清单）。
# G1：编译器真正的输入是从 identity 根出发的 import 图，落点可在仓根任意目录，
# 只扫 app/ + lib/ 会漏判（`tools/probe.ta` 静默跑旧镜像）；目录条目进集合 ⇒
# 新增目录本身也触发。排除 .git/ .pge/（`-path` 是**根相对**路径，只剪根这两处；理由见
# design §4.6「覆盖范围」）；`.build/` **不**排除（R2-FIX3：其下清单/tmp 产物都不是 .ta
# ⇒ 扫根 .build/ 的 .ta 不会自我触发；排除它会让放进 .build/ 的可导入源静默跑旧镜像）。
# 末尾 sed 把路径里的空格转义成 `\ `：否则 make 会把含空格的文件名拆成两个
# prerequisite 而报 `No rule to make target 'app/r2'`（R2-小项 c）；image_srcs 侧
# 按行输出，天然不怕空格。
TA_SRCS := $(shell find . \( -path ./.git -o -path ./.pge \) -prune -o \( -name '*.ta' -o -type d \) -print 2>/dev/null | sed 's/ /\\ /g')
# import 单根契约的落点（tinyactor docs/modules.md）：`import
# "<树名>:<树内路径>"` 只解析到 `<根>/vendor/<树名>/<路径>.ta`，根 = 入口文件
# 向上第一个含 vendor/ 的祖先，候选恒 1 —— 没有裸名糖、没有按导入方目录搜索。
# 于是 `vendor/` 整棵是**生成物**（不入库），内容由 `tinyactor.deps` 决定：
#   github.com/tiancaiamao/adme   .                        # 自指
#   tinyactor                     .build/tinyactor-view     # 工具链（派生树）
#
# 工具链那棵为什么走 `.build/` 下的**派生树**、而不是直接指 $(TA_ROOT)：本仓 C
# 模块声明（`external fn text.* / term.* / unixsock.*`）必须落在**工具链树名之下**才可用——
# 编译器 `unit_prefix` 只对 SELF_IDENTITY 的 lib/ 免 mangle，别的树名会让引用被
# 改写成 `text~<hash>.new`，与声明里 verbatim 的 `text.new` 永远对不上 ⇒ typecheck
# E0004（实测；根因见 tinyactor issue #433）。派生树 = 工具链 `lib/*.ta` **全量**
# 链过来（str 的传递依赖 dict / strconv / … 不必本仓维护，工具链新增模块自动可
# 用）+ 本仓 lib/{text,term,unixsock}.ta 覆盖同名。它随 $(TA_ROOT) 变，所以落在 .build/。
#
# 树名只能有一个：`tinyactor:lib/str` 与 `github.com/tiancaiamao/tinyactor:lib/str`
# 指向同一份源码时是两个身份（前缀不同），混用会立刻炸出一堆 E0004 —— 所以全仓
# 一律写 `tinyactor:…`。
TOOLCHAIN_VIEW := .build/tinyactor-view
TOOLCHAIN_VIEW_LIBS := $(TA_ROOT)/lib/*.ta $(CURDIR)/lib/text.ta $(CURDIR)/lib/term.ta $(CURDIR)/lib/unixsock.ta $(CURDIR)/lib/ts.ta $(CURDIR)/lib/outq.ta
# 镜像输入 2/2：工具链（tavm / CLI / 编译半程种子）+ 发行版 stdlib 声明
# （$tree/lib **递归** *.ta，剪 *.dSYM 调试包体 —— 与 image_srcs 同集合）
TOOLCHAIN := $(TA_ROOT)/tavm $(TA_ROOT)/tinyactor $(TA_ROOT)/lib/bootstrap.tabc $(shell find $(TA_ROOT)/lib \( -name '*.dSYM' -o -name .git \) -prune -o -name '*.ta' -print 2>/dev/null | sed 's/ /\\ /g')

.PHONY: all clean vendor ta-status ta-gate
# ta-gate = 构建/测试入口的门禁（fail-closed；TA_LOOSE=1 显式降级）。它打印与
# ta-status 同一行状态（所以 `make` 的输出形状不变），非 PASS 时多打细节 + 下一步。
#
# **必须挂成 order-only**（`目标: 依赖 | ta-gate`）：
#   · 普通 prerequisite 不行 —— ta-gate 是 .PHONY，phony 依赖会让目标「永远过期」
#     ⇒ 镜像每次重编（R2 抓的正是这个）；
#   · order-only 既不参与「是否过期」的判定（不加剧重编），又**先于**目标执行
#     ⇒ 非 PASS 时 make 在真正动手前就停。
# 挂的位置见下面三处产物规则（$(DYLIBS) / $(IMAGE) / vendor）：直接点名产物目标
# （`make lib/text.dylib`、`make app/main.tabc`、`make vendor`）也绕不过门禁。
all: ta-gate $(DYLIBS) $(IMAGE)


# vendor/ = 派生树 + `tinyactor vendor`（后者按 tinyactor.deps 建链接，已指对的
# 不重链：稳态零写）。不动 mtime 是硬要求——镜像过期判定把 `vendor/**` 的目录
# 条目当输入（TA_SRCS 与 scripts/adme 的 image_srcs 是同一个 find），无条件重链会
# 让目录 mtime 每次 make 都变 ⇒ 稳态每次启动都重编镜像（R2 的 pty 就绪握手正是抓
# 这个的）。
#
# 顺序：$(IMAGE) 用它（import 解析读 vendor/），故挂成 order-only prerequisite
# ——phony 目标当普通 prerequisite 会让镜像每次重编。`test-deps` 也依赖它：
# 单跑 `make test` 的人没跑过 `make`，镜像由 scripts/adme 冷启动重建。
#
# 派生树也是「每次跑、只改真变了的」：**不给它挂 prerequisite**。挂上就坏——声明
# 文件比目录新 ⇒ 规则每次都「重做」，目录 mtime 一跳，镜像跟着每次重编（R2 抓的
# 正是这个）。这里和下面 `tinyactor vendor` 一样：先摊派生树（来源目录得存在），
# 再让工具自己建链接。工具链删掉的模块由末尾那趟顺手清掉。
vendor: | ta-gate
	@mkdir -p $(TOOLCHAIN_VIEW)/lib
	@set -e; for f in $(TOOLCHAIN_VIEW_LIBS); do \
		dst="$(TOOLCHAIN_VIEW)/lib/$$(basename $$f)"; \
		[ "$$(readlink "$$dst")" = "$$f" ] || ln -sfn "$$f" "$$dst"; \
	done
	@for l in $(TOOLCHAIN_VIEW)/lib/*.ta; do [ -e "$$l" ] || rm -f "$$l"; done
	@$(TA_ROOT)/tinyactor vendor

# 库输入：源文件 + 两个头；另加 src/ 与工具链树根两个**目录**——目录 mtime 反映
# 「目录项增/删/改名」（`src/foo.c` 加进来、`src/text.c` 被改名/删掉），与
# scripts/adme 里 `-path src -o -path "$tree"` 的两个起点同口径（同一份判定，
# 两端依赖集合逐项一致：见 design §4.6 的依赖集合表）。
TS_EXTRA :=
TS_PRECHECK = :
lib/ts.$(EXT): TS_EXTRA := $(TS_STATIC)
lib/ts.$(EXT): TS_PRECHECK = [ -f "$(TS_STATIC)" ] && [ -f "$(TS_INCLUDE)/tree_sitter/api.h" ] || { echo "make: ERROR tree-sitter 0.25 dev files missing under $(TS_PREFIX); macOS: brew install tree-sitter@0.25; Linux: apt install libtree-sitter-dev" >&2; exit 1; }

lib/%.$(EXT): src/%.c $(TA_ROOT)/ta.h $(TA_ROOT)/ta_inline.h src $(TA_ROOT) | ta-gate
	@echo "  CC    $@"
	@$(TS_PRECHECK)
	@tmp=lib/$*.tmp.$$$$.$(EXT); \
	if $(CC) $(CFLAGS) -fPIC -shared $(SHARED_FLAGS) -o "$$tmp" $< $(TS_EXTRA); then \
		mv -f "$$tmp" $@; \
	else \
		rm -f "$$tmp"; exit 1; \
	fi

# 镜像 = 编译半程（tinyactor build = tavm 驱动种子跑 tokenize/parse/
# typecheck/compile），同样先写临时文件再 mv；清单在镜像就位**之后**
# 用同一个 image_srcs 重算并原子替换（顺序刻意：中途死掉只会多重建一次）。
$(IMAGE): $(TA_SRCS) $(TOOLCHAIN) | ta-gate vendor
	@echo "  BUILD $@"
	@tmp=app/main.tmp.$$$$.tabc; \
	if $(TA_ROOT)/tinyactor build app/main.ta "$$tmp"; then \
		mv -f "$$tmp" $(IMAGE); \
	else \
		rm -f "$$tmp"; \
		echo "make: bytecode image build failed; $(IMAGE) left untouched" >&2; \
		exit 1; \
	fi
	@echo "  SRCS  $(MANIFEST)"
	@mkdir -p $(dir $(MANIFEST)); \
	tmp=$(MANIFEST).tmp.$$$$; \
	if $(SRCS_DUMP) > "$$tmp"; then \
		mv -f "$$tmp" $(MANIFEST); \
	else \
		rm -f "$$tmp"; echo "make: cannot write $(MANIFEST)" >&2; exit 1; \
	fi

# 只删构建产物（含镜像与清单），不碰 lib/*.ta 声明文件、不碰源码/符号链接
clean:
	rm -f lib/*.dylib lib/*.so $(IMAGE) $(MANIFEST)

# ---------------------------------------------------------------------------
# 测试入口（task B3）：`make test` / `make test_<组>`
#
# 调用方**不需要知道任何环境变量**：这些目标自己保证
#   ① 工具链可用 —— toolchain-check 真的编译+运行一小段 TA（~30ms）；失败即
#      响亮报错并给出可照抄的命令，而不是让整轮测试以一堆看不懂的 FAIL 结束。
#   ② 产物就绪 —— lib/*.$(EXT)（make 管的 dylib）。**故意不依赖 $(IMAGE)**：
#      镜像的过期判定权威在 scripts/adme（GNU make 3.81 的 mtime 只到秒，看不全），
#      测试脚本/启动器会自己重建；这正是 pty 就绪握手要覆盖的冷启动场景。
#   ③ TINYACTOR 规范成 **CLI 路径形态** 传给 runner（test/run_all.sh 的既有约定）。
#
# 分组是**互斥划分**（每个用例恰好跑一次，见 test/run_all.sh 头注释）。
# 已知红基线 = test/known_red.txt（4 条，均在 B3 范围外）⇒ `make test` 报告
# "known red N / new red M"，**新红即非 0**；用例一律照跑，不 skip、不放宽。
TA_CLI := $(TA_ROOT)/tinyactor
RUN_ALL := sh test/run_all.sh
TEST_ENV := TINYACTOR='$(TA_CLI)'
TEST_GROUPS := ta golden tty contrib replay bench

.PHONY: toolchain-check test-deps test_ta test_golden test_tty test_contrib test_replay test_bench help help_check

# 工具链自检：只检查文件存在不够（clone 到一半、tavm 起不来、架构不对都会让
# 测试以一堆无关 FAIL 结束）。canary 与真实用法同路：build 一段 TA + tavm -q 跑它。
toolchain-check:
	@tmp=$$(mktemp -d "$${TMPDIR:-/tmp}/adme-canary.XXXXXX") || exit 1; \
	printf 'fn main() { print("canary") }\n' > "$$tmp/canary.ta"; \
	got=$$($(TA_CLI) build "$$tmp/canary.ta" "$$tmp/canary.tabc" >/dev/null 2>&1 \
		&& $(TA_ROOT)/tavm -q "$$tmp/canary.tabc" 2>/dev/null); \
	rm -rf "$$tmp"; \
	if [ "$$got" != canary ]; then \
		echo "make: ERROR 工具链不可用（TINYACTOR=$(TINYACTOR)）" >&2; \
		echo "make:   canary 没跑通: $(TA_CLI) build <x.ta> && $(TA_ROOT)/tavm -q <x.tabc>（输出 '$$got'）" >&2; \
		echo "make:   换个工具链重试，例如: TINYACTOR=/tmp/ta-head/tinyactor make test" >&2; \
		exit 1; \
	fi

test-deps: ta-gate toolchain-check $(DYLIBS) vendor


# 全套：一个 runner 进程跑完所有分组。
#
# ⚠️ `test` 这个名字**同时是仓内目录名**（TA_SRCS 把目录条目当 prerequisite，G1
# 覆盖范围），而 make 会把 prerequisite `./test` 归一成目标名 `test`；scripts/adme
# 的冷启动重建是 `make -B app/main.tabc` ⇒ make 会顺势“重建”这个 prerequisite，
# 把**整个套件在 pty 里跑一遍**，就绪握手 30s 超时（实测：tty_frame.sh rc=124）。
# 两道闸把它压成 no-op：
#   ① 依赖只在 `test` 本身是 goal 时才挂 —— `test-deps` 里的 canary 是 phony，
#      挂上就会连带把 `test` 判成过期（即使是普通 `make`，不是只有 `-B`）；
#   ② 配方同理只在 `test` 是 goal 时才干活（`:` 是 shell 的 no-op）。
# 这也是 `test` 故意**不**写进 .PHONY 的原因（phony 会让上面两条失效：
# `make -B`/普通 `make` 都会把 `./test` 当“永远过期”的 prerequisite 去重跑）。
# `test_*` 组名不与仓内任何路径同名，不需要这层保护。
IS_TEST_GOAL := $(filter test,$(MAKECMDGOALS))

test: $(if $(IS_TEST_GOAL),test-deps)
	@$(if $(IS_TEST_GOAL),echo "  TEST  all groups ($(TEST_GROUPS)) — TINYACTOR=$(TA_CLI)",:)
	@$(if $(IS_TEST_GOAL),$(TEST_ENV) $(RUN_ALL),:)

# 单组：$(@:test_%=%) 把目标名折成组名（变量名 `@` 的替换引用）
test_ta test_golden test_tty test_contrib test_replay test_bench: test-deps
	@echo "  TEST  group $(@:test_%=%) — TINYACTOR=$(TA_CLI)"
	@$(TEST_ENV) $(RUN_ALL) $(@:test_%=%)

# M1 专属目标（task T5b）：一条命令跑完 M1 竖切 = M1 的 7 个 .ta + 7 条真 pty
# 脚本（含 tty_m1_e2e.sh）+ 2 条 M1 replay fixture。m1 是 run_all.sh 的
# META 组（不进 `make test` 的全量互斥划分，单独选中才跑）；组内有 16 案的
# 登记闸（case 数漂移即红 = test/run_all.sh 的 M1_EXPECTED）。pty 脚本外层
# 硬超时 TTY_HARD_TMO（默240s）。
test_m1: test-deps
	@echo "  TEST  group m1 (M1 vertical slice: 7 ta + 7 tty + 2 replay) — TINYACTOR=$(TA_CLI)"
	@$(TEST_ENV) $(RUN_ALL) m1

help:
	@echo "adme — make 目标（默认目标 = all：构建产物）"
	@echo "  make              构建 $(DYLIBS) + $(IMAGE)（顺带幂等重链 vendor/ 下的工具链树）"
	@echo "  make vendor       只重链 vendor/ 下的工具链树（import 单根契约的落点）"
	@echo "  make test         全套测试 = $(TEST_GROUPS)（无需环境变量；TINYACTOR=... 可覆盖）"
	@echo "  make test_ta      单元测试：test/*_test.ta"
	@echo "  make test_m1      M1 竖切一条命令：7 个 m1 .ta + 7 条真 pty（含 e2e）+ 2 条 m1 replay"
	@echo "  make test_golden  Screen 结构 golden：test/screen_test.ta vs test/golden/*.txt"
	@echo "  make test_tty     真 pty 脚本（就绪握手，无固定 sleep）"
	@echo "  make test_contrib contrib 脚本（fake CLI/ai/pbcopy shim）"
	@echo "  make test_replay  回放 fixture：test/replay/*.jsonl（plain）"
	@echo "  make test_bench   性能入口：bench-1mb --bench + test/bench_10mb.sh"
	@echo "  make help         本清单"
	@echo "  make help_check   自检：上面列出的 test_* 与真实目标集一致"
	@echo "  make ta-check     工具链状态（报告为主）：MISSING/DRIFT/DIRTY/STALE/PATH/PASS"
	@echo "  make ta-gate      构建/测试入口的门禁：非 PASS 即非零（TA_LOOSE=1 显式降级放行）"
	@echo "  make ta-pin       升级工具链：make ta-pin [TA_REF=<sha|branch|tag>]（缺省上游 main head）"
	@echo "  make ta-canary    跟进上游不动 pin：make ta-canary [TA_CANARY=<树>]，跑构建 + $(TA_CANARY_CASES)"
	@echo "  make clean        删构建产物（含镜像与清单）"


# 清单与真实目标的机器核对：真实集 = 本文件里所有 `test` / `test_<组>` 目标。
# 列多/列少都会 FAIL，所以 help 不会随时间漂移成假文档。
help_check:
	@listed=$$($(MAKE) -s --no-print-directory help | awk '$$1 == "make" && $$2 ~ /^test/ {print $$2}' | sort -u | tr '\n' ' '); \
				real=$$(grep -E '^test(_[a-z0-9]+)?[ :]' Makefile | sed 's/:.*//' | tr ' ' '\n' | grep -E '^test(_[a-z0-9]+)?$$' | sort -u | tr '\n' ' '); \
	if [ "$$listed" != "$$real" ]; then \
		echo "help_check: FAIL — make help 列出的 test_* 与真实目标不一致" >&2; \
		echo "  listed: $$listed" >&2; \
		echo "  real:   $$real" >&2; \
		exit 1; \
	fi; \
	echo "help_check: OK — 清单与真实 test_* 目标一致: $$real"

# ---------------------------------------------------------------------------
# 工具链钉版本（task TOOLCHAIN-PIN）的四个目标：ta-status / ta-check / ta-pin /
# ta-canary。钉记录 = $(TA_PIN_FILE)（git 跟踪，单一真相），工具链 = 上游主仓库
# 里 detach 在那个 commit 上的 worktree（默认 $(TA_PIN_DIR)）。
#
# 为什么不用上游 #441 的 tinyactor.lock：lock 一行一棵**要被 import 的 git 树**，
# 而 adme 的 tinyactor.deps 两行来源都是本地目录（`.` 和 `.build/tinyactor-view`）
# ⇒ 没有 git 树可锁（实测 `make vendor` 不产 lock 文件），而且我们要钉的是**工具链
# 二进制**（tavm + CLI + lib/*.dylib），lock 只覆盖 .ta 源。详见 README。

# 一行工具链状态。**报告为主**（人手查状态不该被它拦死）；门禁在 ta-gate。
ta-status:
	@$(TA_LIB) ta_status_line '$(TA_CHECK_ROOT)' || { \
		if [ -n '$(TA_STRICT)' ]; then \
			echo "make: ERROR TA_STRICT=1 且工具链不是 PASS（见 make ta-check）" >&2; exit 1; \
		fi; exit 0; }

# 构建/测试入口的门禁：非 PASS ⇒ 非零退出（TA_LOOSE=1 显式降级、只提示不拦）。
ta-gate:
	@$(TA_LIB) ta_gate '$(TA_CHECK_ROOT)'

# 查状态（报告为主，永不自己拦死）：树在不在 / HEAD==pin / 脏不脏 / 消费面哈希 / path。
# 报 MISSING / DRIFT / DIRTY / STALE / PATH / PASS（首个最严重的当状态，其余并列列出）。
ta-check:
	@$(TA_LIB) ta_report '$(TA_CHECK_ROOT)' || { \
		if [ -n '$(TA_STRICT)' ]; then exit 1; fi; \
		echo "make: 非 PASS 但 ta-check 是报告目标 —— 你看到这行不代表构建/测试会放行（门禁: make ta-gate；要它非零: TA_STRICT=1）"; exit 0; }

# 升级 = 一次有意识的动作：checkout 到 TA_REF（缺省上游 main head）→ 建工具链 →
# 摆出「升了什么」（提交清单 + 消费面哈希变化）→ 写钉记录 → make vendor → 重建 adme。
# 构建失败就**不改**钉记录；worktree 脏就拒绝（TA_ALLOW_DIRTY=1 才放行）。
ta-pin:
	@{ \
	$(TA_LIB) \
	ref='$(TA_REF)'; [ -n "$$ref" ] || ref=main; \
	up='$(TA_PIN_ORIGIN)'; dir='$(TA_PIN_DIR)'; pin='$(TA_PIN_FILE)'; \
	[ -d "$$up" ] || { echo "ta-pin: 上游主仓库不存在: $${up}（TA_PIN_ORIGIN 可覆盖）" >&2; exit 1; }; \
	target=$$(git -C "$$up" rev-parse --verify --quiet "$$ref^{commit}") || { \
		echo "ta-pin: 解析不出 TA_REF='$$ref'（要 sha / 分支 / tag）" >&2; exit 1; }; \
	old=$$(ta_pin_get commit); pre=$$(git -C "$$dir" rev-parse HEAD 2>/dev/null); \
	created=0; dirtylist=''; \
	echo "ta-pin: 目标 $$(ta_short "$$target")（TA_REF=$${ref}）  现 pin = $${old:-<无，首次钉>}"; \
	dirphys=$$( (cd "$$dir" 2>/dev/null && pwd -P) || printf '%s' "$$dir" ); \
	wt_ours() { git -C "$$up" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | while IFS= read -r w; do \
		[ "$$( (cd "$$w" 2>/dev/null && pwd -P) || printf '%s' "$$w" )" = "$$1" ] && { echo yes; break; }; done; }; \
	if [ "$$(wt_ours "$$dirphys")" = yes ]; then \
		_d=$$(git -C "$$dir" status --porcelain --untracked-files=no 2>/dev/null); \
		if [ -n "$$_d" ]; then \
			if [ -z '$(TA_ALLOW_DIRTY)' ]; then \
				echo "ta-pin: 拒绝钉 —— pin worktree 有未提交改动（记录里的哈希会变成这些手改的字节）:" >&2; \
				printf '%s\n' "$$_d" | head -10 | sed 's/^/  /' >&2; \
				echo "ta-pin:   先处理: git -C $$dir checkout -- . && git -C $$dir clean -fd" >&2; \
				echo "ta-pin:   或 TA_ALLOW_DIRTY=1 明确承担（= 把**这些手改后的字节**钉进记录，并在记录里留 dirty yes；它不会还原你的手改）" >&2; \
				exit 1; \
			fi; \
			echo "ta-pin: WARNING TA_ALLOW_DIRTY=1 —— 它**不会**还原下面这些手改（改动仍在），而是把**手改后的字节**钉进记录，" >&2; \
			echo "ta-pin:   并在 $(TA_PIN_FILE) 里写 dirty yes + dirtyfile 清单（那棵树此后靠清单比对，不是干净的）:" >&2; \
			printf '%s\n' "$$_d" | head -10 | sed 's/^/  /' >&2; \
			dirtylist=$$(printf '%s\n' "$$_d" | sed 's/^...//'); \
		fi; \
		git -C "$$dir" checkout --detach "$$target" >/dev/null 2>&1 || { echo "ta-pin: checkout --detach 失败" >&2; exit 1; }; \
	else \
		if [ -e "$$dir" ]; then \
			echo "ta-pin: 路径已存在但不是 '$$up' 的 worktree: $${dir}（比较时两侧都做了物理路径规范化；先移走，或用 TA_PIN_DIR=<别处>）" >&2; exit 1; fi; \
		echo "ta-pin: 建 worktree $${dir}（detached $$(ta_short "$$target")）"; \
		git -C "$$up" worktree add --detach "$$dir" "$$target" >/dev/null || { echo "ta-pin: git worktree add 失败" >&2; exit 1; }; \
		created=1; \
	fi; \
	log=$$(mktemp "$${TMPDIR:-/tmp}/adme-ta-pin.XXXXXX") || exit 1; \
	if [ "$$pre" = "$$target" ] && [ -x "$$dir/tavm" ] && [ -x "$$dir/tinyactor" ]; then \
		echo "ta-pin: 工具链已经是 $$(ta_short "$$target") 且建好了 —— 不重编（tavm 是 .PHONY，重链会换上新的 LC_UUID，白白把已钉的哈希弄成 STALE）"; \
	else \
		if ! make -C "$$dir" -j4 >"$$log" 2>&1; then \
			tail -20 "$$log" >&2; rm -f "$$log"; \
			echo "ta-pin: 工具链构建失败 —— 钉记录未改（仍是 $${old:-<无>}）" >&2; \
			if [ "$$created" = 1 ]; then \
				echo "ta-pin: 半成品 worktree 留在 $${dir}（保留是为了按上面的日志排查）" >&2; \
				echo "ta-pin:   清掉它: git -C $$up worktree remove --force $$dir" >&2; fi; \
			exit 1; fi; \
	fi; \
	rm -f "$$log"; \
	if ! make -C "$$dir" vendor >/dev/null 2>&1; then \
		echo "ta-pin: toolchain vendor generation failed (driver.ta needs <tree>/vendor); pin record unchanged" >&2; exit 1; fi; \
	if [ ! -x "$$dir/tavm" ] || [ ! -x "$$dir/tinyactor" ]; then \
		echo "ta-pin: 构建后缺 tavm 或 tinyactor —— 钉记录未改" >&2; exit 1; fi; \
	if [ -n "$$old" ] && [ "$$old" != "$$target" ]; then \
		n=$$(git -C "$$dir" rev-list --count "$$old..$$target" 2>/dev/null || echo '?'); \
		echo "ta-pin: $$(ta_short "$$old") → $$(ta_short "$$target")，期间的提交（$$old..$${target}，$$n 条）:"; \
		git -C "$$dir" log --oneline "$$old..$$target" 2>/dev/null | head -40 | sed 's/^/  /'; \
		if [ "$$n" != '?' ] && [ "$$n" -gt 40 ]; then echo "  ...（只列前 40 条）"; fi; \
	fi; \
	newsurf=$$(ta_surface "$$dir") || { echo "ta-pin: 算不出消费面哈希 —— 钉记录未改" >&2; exit 1; }; \
	tmp=$$(mktemp "$$pin.XXXXXX") || exit 1; \
	{ \
		echo "# $(TA_PIN_FILE) — adme 消费的 tinyactor 工具链的单一真相（git 跟踪；生成者 = make ta-pin）。"; \
		echo "#"; \
		echo "# 工具链不是 import 依赖，是我们用的工具: tavm + tinyactor CLI + lib/*.ta + lib/*.dylib。"; \
		echo "# 它来自一棵 detach 在下面 commit 上的 git worktree（path 那行；默认 \$$HOME/project/tinyactor-pin），"; \
		echo "# 并且那棵树自己 make 过（源码 ≠ 工具链）。"; \
		echo "#"; \
		echo "# commit 只说明源码树在哪；file 行才说明我们吃进去的字节是什么 ——"; \
		echo "# worktree 里手改源码/产物能骗过 commit 比对，骗不过这里的 sha256。"; \
		echo "#"; \
		echo "# 校验: make ta-check（报告）；门禁: make ta-gate（非 PASS 即非零，TA_LOOSE=1 显式降级）"; \
		echo "# 升级: make ta-pin [TA_REF=<sha|branch|tag>]     跟进: make ta-canary"; \
		echo "# 手改这个文件 = 制造假证据: ta-check 会报 STALE/DRIFT，别改。"; \
		printf 'pin 1\n'; \
		printf 'commit %s\n' "$$target"; \
		printf 'ref %s\n' "$$ref"; \
		printf 'path %s\n' "$$dirphys"; \
		printf 'origin %s\n' "$$up"; \
		printf 'pinned %s\n' "$$(date -u +%Y-%m-%dT%H:%M:%SZ)"; \
		if [ -n "$$dirtylist" ]; then \
			printf 'dirty yes\n'; \
			printf '%s\n' "$$dirtylist" | while IFS= read -r _f; do [ -n "$$_f" ] && printf 'dirtyfile %s\n' "$$_f"; done; \
		else \
			printf 'dirty no\n'; \
		fi; \
		printf 'surface %s\n' "$$(printf '%s\n' "$$newsurf" | wc -l | tr -d ' ')"; \
		printf '%s\n' "$$newsurf"; \
	} > "$$tmp"; \
	echo "ta-pin: 消费面变化了的文件（旧 pin → 新）:"; \
	if [ -f "$$pin" ]; then chg=$$(ta_delta "$$pin" "$$tmp"); else chg=$$(ta_delta /dev/null "$$tmp"); fi; \
	if [ -n "$$chg" ]; then printf '%s\n' "$$chg" | head -20 | sed 's/^/  /'; \
	else echo "  （无：字节与旧 pin 记录逐一致）"; fi; \
		mv -f "$$tmp" "$$pin" || { rm -f "$$tmp"; echo "ta-pin: 写 $$pin 失败" >&2; exit 1; }; \
	chmod 644 "$$pin"; \
	echo "ta-pin: 写入 $${pin}（commit $$(ta_short "$$target")）"; \
	echo "ta-pin: make vendor + 重建 adme（clean 重编: 旧产物是老工具链编的，增量判据只到秒，别赌）"; \
	echo "ta-pin: 下面三次子 make 显式 TA_LOOSE= —— 即使你用的是 TA_LOOSE=1 make ta-pin，钉完的重建仍 fail-closed（门禁语义不受调用者污染）"; \
	$(MAKE) TA_LOOSE= vendor >/dev/null || { echo "ta-pin: make vendor 失败（pin 已写，去查）" >&2; exit 1; }; \
	$(MAKE) TA_LOOSE= clean >/dev/null || exit 1; \
	$(MAKE) TA_LOOSE= || { echo "ta-pin: pin 已更新但 adme 重建失败（去查，别当没事）" >&2; exit 1; }; \
	echo "ta-pin: 完成 —— $(TA_PIN_FILE) 记 $$(ta_short "$$target")；复核: make ta-check"; \
	}

# 跟进上游而不动 pin：拿「比 pin 更新」的上游跑 adme 构建 + 6 件核心用例，
# 结论一行给人决定要不要 ta-pin。**不碰** pin 记录与 pin worktree。
# 对照树缺产物时在隔离副本（git worktree 到 $TMPDIR）里现建 —— 主树一个字节都不写；
# adme 的构建产物也只落在临时副本里，不污染本仓。
ta-canary:
	@{ \
	$(TA_LIB) \
	canary='$(TA_CANARY)'; [ -n "$$canary" ] || canary='$(TA_PIN_ORIGIN)'; \
	[ -d "$$canary" ] || { echo "ta-canary: 对照树不存在: $${canary}（TA_CANARY=... 可指定）" >&2; exit 1; }; \
	[ "$$canary" = '$(TA_PIN_DIR)' ] && { echo "ta-canary: 对照树不能是 pin worktree 本身（那测不出新东西）" >&2; exit 1; }; \
	csha=$$(git -C "$$canary" rev-parse HEAD 2>/dev/null) || { echo "ta-canary: $$canary 不是 git checkout" >&2; exit 1; }; \
	psha=$$(ta_pin_get commit); \
	cdirty=$$(git -C "$$canary" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d ' '); \
	echo "ta-canary: 对照工具链 $$(ta_short "$$csha") @ $${canary}（pin = $${psha:-<无>}）$$([ "$$cdirty" != 0 ] && echo "；注意该树有 $$cdirty 个已跟踪文件脏")"; \
	work=$$(mktemp -d "$${TMPDIR:-/tmp}/adme-ta-canary.XXXXXX") || exit 1; \
	ct=''; iso=0; \
	cleanup() { \
		cleanup_tools; \
		rm -rf "$$work"; }; \
	cleanup_tools() { \
		if [ "$$iso" = 1 ] && [ -n "$$ct" ]; then \
			git -C "$$canary" worktree remove --force "$$ct" >/dev/null 2>&1 || rm -rf "$$ct"; \
			git -C "$$canary" worktree prune >/dev/null 2>&1; fi; }; \
	if [ -x "$$canary/tavm" ] && [ -x "$$canary/tinyactor" ]; then \
		ct=$$canary; echo "ta-canary: 用该树现成产物（整程只读它）"; \
	else \
		iso=1; ct="$$work/ta-canary-$$(ta_short "$$csha")"; \
		echo "ta-canary: 该树没有构建产物 ⇒ 隔离副本里现建工具链，落点 $${ct}（主树 $$canary 一个字节都不写）"; \
		git -C "$$canary" worktree add --detach "$$ct" "$$csha" >/dev/null 2>&1 || { \
			echo "ta-canary: git worktree add 失败" >&2; cleanup; exit 1; }; \
		if ! make -C "$$ct" -j4 >"$$work/ta-build.log" 2>&1; then \
			tail -20 "$$work/ta-build.log" >&2; \
			echo "canary $$csha vs pin $${psha:-<无>}：构建红（该 commit 自己都建不出工具链）" >&2; \
			cleanup; exit 1; fi; \
	fi; \
	mkdir -p "$$work/adme" || { cleanup; exit 1; }; \
	tar -cf - --exclude=./.git --exclude=./.build --exclude=./vendor --exclude=./.pge \
		--exclude='./lib/*.dylib' --exclude='./lib/*.so' --exclude='./app/*.tabc' . \
		| tar -xf - -C "$$work/adme" || { echo "ta-canary: 复制 adme 工作树失败" >&2; cleanup; exit 1; }; \
	echo "ta-canary: adme 副本 = $$work/adme（adme 的构建产物只落这里，本仓不被污染）"; \
	if ! ( cd "$$work/adme" && make TINYACTOR="$$ct" TA_LOOSE=1 TA_STRICT= ) >"$$work/adme-build.log" 2>&1; then \
		tail -25 "$$work/adme-build.log" >&2; \
		echo "canary $$csha vs pin $${psha:-<无>}：构建红（adme 构建不过）"; \
		cleanup; exit 1; fi; \
	red=0; names=''; \
	for c in $(TA_CANARY_CASES); do \
		if ( cd "$$work/adme" && TINYACTOR="$$ct/tinyactor" "$$ct/tinyactor" run "test/$${c}_test.ta" ) >"$$work/$$c.log" 2>&1 \
		   && grep -q '^PASS$$' "$$work/$$c.log"; then \
			echo "  PASS  $$c"; \
		else \
			echo "  FAIL  $${c}（日志 $$work/$$c.log）"; \
			red=$$((red + 1)); names="$$names $$c"; \
		fi; \
	done; \
	echo "ta-canary: 跑的是 6 件 TA 用例（$(TA_CANARY_CASES)）；tty 组（真 pty）不在 canary 里跑"; \
	if [ "$$red" -eq 0 ]; then \
		echo "canary $$csha vs pin $${psha:-<无>}：PASS"; rc=0; \
	else \
		echo "canary $$csha vs pin $${psha:-<无>}：$$red 件红（$$(printf '%s' "$$names" | sed 's/^ //')）"; rc=1; \
		echo "ta-canary: 红 ⇒ 证据留着（不删）: $${work}"; \
		echo "ta-canary:   adme 副本 $${work}/adme；每件的日志 $${work}/<case>.log；末尾 15 行:"; \
		for c in $$names; do \
			echo "  --- $${c}.log"; \
			tail -15 "$$work/$${c}.log" 2>/dev/null | sed 's/^/      /'; \
		done; \
	fi; \
	if [ "$$rc" = 0 ]; then cleanup; else cleanup_tools; fi; \
	exit $$rc; \
	}

.PHONY: ta-check ta-pin ta-canary
