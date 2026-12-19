# adme — 三个构建产物（外加一个**安装**步骤，见下）：
#   1. C 模块：src/<mod>.c → lib/<mod>.dylib（macOS）/ lib/<mod>.so（Linux）
#   2. 字节码镜像：仓库树内**任意目录** *.ta + 工具链 → app/main.tabc（G1 覆盖范围）
#   3. 镜像的源码集合清单：.build/main.tabc.src（BLOCKER-1 / G1；只列路径不读内容）
#      ——`.gitignore` 已含 `.build/`
#
# C 模块契约：tinyactor docs/c-module.md §6.2（模板 lib/demo.c）；运行期由 tavm
# 懒加载 dlopen **宿主可执行文件旁边**的 lib/<mod>.dylib（`host_module_path`，
# 唯一查找位置——**不是** cwd 相对，上游 #653 删掉了 cwd 优先查找，理由是同名
# 旧 ABI dylib 不该劫持 vendored VM）。所以仓库里的 lib/<mod>.dylib 只是**产物**，
# 运行期要的是装进 $(TA_ROOT)/lib/ 的那一份 ⇒ 本 Makefile 每个库建完就**原子
# 安装**到宿主旁（$(INSTALLED_LIBS) 规则 + 库 recipe 尾部，同一段 shell 片段
# `INSTALL_LIB`：内容相同则不动、先写同目录临时名再 mv）。dylib 不含 tinyactor
# 符号，宿主在 dlopen 时提供（macOS -undefined dynamic_lookup / Linux 由 VM 导出）。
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
# 工具链钉版本 —— 上游标准钉法（2026-12 迁移，替代旧的 toolchain.pin + pin worktree）
#
# 三层各钉各的，真相只有一份（tinyactor.deps）：
#   1. **import 的 .ta 源**：tinyactor.deps 的 tinyactor 行写 `git+<url>` +
#      40 位全 sha ⇒ `tinyactor vendor`（= make vendor）浅取锁定那一个 commit，
#      并把解析结果写进 tinyactor.lock（lock = 生成物但**入 git**——它是门禁比对的
#      基准）。vendor/tinyactor 里的 lib/*.ta 就是 import 解析与 C 模块编译的
#      头文件来源（-I vendor/tinyactor）：源码与二进制永远同 sha。
#   2. **工具链二进制**（tavm + tinyactor CLI + lib/*.dylib + lib/bootstrap.tabc）：
#      上游 `tinyactor/scripts/install.sh <ref>` 装成版本私有安装根
#        $HOME/tools/ta-<sha7>    （多版本并存 = 多个安装根，互不覆盖）
#      也可 `make toolchain`：从 vendored 树现建并装进默认安装根（无网/离线一致）。
#   3. **门禁**：ta-gate 比对 `$(TINYACTOR)/tinyactor --version` 是否含 lock 的
#      sha 前缀；不一致 = DRIFT ⇒ fail-closed（TA_LOOSE=1 显式降级放行）。
#
# 动作：
#   make ta-status  一行状态：安装根版本 vs lock sha（报告为主，不拦）
#   make ta-gate    构建/测试入口的门禁（make、make test* 的 prerequisite）
#   make toolchain  从 vendored 树建工具链并装入默认安装根；bootstrap 只需
#                   **任意一版**已装的 tinyactor CLI（只用来生成 vendor/），
#                   版本可以不是 lock 那版
#   升级工具链 = 改 tinyactor.deps 的 sha → make vendor → install.sh 装新根 → make
#
# 编译宿主（driver）同时持有整个程序的多种 lisp 表示：驻留 ≈ 5 KiB × 闭包源码行数；
# 实测 13.7k 行 → 58 MiB floor、15.9k → 64 MiB floor（默认 64 MiB 已贴天花板），
# 256 MiB ≈ 5 万行余量，只抬高天花板（根治：逐模块/增量编译 tinyactor#511）；不设时工具链行为与重钉前逐字节相同。
export TA_COMPILE_HEAP ?= 268435456
# 门禁降级开关（TCHAIN-FIX-2 / S1）：`make` / `make test*` 默认 **fail-closed**
# —— 工具链不是 PASS 就非零退出。`TA_LOOSE=1` 是**显式**降级：放行，但在 stderr
# 打一行"我知道我在降级"。它不改变判定（判定仍是 lock sha 比对），只改变"要不要
# 拦下来"。交互启动路径（scripts/adme 的重建）也走 TA_LOOSE=1 —— 用户想改代码
# 却被门禁拦在编辑器门外是荒谬的，见 README「哪些入口守门、哪些放行」。
TA_LOOSE      ?=

# lock 解析：tinyactor.lock 一行一棵 git 树：`<树名>\t<url>\t<请求 sha>\t<解析 sha>`。
# 我们只关心 tinyactor 行；请求 sha 与解析 sha 在全 sha 写法下恒等。
TA_LOCK_SHA := $(shell awk -F'\t' '$$1 == "tinyactor" {print $$4; exit}' tinyactor.lock 2>/dev/null)

# 工具链安装根。**默认 = lock sha 对应的安装根**；TINYACTOR=... 仍可覆盖
# （临时对照别的版本、或在别的机器上指别处的同名安装根）。
# 同一个默认值在**三处**：这里、scripts/adme、test/*.sh 的
#   TINYACTOR="${TINYACTOR:-$HOME/tools/ta-<lock sha7>}"
# —— 改一处必须同步另两处（沿用 TCHAIN-FOLLOW-1 的三处同源纪律）。
# TINYACTOR 语义（R2-FIX / DEFECT-2）——与 scripts/adme 的同名规则**逐字同源**
# （改一边必须同步另一边；两边注释互相点名）：
#   规范形态 = 工具链**树根**（<root>/tavm、<root>/tinyactor、<root>/lib/…）；
#   兼容形态 = CLI 可执行文件路径 <root>/tinyactor（test/run_all.sh、
#              test/term_restore.sh 的既有约定，不能作废）。
#   消解二义：<TINYACTOR>/tavm 存在 ⇒ 树根；<TINYACTOR> 本身是文件 ⇒ 取
#   dirname 当树根；否则（安装根还没建）就当树根。两种形态都可用。旧规则
#   「tavm 不存在一律 dirname」会把**还没建的 lock 默认根**误判成 CLI 路径
#   （ta-f8b56a4 → $HOME/tools），make / make toolchain 因此都找错地方。
TINYACTOR ?= $(HOME)/tools/ta-$(word 1,$(shell echo $(TA_LOCK_SHA) | cut -c1-7))
ifeq ($(wildcard $(TINYACTOR)/tavm),)
ifeq ($(shell test -f '$(TINYACTOR)' && echo yes),yes)
TA_ROOT := $(patsubst %/,%,$(dir $(TINYACTOR)))
else
TA_ROOT := $(TINYACTOR)
endif
else
TA_ROOT := $(TINYACTOR)
endif

# bootstrap CLI：`toolchain` 跑 `tinyactor vendor` 需要一个 CLI，但它**不必是
# lock 那版**——只用来把 deps 变成 vendor/；adme 的编译/运行仍由装好的 lock 版
# 负责。旧写法只认 $(TA_ROOT)/tinyactor，于是「装了 HEAD 的 CLI，lock 在另一个
# sha7 根」时 make 与 make toolchain 互相堵死（实测：ta-19d8609 vs ta-f8b56a4）。
# 按优先级自动发现：TA_BOOTSTRAP 显式 > lock 根 > TINYACTOR 兼容形态(CLI 路径)>
# ~/project/tinyactor/tinyactor（上游 checkout）> PATH > ~/tools/ta-*/tinyactor。
# TA_BOOTSTRAP 可传树根或 CLI 路径；自动发现找不到时用它显式指。
TA_BOOTSTRAP ?=
ifneq ($(strip $(TA_BOOTSTRAP)),)
ifeq ($(wildcard $(TA_BOOTSTRAP)/tinyactor),)
TA_BOOTSTRAP_REQ := $(TA_BOOTSTRAP)
else
TA_BOOTSTRAP_REQ := $(TA_BOOTSTRAP)/tinyactor
endif
else
TA_BOOTSTRAP_REQ :=
endif
TA_BOOTSTRAP_CLI := $(shell \
	for c in '$(TA_BOOTSTRAP_REQ)' '$(TA_ROOT)/tinyactor' '$(TINYACTOR)' \
		 '$(HOME)/project/tinyactor/tinyactor' \
		 '$(shell command -v tinyactor 2>/dev/null)' \
		 $(foreach d,$(sort $(wildcard $(HOME)/tools/ta-*/tinyactor)),'$(d)'); do \
		if [ -n "$$c" ] && [ -x "$$c" ] && \
		   "$$c" --version 2>/dev/null | grep -q '^tavm '; then \
			printf '%s\n' "$$c"; break; \
		fi; \
	done)


ifeq ($(wildcard $(TA_ROOT)/tavm),)
# 例外：lock/vendor 相关目标与 clean/help **必须**在「安装根还没建」时也能跑，
# 否则首次 clone 时连 bootstrap 都被这条 $(error) 挡在门外。
TA_NO_TREE_OK := $(filter vendor toolchain ta-status ta-gate clean help help_check,$(MAKECMDGOALS))
ifeq ($(strip $(TA_NO_TREE_OK)),)
ifeq ($(strip $(TA_BOOTSTRAP_CLI)),)
$(error TINYACTOR='$(TINYACTOR)' 既不是含 tavm 的工具链树根，也不是可用的 <root>/tinyactor CLI（解析出的树根 '$(TA_ROOT)' 里没有 tavm）。本机也没找到任何可用的 tinyactor CLI —— 先 `git clone https://github.com/tiancaiamao/tinyactor.git ~/project/tinyactor && ~/project/tinyactor/scripts/install.sh $(TA_LOCK_SHA)`；若 CLI 在别处: make toolchain TA_BOOTSTRAP=<CLI|树根>；临时换工具链: make TINYACTOR=<树根|root/tinyactor>)
else
$(error TINYACTOR='$(TINYACTOR)' 既不是含 tavm 的工具链树根，也不是可用的 <root>/tinyactor CLI（解析出的树根 '$(TA_ROOT)' 里没有 tavm）。发现可用 bootstrap CLI '$(TA_BOOTSTRAP_CLI)' —— 直接 `make toolchain` 即可（它只拿这版生成 vendor/ 再把 lock $(TA_LOCK_SHA) 装进 $(TA_ROOT)）；临时换工具链: make TINYACTOR=<树根|root/tinyactor>)
endif
endif
endif

ifeq ($(UNAME_S),Darwin)
EXT := dylib
SHARED_FLAGS := -undefined dynamic_lookup
else
EXT := so
SHARED_FLAGS :=
endif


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

CFLAGS := -Wall -Wextra -std=c99 -O2 -Ivendor/tinyactor -I$(TS_INCLUDE)
# -std=c99 hides POSIX declarations on glibc; upstream tinyactor defines the
# same macro for non-Darwin builds.
ifneq ($(UNAME_S),Darwin)
CFLAGS += -D_DEFAULT_SOURCE
endif

MODS := text term unixsock ts outq
DYLIBS := $(MODS:%=lib/%.$(EXT))
# 宿主旁的**安装副本**（上游 #653：运行期只找 tavm 旁边的 lib/<mod>.<ext>，
# 仓库 lib/ 只是产物）。scripts/adme 的 stale_targets 用**逐字节比对**判这一份
# 是否要重装（同源纪律：判断在 launcher、执行在这里）。
INSTALLED_LIBS := $(MODS:%=$(TA_ROOT)/lib/%.$(EXT))
IMAGE := app/main.tabc
# 镜像的「源码集合清单」（R2-FIX / BLOCKER-1）：mtime 只能看出“变新”，看不出
# “少了一个文件”—— `rm app/buffer.ta` 后所有 `-newer` 都不命中，launcher 就
# 会静默跑旧镜像。这份清单把“集合”变成可核对产物：生成入口与启动核对
# （scripts/adme 的 image_srcs）是**同一个函数**，所以不会两头漂移。
# 注：`image_srcs` = repo_srcs + toolchain_srcs（同一函数内两个 find）；清单仍是
# 两者相加。launcher 的**判定**只看清单（不再要求新增入清单），见 design §4.6 HOT-3。
MANIFEST := .build/main.tabc.src
SRCS_DUMP := TINYACTOR='$(TA_ROOT)' ./scripts/adme --print-image-srcs

# 镜像输入 1/2：本仓 TA 源 —— **仓库树内任意目录**的 *.ta（递归）**+ 目录条目**。
# 与 scripts/adme 的 repo_srcs() **同集合**（同一 find；新增/删除/改名/新目录都进清单）。
# 注：这是 make 的 prerequisite（比 launcher 判定更保守 —— 新增也会让 `make` 重建），
# 判定权威在 scripts/adme（design §4.6 HOT-3）。
# G1：编译器真正的输入是从 identity 根出发的 import 图，落点可在仓根任意目录，
# 只扫 app/ + lib/ 会漏判（`tools/probe.ta` 静默跑旧镜像）；目录条目进集合 ⇒
# 新增目录本身也触发。排除 .git/ .pge/（`-path` 是**根相对**路径，只剪根这两处；理由见
# design §4.6「覆盖范围」）；`.build/` **不**排除（R2-FIX3：其下清单/tmp 产物都不是 .ta
# ⇒ 扫根 .build/ 的 .ta 不会自我触发；排除它会让放进 .build/ 的可导入源静默跑旧镜像）。
#   例外：退役树 .build/tinyactor-view（悬空 symlink 视图，见下方注释）必须剪。
# 末尾 sed 把路径里的空格转义成 `\ `：否则 make 会把含空格的文件名拆成两个
# prerequisite 而报 `No rule to make target 'app/r2'`（R2-小项 c）；image_srcs 侧
# 按行输出，天然不怕空格。
TA_SRCS := $(shell find . \( -path ./.git -o -path ./.pge -o -path ./.build/tinyactor-view \) -prune -o \( -name '*.ta' -o -type d \) -print 2>/dev/null | sed 's/ /\\ /g')
# import 单根契约的落点（tinyactor docs/modules.md）：`import
# "<树名>:<树内路径>"` 只解析到 `<根>/vendor/<树名>/<路径>.ta`，根 = 入口文件
# 向上第一个含 vendor/ 的祖先，候选恒 1 —— 没有裸名糖、没有按导入方目录搜索。
# 于是 `vendor/` 整棵是**生成物**（不入库），内容由 `tinyactor.deps` 决定：
#   adme           .                     # 自指（本仓 C 模块声明落在自树名下）
#   tinyactor      git+<url>  <40-hex>   # 工具链（vendor 浅取锁定，写 tinyactor.lock）
#
# 旧派生树（.build/tinyactor-view）已退役：它存在的唯一理由是上游 #433（非
# SELF_IDENTITY 树名的 lib/ 声明被 mangle）——#433 修复后 deps 直接写自树名
# `adme .`，本仓 lib/{text,term,unixsock,ts,outq}.ta 的声明 import 写
# `adme:lib/*`；工具链的 stdlib（str/list/…）仍在 tinyactor 树名下，由
# vendored 浅取树提供。#433 是真 bug 还是错修：上游已在 PR #439 修复。
# 旧 checkout 上残留的 tinyactor-view 树**必须剪出 TA_SRCS**（ta-srcs-stale-view）：
# 它是 12/3 时代的 symlink 视图，指向已删除的 tinyactor-pin ⇒ 悬空 symlink 被
# find 按**文件名**匹配（-name 不探测可迂性）⇒ 成为 $(IMAGE) 的前置，make 眼里
# 文件不存在且无规则可造 ⇒ `make -B` 硬错 `No rule to make target`，启动即死
# （2026-07 主 checkout 实录）。该树不在镜像 import 图里（恒非输入），剪掉后
# 与 scripts/adme 的 image_srcs 同步（同源纪律）。
#
# C 模块编译头文件（ta.h / ta_inline.h）来自 vendor/tinyactor：lock 钉住的源码
# 树，与运行期 tavm（ta-gate 保证同 sha 的安装根）永远同版本。
TA_HDRS := vendor/tinyactor/ta.h vendor/tinyactor/ta_inline.h
# 镜像输入 2/2：工具链（tavm / CLI / 编译半程种子）+ 发行版 stdlib 声明
# （$tree/lib **递归** *.ta，剪 *.dSYM 调试包体 —— 与 image_srcs 同集合）
TOOLCHAIN := $(TA_ROOT)/tavm $(TA_ROOT)/tinyactor $(TA_ROOT)/lib/bootstrap.tabc $(shell find $(TA_ROOT)/lib \( -name '*.dSYM' -o -name .git \) -prune -o -name '*.ta' -print 2>/dev/null | sed 's/ /\\ /g')

.PHONY: all clean vendor toolchain ta-status ta-gate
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
#
# vendor 挂 `all` 的**普通** prerequisite（不只是各 dylib 的 order-only）：
# fresh clone 上 vendor/ 不存在时，dylib 模式规则的可用性预检会因普通前置
# vendor/tinyactor/ta.h「不存在且无规则可造」把整条 lib/%.dylib 判死
# （No rule to make target）—— order-only 不参与该预检；先跑 vendor 把
# vendor/ 落到磁盘，之后对 dylib 做隐式规则搜索时头文件已存在。串行 make
# 按 prereq 顺序执行 ⇒ vendor 先完成；`make test`（test-deps）本来就是
# vendor 在 $(DYLIBS) 之前的顺序。vendor 稳态零写（见下），前置化不引入重编。
all: ta-gate vendor $(DYLIBS) $(INSTALLED_LIBS) $(IMAGE)


# vendor/ = `tinyactor vendor`（按 tinyactor.deps 建链接/浅取，已指对且 sha 一致
# 的不重做：稳态零写）。不动 mtime 是硬要求——镜像过期判定把 `vendor/**` 的目录
# 条目当输入（TA_SRCS 与 scripts/adme 的 image_srcs 是同一个 find），无条件重链会
# 让目录 mtime 每次 make 都变 ⇒ 稳态每次启动都重编镜像（R2 的 pty 就绪握手正是抓
# 这个的）。挂 tinyactor.deps 为 prerequisite：改 deps（升 sha）⇒ vendor 重跑。
#
# 顺序：$(IMAGE) 用它（import 解析读 vendor/），故挂成 order-only prerequisite
# ——phony 目标当普通 prerequisite 会让镜像每次重编。`test-deps` 也依赖它：
# 单跑 `make test` 的人没跑过 `make`，镜像由 scripts/adme 冷启动重建。
vendor: tinyactor.deps | ta-gate
	@$(TA_ROOT)/tinyactor vendor

# 库输入：源文件 + 两个头；另加 src/ 与工具链树根两个**目录**——目录 mtime 反映
# 「目录项增/删/改名」（`src/foo.c` 加进来、`src/text.c` 被改名/删掉），与
# scripts/adme 里 `-path src -o -path "$tree"` 的两个起点同口径（同一份判定，
# 两端依赖集合逐项一致：见 design §4.6 的依赖集合表）。
TS_EXTRA :=
TS_PRECHECK = :
lib/ts.$(EXT): TS_EXTRA := $(TS_STATIC)
lib/ts.$(EXT): TS_PRECHECK = [ -f "$(TS_STATIC)" ] && [ -f "$(TS_INCLUDE)/tree_sitter/api.h" ] || { echo "make: ERROR tree-sitter 0.25 dev files missing under $(TS_PREFIX); macOS: brew install tree-sitter@0.25; Linux: apt install libtree-sitter-dev" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 装到宿主旁（上游 #653 之后运行期的**唯一**查找位置：`host_module_path` =
# <tavm 所在目录>/lib/<mod>.<ext>，docs/c-module.md §6.2；没有 cwd 查找、没有
# TA_*_PATH 搜索路径）。契约：
#   · 内容相同 ⇒ 一个字节都不动（不抖 mtime、不惊动正在跑的 tavm/判定）；
#   · 必须换 ⇒ 先写**同目录**临时名再 mv（同文件系统 rename 原子替换；tavm 随时
#     可能正在 dlopen 这个文件，读到的要么旧的完整文件要么新的完整文件）；
#   · 写不进去 = 可读错误 + 非零退出（不静默跳过：那只会退化成运行期的
#     "cannot load C module"）；报的路径就是 tavm 真去找的那个。
# 两个调用点，同一段片段（单点定义）：下面库 recipe 的尾巴（重建 ⇒ 顺手装）、
# 和 $(INSTALLED_LIBS) 真实文件目标（仓库产物没变、但宿主旁缺/旧 ⇒ 只补装，
# 不重编 C）。`make clean` **不**删宿主旁那一份：$(TA_ROOT) 是**多 checkout 共用**
# 的安装根（按 lock sha 命名），在 A 仓 clean 掉它会把正在跑的 B 仓打断。
define INSTALL_LIB
	@src='lib/$(1).$(EXT)'; dst='$(TA_ROOT)/lib/$(1).$(EXT)'; \
	if [ ! -d '$(TA_ROOT)/lib' ]; then \
		mkdir -p '$(TA_ROOT)/lib' || { echo "make: ERROR 装不了 $(1): 建不出 $(TA_ROOT)/lib（TA_ROOT 来自 TINYACTOR=$(TINYACTOR)）" >&2; exit 1; }; \
	fi; \
	if [ -f "$$dst" ] && cmp -s "$$src" "$$dst"; then : ; \
	else \
		echo "  INSTALL $$dst"; \
		itmp='$(TA_ROOT)/lib/.$(1).tmp.'$$$$'.$(EXT)'; \
		if cp "$$src" "$$itmp" && mv -f "$$itmp" "$$dst"; then :; \
		else rm -f "$$itmp"; echo "make: ERROR 装不了 $$dst（$(TA_ROOT)/lib 不可写？修法: 换一个可写安装根 make toolchain，或 TINYACTOR=<可写树根>）" >&2; exit 1; fi; \
	fi
endef

# 仓库产物没变、但宿主旁那一份缺了/被换了 ⇒ 只补这一步（真实文件目标，不是
# phony：`rm $(TA_ROOT)/lib/text.dylib` 之后 `make` 自己看得出来并装回去，且
# **不重编 C**）。静态模式规则：目标在 $(TA_ROOT) 下、源在仓里。
$(INSTALLED_LIBS): $(TA_ROOT)/lib/%.$(EXT): lib/%.$(EXT) | ta-gate
	$(call INSTALL_LIB,$*)

lib/%.$(EXT): src/%.c $(TA_HDRS) src | ta-gate vendor
	@echo "  CC    $@"
	@$(TS_PRECHECK)
	@tmp=lib/$*.tmp.$$$$.$(EXT); \
	if $(CC) $(CFLAGS) -fPIC -shared $(SHARED_FLAGS) -o "$$tmp" $< $(TS_EXTRA); then \
		mv -f "$$tmp" $@; \
	else \
		rm -f "$$tmp"; exit 1; \
	fi
	$(call INSTALL_LIB,$*)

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

# 只删构建产物（含镜像与清单），不碰 lib/*.ta 声明文件、不碰源码/符号链接。
# **不删** $(TA_ROOT)/lib/ 里的安装副本：那是多 checkout 共用的安装根（按 lock
# sha 命名），在 A 仓 clean 掉它会把正在跑的 B 仓打断；仓库产物一没，launcher
# 的 pre-flight（scripts/adme）会立刻给可读错误，不会静默跑旧库。
clean:
	rm -f lib/*.dylib lib/*.so $(IMAGE) $(MANIFEST)
	# 退役树善后（ta-srcs-stale-view）：旧 checkout 上的悬空 symlink 视图，纯垃圾
	rm -rf .build/tinyactor-view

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

test-deps: ta-gate toolchain-check $(DYLIBS) $(INSTALLED_LIBS) vendor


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
	@$(if $(IS_TEST_GOAL),echo "  TEST  all groups ($(TEST_GROUPS))$(if $(SHARD), [shard $(SHARD)]) — TINYACTOR=$(TA_CLI)",:)
	@$(if $(IS_TEST_GOAL),$(TEST_ENV) $(RUN_ALL) $(SHARD),:)

# 单组：$(@:test_%=%) 把目标名折成组名（变量名 `@` 的替换引用）
test_ta test_golden test_tty test_contrib test_replay test_bench: test-deps
	@echo "  TEST  group $(@:test_%=%) — TINYACTOR=$(TA_CLI)"
	@$(TEST_ENV) $(RUN_ALL) $(@:test_%=%)

# TA 程序覆盖率（一条命令）：**不属于** `make test`（不在 TEST_GROUPS 里，也不
# 挂在 test-deps 上）——它现编插桩镜像（`tinyactor build --cov`）、跑完整套件、
# 再还原明文镜像，输出只在 coverage/ta/（已 .gitignore）。细节见 scripts/covta/run.sh
# 头注释：COV_TA_GROUPS 换分组，COV_TA_MIN=<n> 卡 app/ 函数覆盖率下限（默认不卡），
# 结果 coverage/ta/report.txt + coverage/ta/misses.txt。
.PHONY: coverage-ta
coverage-ta:
	@sh scripts/covta/run.sh

# M1 专属目标（task T5b）：一条命令跑完 M1 竖切 = M1 的 7 个 .ta + 7 条真 pty
# 脚本（含 tty_m1_e2e.sh）+ 2 条 M1 replay fixture。m1 是 run_all.sh 的
# META 组（不进 `make test` 的全量互斥划分，单独选中才跑）；组内有 16 案的
# 登记闸（case 数漂移即红 = test/run_all.sh 的 M1_EXPECTED）。pty 脚本外层
# 硬超时 TTY_HARD_TMO（默240s）。
# 本地并行全套（**不属于** `make test` 的替代语义，只是同一批分组切片的并发
# 跑法）：CI 靠矩阵拆 job 并行，本地没矩阵 —— 这条命令把 `make test` 的
# TEST_GROUPS 全量划分成 ta@1/6..6/6 + tty@1/4..4/4 + golden contrib replay bench
# 并发跑（各片合起来 = 全量），耗时从串行一轮降到最慢一片。
# 日志 .build/test-par/<tag>.log；TEST_PAR_GROUPS 可覆盖；细节见 scripts/test_par.sh。
.PHONY: test_par
test_par: test-deps
	@echo "  TEST  parallel (ta@1/6..6/6 tty@1/4..4/4 golden contrib replay bench) — TINYACTOR=$(TA_CLI)"
	@$(TEST_ENV) sh scripts/test_par.sh

test_m1: test-deps
	@echo "  TEST  group m1 (M1 vertical slice: 7 ta + 7 tty + 2 replay) — TINYACTOR=$(TA_CLI)"
	@$(TEST_ENV) $(RUN_ALL) m1

help:
	@echo "adme — make 目标（默认目标 = all：构建产物）"
	@echo "  make              构建 $(DYLIBS) + $(IMAGE)（顺带幂等重链 vendor/ 下的工具链树）"
	@echo "  make vendor       只重链 vendor/ 下的工具链树（import 单根契约的落点）"
	@echo "  make test         全套测试 = $(TEST_GROUPS)（无需环境变量；TINYACTOR=... 可覆盖）"
	@echo "  make test_ta      单元测试：test/*_test.ta"
	@echo "  make test_par     本地并行全套（同 test 的分组切片并发；TEST_PAR_GROUPS= 可调）"
	@echo "  make test_m1      M1 竖切一条命令：7 个 m1 .ta + 7 条真 pty（含 e2e）+ 2 条 m1 replay"
	@echo "  make test_golden  Screen 结构 golden：test/screen_test.ta vs test/golden/*.txt"
	@echo "  make test_tty     真 pty 脚本（就绪握手，无固定 sleep）"
	@echo "  make test_contrib contrib 脚本（fake CLI/ai/pbcopy shim）"
	@echo "  make test_replay  回放 fixture：test/replay/*.jsonl（plain）"
	@echo "  make test_bench   性能入口：bench-1mb --bench + test/bench_10mb.sh"
	@echo "  make coverage-ta  TA 程序覆盖率（**不属于** make test；COV_TA_GROUPS= / COV_TA_MIN= 可调）"
	@echo "  make help         本清单"
	@echo "  make help_check   自检：上面列出的 test_* 与真实目标集一致"
	@echo "  make ta-status    工具链状态一行（报告为主）：MISSING/DRIFT/PASS"
	@echo "  make ta-gate      构建/测试入口的门禁：非 PASS 即非零（TA_LOOSE=1 显式降级放行）"
	@echo "  make toolchain    从 vendored 树现建工具链并装入默认安装根（首次 bootstrap）"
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
# ---------------------------------------------------------------------------
# 工具链门禁：ta-status / ta-gate / toolchain（上游标准钉法，2026-12 迁移）
#
# 判定只有一条：$(TA_ROOT)/tinyactor --version 的输出必须含 lock 的 sha 前缀
# （TA_SHA7）。安装根目录名 ta-<sha7> 与 stamp 同源，目录名是给人和脚本的线索，
# --version 才是判定依据（上游 #591 修过 stamp 过期导致的错标，别信目录名）。
# MISSING（没装）与 DRIFT（装的不是 lock 那版）都算非 PASS。

TA_SHA7 := $(word 1,$(shell echo $(TA_LOCK_SHA) | cut -c1-7))

# 一行工具链状态。**报告为主**（人手查状态不该被它拦死）；门禁在 ta-gate。
ta-status:
	@got=$$($(TA_ROOT)/tinyactor --version 2>/dev/null | head -1); \
	if [ -z "$$got" ]; then \
		echo "ta-status: @ $(TINYACTOR) [MISSING] —— 建：make toolchain（或上游 install.sh $(TA_LOCK_SHA)）"; \
	elif printf '%s\n' "$$got" | grep -q '$(TA_SHA7)'; then \
		echo "ta-status: @ $(TINYACTOR) [PASS] $${got}（lock $(TA_SHA7)）"; \
	else \
		echo "ta-status: @ $(TINYACTOR) [DRIFT] $$got ≠ lock $(TA_SHA7)"; \
	fi

# 构建/测试入口的门禁：非 PASS ⇒ 非零退出（TA_LOOSE=1 显式降级、只提示不拦）。
ta-gate:
	@got=$$($(TA_ROOT)/tinyactor --version 2>/dev/null | head -1); \
	if [ -z "$$got" ]; then \
		status=MISSING; \
	elif printf '%s\n' "$$got" | grep -q '$(TA_SHA7)'; then \
		echo "ta-gate: @ $(TINYACTOR) [PASS] $$got"; exit 0; \
	else \
		status=DRIFT; \
	fi; \
	if [ -n '$(TA_LOOSE)' ]; then \
		echo "make: WARNING TA_LOOSE=1 —— 工具链 [$$status] 不是 PASS；我明确知道我在降级（这次的绿不构成可复现性证据）" >&2; \
		exit 0; \
	fi; \
	echo "make: ERROR 工具链 [$$status] @ $(TINYACTOR)（lock 要求 $(TA_SHA7)）" >&2; \
	if [ "$$status" = MISSING ]; then \
		echo "make:   修法: make toolchain（从 vendored 树现建并装入默认安装根）；或上游 tinyactor/scripts/install.sh $(TA_LOCK_SHA)" >&2; \
	else \
		echo "make:   修法: make toolchain 重装 lock 那版；临时对照别的版本: TINYACTOR=<安装根> TA_LOOSE=1 make ..." >&2; \
	fi; \
	exit 1

# 首次 bootstrap：从 vendored 树（lock 锁定的源码）现建工具链并装入工具链树根。
# 与上游 install.sh 等价（install.sh 走 git 浅取任选 ref，本目标吃现成的 vendor/，
# 锁定 sha）。唯一的外部依赖：一个能跑 `tinyactor vendor` 的 CLI —— **任意版本
# 都行**（vendor 只按 deps/lock 取源码；装什么版本由后面的 make -C + install
# 决定），也**不必**在 lock 根里；自动发现见上面 TA_BOOTSTRAP_CLI。装上之后
# 这台机器就自足了。PREFIX 用树根而非 TINYACTOR：后者可能是 <root>/tinyactor
# 的 CLI 路径兼容形态，直接当安装目录会撞文件。
toolchain:
	@cli='$(TA_BOOTSTRAP_CLI)'; \
	if [ -z "$$cli" ]; then \
		echo "toolchain: 找不到可用的 tinyactor CLI —— 先用上游 scripts/install.sh $(TA_LOCK_SHA) 装一版，或 make toolchain TA_BOOTSTRAP=<CLI|树根>" >&2; exit 1; \
	fi; \
			echo "toolchain: bootstrap CLI = $${cli}（只用来生成 vendor/；版本可与 lock 不同）"; \
	"$$cli" vendor && \
	$(MAKE) -C vendor/tinyactor && \
	mkdir -p '$(TA_ROOT)' && \
	$(MAKE) -C vendor/tinyactor install PREFIX='$(TA_ROOT)' && \
	echo "toolchain: 装好 $(TA_ROOT)" && \
	'$(TA_ROOT)/tinyactor' --version

.PHONY: ta-status ta-gate toolchain
