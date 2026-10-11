# adme — build C modules: src/<mod>.c → lib/<mod>.dylib
#
# C 模块契约：tinyactor docs/c-module.md（模板 lib/demo.c）；运行期由 tavm
# 从「进程 cwd」懒加载 dlopen lib/<mod>.dylib —— 因此本 Makefile 产出必须
# 位于项目根的 lib/，且 tinyactor 命令要从项目根跑（核实结论见
# .pge/progress.md）。dylib 不含 tinyactor 符号，宿主在 dlopen 时提供
# （macOS -undefined dynamic_lookup / Linux 由 VM 可执行导出）。

CC ?= cc
UNAME_S := $(shell uname -s)

# tinyactor 只读 checkout（ta.h / ta_inline.h 为唯一依赖头）
TINYACTOR ?= $(HOME)/project/tinyactor

ifeq ($(UNAME_S),Darwin)
EXT := dylib
SHARED_FLAGS := -undefined dynamic_lookup
else
EXT := so
SHARED_FLAGS :=
endif

CFLAGS := -Wall -Wextra -std=c99 -O2 -I$(TINYACTOR)

MODS := text term
DYLIBS := $(MODS:%=lib/%.$(EXT))

.PHONY: all clean
all: $(DYLIBS)

lib/%.$(EXT): src/%.c $(TINYACTOR)/ta.h $(TINYACTOR)/ta_inline.h
	$(CC) $(CFLAGS) -fPIC -shared $(SHARED_FLAGS) -o $@ $<

# 只删构建产物，不碰 lib/*.ta 声明文件
clean:
	rm -f lib/*.dylib lib/*.so