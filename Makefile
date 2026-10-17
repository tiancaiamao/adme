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
$(error TINYACTOR='$(TINYACTOR)' 不成工具链树根也不是 <root>/tinyactor: '$(TINYACTOR)/tavm' 与 '$(TA_ROOT)/tavm' 都不存在; 请传树根（例: make TINYACTOR=$(HOME)/project/tinyactor）)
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
# 镜像输入 2/2：工具链（tavm / CLI / 编译半程种子）+ 发行版 stdlib 声明
# （$tree/lib **递归** *.ta，剪 *.dSYM 调试包体 —— 与 image_srcs 同集合）
TOOLCHAIN := $(TA_ROOT)/tavm $(TA_ROOT)/tinyactor $(TA_ROOT)/lib/bootstrap.tabc $(shell find $(TA_ROOT)/lib \( -name '*.dSYM' -o -name .git \) -prune -o -name '*.ta' -print 2>/dev/null | sed 's/ /\\ /g')

.PHONY: all clean
all: $(DYLIBS) $(IMAGE)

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
$(IMAGE): $(TA_SRCS) $(TOOLCHAIN)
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