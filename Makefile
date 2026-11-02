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

# tinyactor 只读 checkout。
# TINYACTOR 语义（R2-FIX / DEFECT-2）——与 scripts/adme 的同名规则**逐字同源**
# （改一边必须同步另一边；两边注释互相点名）：
#   规范形态 = 工具链**树根**（<root>/tavm、<root>/tinyactor、<root>/lib/…）；
#   兼容形态 = CLI 可执行文件路径 <root>/tinyactor（test/run_all.sh、
#              test/term_restore.sh 的既有约定，不能作废）。
#   消解二义只有一条规则：<TINYACTOR>/tavm 存在 ⇒ 它就是树根；否则取
#   dirname 当树根。两种形态都可用；都不是 ⇒ 可读错误（下面的 $(error)），
#   不再掉进 make 的 “No rule to make target '<tree>/tavm'”（复现见 design §4.6）。
TINYACTOR ?= $(HOME)/project/tinyactor
ifeq ($(wildcard $(TINYACTOR)/tavm),)
TA_ROOT := $(patsubst %/,%,$(dir $(TINYACTOR)))
else
TA_ROOT := $(TINYACTOR)
endif
ifeq ($(wildcard $(TA_ROOT)/tavm),)
$(error TINYACTOR='$(TINYACTOR)' 不成工具链树根也不是 <root>/tinyactor: '$(TINYACTOR)/tavm' 与 '$(TA_ROOT)/tavm' 都不存在; 请传树根（例: make TINYACTOR=$(HOME)/project/tinyactor；跑测试: TINYACTOR=/tmp/ta-head/tinyactor make test）)
endif

ifeq ($(UNAME_S),Darwin)
EXT := dylib
SHARED_FLAGS := -undefined dynamic_lookup
else
EXT := so
SHARED_FLAGS :=
endif

CFLAGS := -Wall -Wextra -std=c99 -O2 -I$(TA_ROOT)

MODS := text term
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
# 工具链那棵为什么走 `.build/` 下的**派生树**、而不是直接指 $(TA_ROOT)：本仓两个
# C 模块声明（`external fn text.* / term.*`）必须落在**工具链树名之下**才可用——
# 编译器 `unit_prefix` 只对 SELF_IDENTITY 的 lib/ 免 mangle，别的树名会让引用被
# 改写成 `text~<hash>.new`，与声明里 verbatim 的 `text.new` 永远对不上 ⇒ typecheck
# E0004（实测；根因见 tinyactor issue #433）。派生树 = 工具链 `lib/*.ta` **全量**
# 链过来（str 的传递依赖 dict / strconv / … 不必本仓维护，工具链新增模块自动可
# 用）+ 本仓 lib/{text,term}.ta 覆盖同名。它随 $(TA_ROOT) 变，所以落在 .build/。
#
# 树名只能有一个：`tinyactor:lib/str` 与 `github.com/tiancaiamao/tinyactor:lib/str`
# 指向同一份源码时是两个身份（前缀不同），混用会立刻炸出一堆 E0004 —— 所以全仓
# 一律写 `tinyactor:…`。
TOOLCHAIN_VIEW := .build/tinyactor-view
TOOLCHAIN_VIEW_LIBS := $(TA_ROOT)/lib/*.ta $(CURDIR)/lib/text.ta $(CURDIR)/lib/term.ta
# 镜像输入 2/2：工具链（tavm / CLI / 编译半程种子）+ 发行版 stdlib 声明
# （$tree/lib **递归** *.ta，剪 *.dSYM 调试包体 —— 与 image_srcs 同集合）
TOOLCHAIN := $(TA_ROOT)/tavm $(TA_ROOT)/tinyactor $(TA_ROOT)/lib/bootstrap.tabc $(shell find $(TA_ROOT)/lib \( -name '*.dSYM' -o -name .git \) -prune -o -name '*.ta' -print 2>/dev/null | sed 's/ /\\ /g')

.PHONY: all clean vendor
all: $(DYLIBS) $(IMAGE)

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
vendor:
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
lib/%.$(EXT): src/%.c $(TA_ROOT)/ta.h $(TA_ROOT)/ta_inline.h src $(TA_ROOT)
	@echo "  CC    $@"
	@tmp=lib/$*.tmp.$$$$.$(EXT); \
	if $(CC) $(CFLAGS) -fPIC -shared $(SHARED_FLAGS) -o "$$tmp" $<; then \
		mv -f "$$tmp" $@; \
	else \
		rm -f "$$tmp"; exit 1; \
	fi

# 镜像 = 编译半程（tinyactor build = tavm 驱动种子跑 tokenize/parse/
# typecheck/compile），同样先写临时文件再 mv；清单在镜像就位**之后**
# 用同一个 image_srcs 重算并原子替换（顺序刻意：中途死掉只会多重建一次）。
$(IMAGE): $(TA_SRCS) $(TOOLCHAIN) | vendor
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
TEST_GROUPS := ta golden tty replay bench

.PHONY: toolchain-check test-deps test_ta test_golden test_tty test_replay test_bench help help_check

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

test-deps: toolchain-check $(DYLIBS) vendor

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
test_ta test_golden test_tty test_replay test_bench: test-deps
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
	@echo "  make test_replay  回放 fixture：test/replay/*.jsonl（plain）"
	@echo "  make test_bench   性能入口：bench-1mb --bench + test/bench_10mb.sh"
	@echo "  make help         本清单"
	@echo "  make help_check   自检：上面列出的 test_* 与真实目标集一致"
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