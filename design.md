# adme — tinyactor 实现的键盘优先编辑器

> 状态：v2 —— 已吸收 GLM-5.3 独立审查（报告：/tmp/acme-ta/design-review.md），待确认。前作（Go 版 adme，归档于 `/tmp/archived/adme-old-20261010`）是一次失败尝试，
> 其死因作为本设计的直接输入（见 §1.2）。
> 探索报告：`/tmp/acme-ta/explorer/{tinyactor,ad,edwood}.md`。

## 0. Goals / Non-Goals

**Goals**
- G1（灵魂）: **live in the editor** —— 编辑区就是工作台：在 buffer 里写命令文本 → 选中它（dot）→ 执行 → 输出回到 buffer → 对结果再选、再执行。它替换的是「在终端/REPL 里输命令、看结果」的循环（**live in the shell → live in the editor**）。
- G2（工程）: **验证 tinyactor** 在真实长驻交互程序中的实用性；发现的 bug 单开 PR 修复（tinyactor 仓库政策）
- G3（构件）: acme 的三个灵魂 = G1 的落地构件 —— ①Execute dot（文本即命令）②一切皆文本可编程（文件接口/9p）③可组合的外部性（管道/plumb 式消息）

> **定位说明（用户 2026-10-18 定调，纠正 v2 稿的重心）**：G1 是主目标，G3 是它的构件，G2 是工程副产。v2 稿把 G1 写成「键盘/vim 模态编辑器」是**把载体当成了目标**：vim 键位只是肌肉记忆载体（§5.1/D7），键位清单封闭，清单外的 vim 项（`? N`/`yy A`/OSC 52…；redo 已在 M1.5 U1 落地，见 §4.3）一律 backlog，优先级让给 G1/G3。M0 的「极简 vim」形态是载体，不是终点。

**Non-Goals**
- 不是 acme 的 1:1 复刻：三键 chording 不是核心（用户键盘优先）；无 GUI（不做 devdraw 类图形层）
- 不追求 acme(4) 完整兼容（edwood 已做这件事）
- 早期不做 LSP（**语法高亮不是 non-goal**：M4 直连 tree-sitter，路线见 §4.7.10；**不自写 tokenizer** —— 用户 2026-11-18 裁定）
- 不改 tinyactor 的语言语法来迁就编辑器；语言层问题走 tinyactor 的 PR 流程

---

## 1. 现状（起点长什么样）

### 1.1 tinyactor 能力现状（2026-10，main @ f141699）

- 语言：ML/Rust 风格语法 + actor 运行时；**无 record**，数据用 cons pair + ADT（`type List { Nil; Cons(a, List(a)) }`）；模式匹配；HM 推断（宽松模式）；int48；**字符串不可变、字节语义**
- GC：每进程 copying semispace，**分配时收集** → 大且长期可变的数据必须放 C 侧（TA 字符串每轮 GC 被 memcpy）
- `send` 深拷贝消息 → actor 间禁止传大文本，传 C handle + 小消息
- 已知坑：tight send loop 有消息丢失 bug（benchmark/README:38）；`process`/`buffer` 模块多 actor 并发调用 v1-unsafe；dylib 缺失时静默返回 nil
- 标准库：`str`(23 函数) / `file`（整文件读写，无 seek）/ `process`（管道 spawn，Go os/exec 形状）/ `mpc` 解析组合子 / `dict`(AVL) / `json` / `bufio` / `log`；`regexp`/`unicode` 在 tinyactor-pkgs（纯 TA）
- C module 机制成熟：`lib/demo.c` 模板 + `docs/c-module.md` 契约；net.c:715-745 的 poller retry 协议是异步 fd 的现成范本
- **终端能力为零**：无 termios、无 raw mode、无 ANSI 输出、无鼠标
- VM 正在 tavm→lispvm 迁移，两者共享 C 层（`LISPVM_OBJ = $(OBJ)`），FFI 面稳定

### 1.2 旧 adme 失败复盘（Go + tcell + 9p，review/final-summary.md）

任务完成率 74-89%，但三个致命问题：

1. **UI 从未建成**：`pkg/ui/` 是空目录。自底向上盖楼（buffer → 9p → editor），永远没到屏幕那一层，没有"每天用它"的反馈循环
2. **client/daemon 双份状态**：editor 持有一份 buffer，daemon 持有另一份 → undo 是占位符没接线、编辑不同步到 9p、多客户端同步无从谈起
3. **协议层零测试**：9p server/client、plumbing 各 0 测试，wire 层 bug 不可见

### 1.3 参照物分工

| 项目 | 角色 |
|---|---|
| edwood (Go, 19.5k 行) | **主参照**：语义忠实 + 模块切分（frame/file/sam/edit/fsys ≈ 6.4k 行干净核心）+ 测试策略（mock Display → SVG golden） |
| ad (Rust, ~38k 行) | **终端层参照**：raw termios+ANSI 无框架可行性已验证；chording/Execute dot 语义（`editor/actions.rs:711/861`）；NORMAL/INSERT 模型 |
| plan9port C (15k 行) | **语义仲裁**：拿不准时读原版 + `man/man4/acme.4` |

---

## 2. 为什么做（具体痛点）

1. ad 是 Rust 写的，不是"我的编辑器"——用户无法把它当作自己的语言实验田演进去
2. tinyactor 的 benchmark 全是批处理（fib/collatz），**没有任何长驻交互式程序验证过它**：raw 输入延迟、逐帧渲染、actor 拓扑、C 模块契约、解析组合子、进程管道，全部没被真实负载打过。编辑器恰好是覆盖面最全的试金石
3. 旧 adme 的失败模式明确且可避免（§1.2），重试成本低、教训已付费

---

## 3. 关键设计决策与取舍

### D1 渲染：TA 纯函数 Screen model + 全量重绘（自绘 ANSI，无框架）

| 候选 | 评价 |
|---|---|
| A. 移植/使用 TUI 框架 | TA 生态没有；为此自建框架 = 过度投资 |
| B. C 侧 cell-buffer 双缓冲 diff | 性能最优，但 C 面积大、UI 调试更黑盒，违背 TA-first |
| **C. TA Screen model → 纯函数 renderer，脏标记门控全量重绘** ✅ | ad 验证过的路线 |

选 C：**牺牲**每次全屏重建输出串（~百 KB 级，走 C memcpy，单帧 ms 级）；**换来**渲染是纯函数 → golden 测试、离线调试、回放比对全部可行。diff 渲染留作实测需要时的升级点（接口不变，只换 renderer 内部）。

> 已确认：**基于 terminal**（ANSI 转义序列 + alt-screen，跑在终端模拟器/tmux 中），非 GUI。

### D2 状态所有权：单进程 actor 拓扑（对旧 adme 死因的直接回应）

| 候选 | 评价 |
|---|---|
| A. client-daemon 分离（旧 adme） | 双份状态 = undo 断连、同步缺失的死因 |
| B. edwood 式全局单例 + owner-letter 锁 | C 移植包袱；TA 有 actor，不需要锁 |
| **C. buffer actor 唯一持有 C text handle** ✅ | 单一事实源；9p/fs 只是 actor 之上的视图；所有变更经 editor actor 串行化 |

### D3 C 模块边界：第一方两个 + 第三方封装（鼓励）

- `term.c`（~150-250 行）：raw mode；fd0 接入 VM poller（照抄 net.c:715-745 的 listen-fd 注册 retry 协议，语义以源码为准）；write；TIOCGWINSZ；atexit 兜底还原终端；**SIGWINCH→Resize**：handler 内 `write(selfpipe_w, "x", 1)`，self-pipe 读端注册进 poller，读到字节后 ioctl TIOCGWINSZ → 发 `Resize` 事件。**M0 第一周核实任务**：VM poller 是否接受 C module 注册的外部 fd（看 net.c listen fd 的注册路径能否复用）；若不能，退路 = input actor 每事件后 poll WINSZ + 100ms timer 兜底（妥协方案，需在实现记录注明）
- `text.c`（~250 行）：可变文本存储 + 行索引（必须 C 侧：TA 拷贝 GC 扛不住大 buffer）+ `char_width(rune)`（wcwidth 区间表，只读全局无并发问题——宽度查询进 C 是审查 M4/M9 的对策，unicode pkg 逐字符查宽度跑解释器是已知热点）

理由：硬件邻近 + GC 不可持有的大可变数据，除此之外没有第二个理由把逻辑放 C。TA 面积最大化 = dogfooding 最大化。

**第三方库：封装成 C 模块是被鼓励的姿势（用户 2026-10-18 裁决）** —— 形态是 `src/<lib>.c`（内含或 vendor 一个成熟 C 库）注册成 TA 模块，TA 侧只写薄封装。理由：①要接的东西（终端/图形/协议/文本算法）成熟实现都在 C 生态，用 TA 重写既慢又容易错；②C 模块的 ABI/构建纪律我们已经有（模块 ABI 校验、`Makefile` 构建脚本），封装成本一次性；③这**不违反**「TA 面积最大化」——那说的是**编辑器逻辑**放 TA，不是「凡第三方必用 TA 重写」。纪律只剩两条：**源码随仓库走**（可编译、可审计，不依赖系统预先安装的 `.dylib`/`.so`），**只暴露最小接口**（数据/句柄，不暴露大而全的 API 面）。

### D4 9p 边界：unix socket wire protocol 先行

已核实：`9fans.net/go/plan9/client` 的 `NewConn(rwc)` 可对 socket 直连（Go 生态零依赖接入）；真挂载需 macFUSE + plan9port `9pfuse`。协议兼容 → 将来要 plan9port CLI 生态时是加法不是重写。M3 才做，M0-M2 不需要它。

### D5 地址语言：文法全量，命令集最小

sam 地址文法（`.` `$` `n` `/re/` `+`/`-` 后缀、`,` 复合）用 `mpc` 全量实现——它是 `/`、`:s`、execute 共用的底层查询语言。命令集只做 `a/i/d/p` + execute；`s///` M2；`x/g/v` 模板语法推迟（ad 的 2k 行 exec 大头是模板引擎，不是命令本身）。

**M2-T1 已落地：文法 + 求值 + 裸地址 goto**（`app/addr.ta`，纯函数、无 I/O；动词仍不实现，一律 `Not supported yet: <v>`）。

文法（与 `app/addr.ta` 逐条对应）：

```
line    ::= [ ':' ] [ addr ] [ verb [ arg ] ]      // 空白在两侧与词间可省
verb    ::= 'a' | 'i' | 'd' | 'p' | 's' | 'x' | 'g' | 'v'   // T1 一律「不支持」
addr    ::= simple { suffix }
          | [ addr ] ',' [ addr ]                  // 空侧默认：左边 '.'、右边 '$'
simple  ::= '.' | '$' | num | '/' re '/'
suffix  ::= ('+'|'-') [ num | '/' re '/' ]         // 操作数省略 = ±1 行（sam 原生：'+' 下一行、'-' 上一行）
num     ::= digit { digit }                        // 0 = 文件头（零宽）
re      ::= { 任意字节 }                           // 只认类外的 '/' 收尾，'[...]' 内不算；没有 '\\' 转义
```

**挂账（显式「不支持」，T1 不扩、不退化成 dot）**：`;` 交换求值、`%` 全文件、`'` 与 `` ` `` 标记、`|` 管道、`s///` 与 `x`/`g`/`v` 的模板 `{}`、多匹配地址。遇到就 `Address/Grammar 错` 或 `Not supported yet: <verb>`。

> **T1 验收期修订（2026-11-05，独立验收 B1）**：初版 EBNF 把后缀写成 `('+'|'-') ( num | '/' re '/' )`、并把「裸 `+`」列进挂账。
> 验收实测实现接受裸 `+`/`-`（`:+` 下移一行、`++` 下两行），且这正是 **sam 原生语义**（sam 的 `+`/`-` 单独就是「下一行/上一行」）。
> 裁决 = **以 sam 为准**：文法改为 `suffix ::= ('+'|'-') [ num | '/' re '/' ]`，裸 `+` 从挂账列表删除；「冻结」冻结的是**范围**（不实现 `;`/`%`/标记/管道/模板），不是把 sam 已有的后缀形态砍掉。
> 代价：必须补裸 `+`/`-`/`1+`/`++` 的断言（验收前只有 `-` 一条），否则等于没有守护。

求值与错误面条文：

| 项 | 条文 |
|---|---|
| 坐标系 | 地址求值成**字节范围** `[lo, hi)`，与 buffer/editor 的 dot 同一坐标系，不做 UTF-8 解码 |
| `n` / `$` | 整行**含行尾 `\n`**；最后一行没有 `\n` 就到全文末；`0` = 文件开头零宽；`$` = 末行行首，**若文件以 `\n` 结尾则落在该 `\n` 之后的零宽位置**（与 M0 的 `G` 一致，T1 验收 R7 实测） |
| `.` | 当前 dot，零宽 |
| `a+n` / `a-n` | 基 = a 的**尾所在行** / **头所在行**（尾取 `hi-1` 所在行——行地址的 hi 是下一行行首）；越界 = `Address out of range` |
| `a+` / `a-`（裸后缀） | 同上但操作数 = 1 行，即下一行 / 上一行；可链式（`++` = 下两行）。基是零宽的 `0`（文件头）时 `0+1` = 第 2 行（sam 同） |
| `/re/`、`a+/re/` | 从 dot+1 / a.hi+1 起找，找不到**回卷 0** 再找一次；落点 = 匹配头；无匹配 = `Pattern not found` |
| `a-/re/` | a.lo 之前**最后**一个匹配头：起点严格 **< a.lo**（等于 lo 不算），**不回卷**。语义按「最后一次匹配」，**不是**「`find_all` 的非重叠推进取最后一个」——重叠匹配也算（`aaa` 上 `-/aa/` = 起点 1）。实现按 `find_from` 对起点单调做**二分**（不是逐匹配推进） |
| `a,b` | `[a.lo, b.hi)`；b 的尾早于 a 的头、或 a 非零宽而 b 的头早于 a 的头 ⇒ `Address out of range`；`,b`=`.,b`、`a,`=`a,$`、`,`=`.,$` |
| 空匹配 | 引擎 `find` 用 `""` 同时表示「无匹配」与「空匹配」⇒ 起点用**哨兵回算**：`replace` 把每个匹配换成原文里不出现的字节，输出里第一个哨兵的位置 = 最左匹配起点。**硬要求：无匹配必须报 `Pattern not found`，起点必须精确——包括文本占满全部可用哨兵字节的情形（T1 验收 C14 实测：退化时曾把「无匹配」误报成「0:0 空匹配」，属缺陷，已修）；宁可走慢路径也不许假阳性** |
| 锚点 | `^` 相对**搜索起点**（引擎只在 pos 0 认 `^`）、`$` 相对文本末尾 ⇒ 带 from 的搜索里 `^` 是已知不精确项 |
| 动词 | **M2-T2 已落地**：`d` `a` `i` `p` `!`（`!` = 执行 dot，等价 `@`；口径见 §4.7.5）。仍是挂账：`s` `x` `g` `v` ⇒ `Not supported yet: <v>`，**不移动、不改缓冲**；`s///` 排在 T3 |

**分流**（`exec_cmd`）：`/` 提示符 → 模式原文直接交搜索（仍走 `cmd.parse` 的 `Search`）；其余先过地址文法，**`APass` 才**回 M0 原路（`:w :q :wq :kill` 与不认识命令逐字未变）。地址起头符 = `. $ / 数字 + - ,`；挂账动词词头 = `a i d p s x g v`（含 `s/a/b/` 这种紧贴参数的写法，`:debug` 不算）。

**挂账字符的呈现**（T1 验收 R5 实测）：`%` `;` `'` `` ` `` `|` **不是**地址起头符 ⇒ 走 `APass` ⇒ 用户看到的是 M0 原有的 `Unknown command: <c>`，不是「Address 错」。行为安全（不执行、不动光标、不改缓冲），但消息措辞与上面的挂账条文不同 —— 这是**有意的**：把非地址字符交给 M0 统一报，避免两套「不认识」文案。

### D6 交付顺序：UI 竖切优先

每个里程碑结束时都有一个**能开屏使用**的编辑器。直接对着旧 adme"永远没到 UI"的死因。

### D7 键位站位

- NORMAL / INSERT 两档起步（ad 成熟模型），命令行 `:` 与 `/` 是 minibuffer 式覆盖层
- **`@` = ExecuteDot**（ad 的既有绑定，`src/mode/normal.rs:235`；用户日常肌肉记忆优先）。vim 里 `@` 是宏寄存器，但宏使用频率低，冲突可接受
- `K` 保留给 look/plumb 光标下词（**B3-3 已做**，§4.7.16；用户 2026-11-18 定：plumb 不急）——恰好对应 vim `K` 的"查词"原生语义，与 `@`（执行）形成干净分工

---

## 4. 怎么做

### 4.1 Actor 拓扑

```
[term.c raw mode] ──bytes──▶ input actor（转义序列解码状态机，ADT+match）
                                 │ Event
                                 ▼
                            editor actor（布局/焦点/键位分发；唯一 mutation 入口）
                                 │                    │
                        commands │                    │ Screen
                                 ▼                    ▼
                       buffer actor ×N          renderer（纯函数）
                       （唯一持有 text.c handle      │ String(ANSI)
                         undo log、dirty）           ▼
                                               term.write
外部：fs actor（M3，unix socket 9p）──作为 editor 消息进入（单一入口原则）
shell：exec actor（M1+，唯一允许 spawn 壳命令的 actor，规避 process 模块并发不安全）
```

所有状态变更经 editor actor 串行化 → 全程无锁。renderer 是 editor 的下游纯函数。

### 4.2 核心类型草图（TA）

```ta
type Event {
  KeyCh(ch: string)                        // 可打印字符
  Key(name: string)                        // "esc" | "enter" | "bspace" | "left" | ...
  Ctrl(code: int)
  Paste(text: string)
  Resize(rows: int, cols: int)
  Mouse(btn: int, x: int, y: int, kind: string)   // M4，SGR
}

// Screen 是「行串 + style-run」，不是 per-cell 网格——200×80 = 1.6 万 ADT 节点/帧的
// 分配压力在 copying GC 下不可接受（审查 M4）。golden 测试主对象是 Screen 结构本身，
// ANSI 输出串只留少量代表性快照（style 编码顺序一变纯字节 golden 就误报）。
type StyleRun { StyleRun(col: int, len: int, st: Style) }   // Style: fg/bg/attrs 的 ADT 编码
type Row     { Row(text: string, runs: list) }
type Screen  { Screen(rows: int, cols: int, body: list, cmdline: string, cursor: Cursor) }

// buffer actor 的消息协议（小消息 + handle，绝不传整文件）
type BufMsg {
  BInsert(pos: int, text: string)
  BDelete(pos: int, len: int)
  BLoad(text: string)          // 打开文件：写内容 + 清空 undo 日志（R3，见 §5.1）
  BView(from_line: int, count: int, epoch: int, reply: Pid)  // 渲染专用：单次快照往返
  BSlice(pos: int, len: int, reply: Pid)
  BSave(path: string, reply: Pid)
}
```

#### 4.2.1 编辑器状态形状（M1 定；2026-10-19，**用户已点头**）

`Editor` 是**一个** ADT 值、随 actor 循环穿线（TA 无可变全局，编辑器本来就是 actor）。它**按概念分组**，不是 28 个扁平的位置参数 —— 代码所有者看过 T1a 交付后的那一行（`Ed(m, ci, b, d, t, ... 28 个 ...)`）判定"太长太长了，不是给人读的"。

```ta
type Editor { Ed(cmd, doc, wins, msg, io) }
```

| 组 | 字段 | 一句话 |
|---|---|---|
| `cmd` | `mode` `cmdin` `pend` `lead` `pat` `qsave` | 输入侧"人正在做什么"：模式、命令行文本、单按前缀（`d`/`g`）、leader 序列、带 `/` 或 `?` 方向前缀的搜索串、`:wq` 武装标志 |
| `doc` | `body` `dot` `top` `path` `crlf` `dirty` `isout` `buf` `anchor` | **焦点窗**的文档与视口：正文、光标、视口顶、文件身份、行尾、脏标志、`+output` 身份、buffer actor、锚点 |
| `wins` | `tree` `focus` `rows` `cols` `park` `next` | 窗口**树**（`LTree`，叶 = `Win` 记录、`wid` 是它的身份字段；M2-T5 起，§4.7.8）＋ 焦点窗的 `wid`＋ 终端几何（唯一来源仍是 screen 层，这里只存值）＋ 被 park 的窗＋`wid` 发放器。（M1–T4 的 `abv`/`blw` zipper 降级为 `flatten(tree)` 派生值） |
| `msg` | `msg` `merr` `reg` | 状态行消息与错误标志、删除寄存器（`Reg`） |
| `io` | `snk` `ist` `epoch` `infl` `chg` `queue` | sink actor、输入解码器、§4.4 帧一致性状态机 |

**两条不变的纪律：**

1. **焦点窗的状态就在 `Ed` 自己的字段里**（`doc` 组），窗口顺序 = `reverse(abv) ++ [focus] ++ blw`。这是刻意的：**任何按键处理器都不需要判断"当前是哪个窗口"**，与 §5.1「同一套键位作用于焦点窗」一一对应。**不要**改成"焦点窗也存一个 `Win` 记录当唯一真源"——那会让每个处理器多一层窗口间接，只留下 `apply_focus`/`cw_win` 两个转换点是可接受的代价（重构后它们只碰一组字段）。
   > **M2-T5 校准（2026-11-11）**：窗口从 zipper 换成树（§4.7.8），纪律 1 的**实质**不变（焦点活状态仍住 `doc`，处理器不判断窗口）；但树里的焦点叶存的是**上次快照**，所以「扫全部窗口」的代码必须用 `doc` 活值替换焦点叶，且只许有一份实现。
   > **实测校准（M1-T1a2，2026-10-19）**：`cw_win` 确实只碰 `doc` 一组；而 `apply_focus` 除 `doc` + `wins` 的聚焦项外，**仍照旧清 `cmd` 的 `pend`/`lead` 并 `io.chg`+1** —— 这是 T1a 既有的语义，分组没有改它、只是把「这一处到底动了哪几组」摆到明面上。
2. **每次按键仍然重建整个状态值**（TA 没有字段级更新语法）。分组的目的是让"改一个字段"只重建**它所属的那一组**、并让行读成意图（`Ed(cmd, doc_with_dot(doc, i), wins, msg, io)`），**不是**为了省掉重建本身。

> **M1-T1a2 实测校准（2026-10-19，`app/editor.ta` @ `0508e687`）**：分组确实让 105 处站点**顶层实参 28 → 5**、需要数的字段位 **−34%**、站点合计**短 956 字符**（代价在文件头：+5 个组类型声明）。但**"改一个字段只重建它所属的那一组"只在"手里已经有一个整组值"的站点成立**：TA 的 `match` 要求那条模式绑定**所有分支**都要用的字段，于是各分支重建时只能把在手的字段名再拼一遍 —— 65 个构造点里只有 **2 处**做到"只拼 1 组、其余 4 组整体传 `*_st`"，拼出的 212 个组构造器里 **79 个与模式里那一组逐字相同**（本可整体传）。这是 TA 缺字段级更新语法的**结构性**代价，不是重构疏漏；要消掉它得先有 `doc_with_dot(doc, i)` 这类逐字段 helper（那属于后续取舍，不在 T1a2 范围内）。⇒ **分组的现实收益是：顶层实参 28→5 的读法、"这一处动了哪几组"一眼可见、模式侧可用整组名**；不是"少重建"。

**为什么不是"把状态扔进 genserver/另一个 actor"**：编辑器已经是单线程 actor 循环；把状态挪进另一个 actor 或按名寻址的容器，只会增加消息往返、丢掉静态结构与被模式匹配保证的一致性，可读性一点不涨。

**新增状态字段时**（T1b 的 exec、T2 的 dot 选区、M2 的地址…）⇒ 先判断它属于哪一组、加进那一组；没有合适的组就先讨论组边界，再动代码。**已定**：T2 的选区**粒度标记**（charwise/linewise，§4.7.3）进 `doc` 组（`dot`/`anchor` 旁边），不新开组。

### 4.3 text.c API（C 模块）

```
new() -> h                      insert(h, pos, bytes) -> new_len
free(h)                         delete(h, pos, len) -> removed_string
length(h) -> int                slice(h, pos, len) -> string
line_of(h, pos) -> int          pos_of_line(h, n) -> int     // 惰性行索引缓存
dirty(h) -> 0|1                 set_clean(h)
```

text.c 契约：**无模块级可变全局、全部状态在 handle 内**（demo.c 契约，process 模块的教训）。已知限制：TA actor 死亡不跑 finalizer → buffer actor 崩溃会泄漏 handle，接受 + M1 在 supervisor 层补 free 路径。

undo 不进 C：TA 侧扁平 transaction log，`{kind, pos, text}`；删除时 text.c 返回被删文本存入 undo 记录。
**合并规则**：相邻同方向 insert 且光标位置连续 → 合并为一个事务；INSERT 退出（Esc）或光标跳转（移动键）→ 切新事务；`V` `d`（行删除）/`d`（删字符）/`c`/`p`/`o` 每条命令先 settle（§5.1 R3），所以一条命令 = 一个事务。
**加载边界（R3）**：`BLoad`（打开文件）**清空整个事务日志**——加载不是编辑，所以打开后立刻 `u` 不会把缓冲清空（§5.1 u-after-open）。
**redo（M1.5 U1，G2）**：`ctrl+r`（解码码 18，与 `u` 同一分发通道，**不走 `key_id()`**）→ `BRedo`；redo 栈 = `und`（被 `u` 掉的事务，新到旧），**任何新编辑清空它**（`app/buffer.ta` 的 `edited()` 是唯一实现点）；redo 把事务原样搬回 closed 栈并**保留原事务 id**，所以 `u`/`ctrl+r` 往返幂等（`u` 回保存点 ⇒ 干净，`ctrl+r` 回保存点 ⇒ 也干净）。空栈 ⇒ 状态行 `Already at newest change`（与 `u` 的 `Already at oldest change` 对称）。
**dirty 判据（M1.5 U1，G3/G7 + U1-FIX1；取代 M1 的「栈深比较」）**：`dirty = 有未结算事务 || 最新已闭事务 id != 保存点 id`（`app/buffer.ta` 的 `dirty_int(closed, cur, saved)`）。保存点是 `BLoad` 后的 `0` 或 `BSave` 结算后 `top_id(closed)`；事务 id 由 `next` 单调递增发放，`BLoad` 重置 `saved=0 / next=1`。`BUndone`/`BRedoned` ack **回带**这个位，编辑器侧 `Doc.dy` 仍是**单一真相**（标题栏 `*` 与 `:q` 门只读它）。**为什么不是栈深**：栈深相同但内容不同（保存于深 5 → `u` 到 3 → 两笔新编辑回深 5）会被栈深比较判净 ⇒ `:q` 静默丢字；id 比较判脏。判据是**保守**的：内容回到保存点但走了新事务仍可能判脏（代价：多一次 `:q` 拒绝，`:q!` 可退），这是有意的取舍。
**`text.dirty` 的定位（不删 §4.3 的 C API 条文）**：`src/text.c` 仍导出 `dirty`/`set_clean`，`app/buffer.ta` 仍调 `text.set_clean`（写盘时清 C 侧标记，保持 C 侧一致性）；但**TA 侧的 dirty 判据不再读 `text.dirty`**——C 侧标记只是「自 `set_clean` 以来被改过」，它没有保存点概念，无法表达 undo 回保存点。

### 4.4 渲染管线（含异步取行协议——审查 H1：原稿的同步流程在 actor 模型下不成立）

```
editor 状态 {windows, focused, dirty, render_epoch, pending_events}
  → 布局：每窗 = tag/header 行（文件名+标志） + body 可见行 + 底部命令行/消息行（M0 就有）
  → 单次快照请求 BView(from_line, count, epoch, reply)：一次往返取整个可见区；
    buffer actor 串行处理消息 → 天然一致快照。禁止逐行 BLine 往返（每帧 40-100 次
    actor 往返 + 每行一次深拷贝，16ms 预算必挂——瓶颈是往返次数不是字符串拼接）
  → Screen 构造（行串 + style-run）→ renderer(Screen) -> String（纯函数）
  → term.write(String) 一次写
```

**Tab 在显示层展开（B2，用户实况：tab 缩进的文件列错位 / caret 落错格）**：缓冲里的 `\t` 是**字节**
（§4.8 逐字节保存，`:w` 写回必须逐字节一致），但**屏幕模型里没有"tab 这个单位"**——布局宽度、
行尾裁剪、caret 列全部是**展开后的列坐标**，且只有一套：tab 从它所在的列推进到下一个 **8 列制表位**
（vim / `ad` 基线；**命名常量** `view.TAB_STOP`，不是调用点字面量）。管线上这是"Screen 构造"那一步的
职责：每行文本按制表位展开成 `\t` → `view.tabw(col)` 个空格（`view.cell`），所以 **Screen 的行串
是无 tab 的**，逐字节发给终端的帧里也**不许出现裸 `\t`**——裸 tab 一到终端，列由**终端的**制表位
决定，模型列与画出的列当场漂移，这正是错位与 caret 落错格的根因（防御式双保险：`renderer.plain`
也走 `view.advw` + `view.cell`，手工构造的 Screen 同样不会漏）。
裁剪（§4.8 长行截断，无软换行）与 caret 的 CUP 列**共用同一个** `view.advw(cp, col)` 步进：cutoff 落在
展开列上、宽字符不被劈开、tab 也不会被截成半截空格（"与 CJK/长行截断同源"）。证据：
`test/tab_test.ta`（38 项：展开步进/`width`/`col_of_byte`/裁剪边界/Screen.dump/帧内无裸 tab/CUP 列）
+ `test/tty_tab_frame.sh`（真 pty：仓库自己的 `Makefile` 第 91 行 `\t@echo`、6×`l` 与 90×`j`+3×`l`
后的 caret `CUP` 列、帧内裸 tab 字节数 = 0、collect == 真 tty 逐字节）。

**原生光标 + DECSCUSR（A1-R1'，用户裁定 Q1——推翻 P2-T1 的软件光标）**：帧内**不自绘任何
光标字形**，光标由终端绘制，形状随模式切换：NORMAL = 稳定实心块（DECSCUSR `ESC[2 q`），
INSERT 与 cmd = 稳定竖杠（`ESC[6 q`）——ad/vim 同款。P2-T1 的自绘光标已回退，因为它遮挡光标
下 1 个字符（INSERT 细杠覆盖该单元格）、太细且闪（手绘单元格没有终端原生光标的稳态外观），
两处正是用户上手反馈。帧结构：帧首 `ESC[?25l`（重绘期间隐藏）→ 本模式 DECSCUSR（每帧幂等
重发，渲染保持无状态/无 diff，单帧自足可断言）→ 逐行全量重绘（CUP + `ESC[2K` + 文本/SGR）→
帧尾 CUP 把原生光标停到逻辑 caret 格 → `ESC[?25h` 显示（因此帧内 `?25h` 恰好 1 次且在帧尾
CUP 之后，隐藏期间不会出现光标乱飘/闪）。模式由 editor 随 Screen 下传（`Screen.mode`，
`editor.ta` 的既有状态，无新模式机），screen 层一张表给出 DECSCUSR 参数
（`mode_cursor`）；同一模式串另外生成**行首可读模式指示**（`NORMAL`/`INSERT`/`CMD` 标签）
作为 fallback：忽略 DECSCUSR 的终端仍能分辨模式。退出时 `src/term.c` 的还原序列追加
DECSCUSR 复位（`ESC[0 q`），把光标形状还给命令行。
逐帧只用 §4.9 已启用序列的子集（`?25l` / `?25h` / DECSCUSR / CUP / `ESC[2K` / SGR 0/7/31/33）。
Screen 摘要（`screen.dump`）不含光标字节，故存量 replay fixture 不受本轮影响。

**帧必须完整送达终端（B1 不变量）**：`term.write(帧)` 是**整帧**语义——渲染器产出的字节串必须
一片不丢地送达终端，帧尾（caret CUP + `?25h`）绝不允许半路蒸发。这条不变量在此节定义（帧结构、
hide/show 括弧、caret CUP 都在本节点名），可断言形式有三：(1) 每帧 hide 一次、show 一次 ⇒ 整个
会话 `?25l` 计数 == `?25h` 计数；(2) 帧尾是「caret CUP 紧跟 `?25h`」；(3) 画出的行数 == 终端高度；
外加 (4) 同一屏在 `--virtual`(collect) 与真 tty 下的**帧字节逐字节相同**（collect 的帧间 `\n` 与
tty 转写的 enter/leave 模式序列不是帧负载，比对前剥离）。为什么必须显式写死：tty 上 fd0/1/2 共享
同一个 open file description，`src/term.c` 为 `term.read` 的 EAGAIN→poller 路径把 fd0 置
`O_NONBLOCK`，**连带**把 stdout 也变成非阻塞；而 pty 输出队列只有 ~1KB，满屏一帧（24×80 ≈ 2.0KB）
一次 `write` 收不下、返回 `EAGAIN`。于是帧写入必须把没写完的尾巴挂进 VM poller（`vm_watch_fd`
POLLOUT + `vm_yield`，唤醒后宿主重执行本条 CALL 续写；不忙等、不阻塞调度器）——旧实现遇 `EAGAIN`
直接失败且不回滚已写前缀，症状正是用户看到的「光标不显示 / 快速 j-k 留残留 / 长行走廊卡住」。回归：
`test/tty_frame_full.sh`（真 pty 三条不变量）+ `test/frame_bytes_oracle.sh`（虚/实帧字节一致）；
既有的 `test/tty_frame.sh` 用例帧 <1KB 从未触发该路径，故不变量虽已写在其头注释里也没抓到 B1。

**选区基线帧（M1.1 补记，原为「§8 baseline frame」的悬空引用）**：退出选区（`v`/`V`/`Esc`、或动作完成
后自动退选）所画出的那一帧，必须与该 dot **从未有过 Range** 时画出的帧**逐字节相同** —— 反显区间的
擦除不许留残（不许只重画有变化的列、也不许把反显复位漏在某个 run 里）。断言形式：`v l l` 后退出键的帧
== 同 dot 下 `l l` 的帧（`test/m1_sel_test.ta` K12/K13 在 collect 侧比字节，`test/tty_m1_sel.sh` f1 在真
pty 侧比「整帧不含一个 `ESC[7m`」）。这是「选择必须看得见」（§4.7.3）的逆命题：看得见，也必须**干净地
看不见**。

**帧一致性语义**（本设计唯一显式状态机，异步点全在此收口）：
- 键盘事件到达 → 更新状态、标 dirty；若无 in-flight BView 则发起新请求（epoch+1）
- in-flight 期间到达的输入**只入队**，不触发新请求
- BView reply 到达 → epoch 校验（不符丢弃）→ 构造 Screen → 渲染 → 统一处理 pending_events；若处理中又产生变更 → 再走一轮
- P0 验收场景 6 用 replay 覆盖此路径：渲染往返中注入按键，最终 Screen 与串行输入一致

### 4.5 Debug 设施（P0，第一天就有 —— 回应"最麻烦的是 debug UI"）

| 设施 | 机制 | 对应痛点 |
|---|---|---|
| **VirtualTerm** | term 接口的 TA 侧实现：write 收集到 string、事件从队列喂入；`adme --virtual` 时完全无 termios | 无 TTY 环境（CI/tmux）跑编辑器 |
| **Record/Replay** | `--record case.jsonl` 记 Event 流 + 每帧 Screen 摘要 + **t0=term.read 返回时刻（C 侧打点）/ t1=term.write 调用时刻**；`--replay` 重放并断言帧一致 | 用户操作触发的 bug → 自动变回归测试；按键延迟有客观测量点（审查 M12） |
| **Golden 测试** | renderer 是纯函数：Screen fixture → **Screen 结构比对为主**，ANSI 串只留少量代表性快照 | 渲染回归不用人眼看终端，且不被 style 编码顺序变化误报（审查 L3） |
| **Headless 命令通道** | `--headless`：fs/ctl 逻辑照常，命令从 stdin 喂（旧 adme `sendkeys` 的正确化） | tmux 一条命令复现场景 |
| **ADME_TRACE=1** | actor 消息流经 lib/log 写文件 | 观测 TA send 丢消息类 bug |

这套设施本身就是 M2 session dump/restore 的种子，不是纯测试开销。

#### 测试入口与就绪握手（B3）

`make test` 是**唯一**入口：调用方不需要知道任何环境变量（工具链路径、pty 驱动、
fixture 目录都由目标自己找齐）。分组是**互斥划分**（每个用例恰好跑一次），
组名与 `sh test/run_all.sh <组>...` 的位置参数一一对应：

| 目标 | 覆盖 | 用例 id |
|---|---|---|
| `make test` | 全套 = 下列 5 组，一个 runner 进程跑完 | — |
| `make test_ta` | `test/*_test.ta`（去掉 golden 那个） | `ta:test/x_test.ta` |
| `make test_golden` | Screen 结构 golden：`test/screen_test.ta` vs `test/golden/*.txt` | `golden:test/screen_test.ta` |
| `make test_tty` | 6 个真 pty 脚本（含 `term_restore.sh`） | `tty:test/x.sh` |
| `make test_replay` | `test/replay/*.jsonl`（plain 重放） | `replay:test/replay/x.jsonl` |
| `make test_bench` | `bench-1mb --bench` + `test/bench_10mb.sh` | `bench:bench-1mb.jsonl --bench` |

- **工具链**：`TINYACTOR` 语义与 §4.6 逐字同源（树根 / `<root>/tinyactor` 两种形态都收），
  目标把它规范成 **CLI 路径形态**传给 runner。`TINYACTOR` 两形态都不成立 ⇒ make 解析期
  `$(error)`；树根在但工具链坏了（clone 不全、`tavm` 起不来）⇒ `toolchain-check` canary
  响亮失败并给出可照抄的命令：canary 真的 `tinyactor build` 一段 TA 再 `tavm -q` 跑它
  （~30ms），因为"文件存在"不足以说明工具链可用，否则整轮测试会以一堆无关 FAIL 收场。
  失败提示形如 `TINYACTOR=/tmp/ta-head/tinyactor make test`。
- 目标依赖 canary + `lib/*.dylib`，**故意不依赖镜像 `app/main.tabc`**：镜像过期判定的
  权威在 `scripts/adme`（§4.6），测试脚本/启动器会自己重建 —— 这正是下面握手要覆盖的冷启动。
- **已知红基线** `test/known_red.txt`（4 条，理由写在文件里）：`ta:test/input_test.ta`、
    `ta:test/term_test.ta`、`replay:test/replay/bench-1mb.jsonl`、`bench:bench-1mb.jsonl --bench`。
  它们**照跑**，不 skip、不放宽断言；`make test` 打印 `known red N / new red M` 且
  **新红 ⇒ 非 0**（基线里"这轮过了"的条目报 INFO，提示删行，免得基线假绿）。
  "不放宽"靠逐文件 `ok` 计数与 HEAD 对齐来守（B3 复核实测：26 个既有用例逐条 `ok` 计数
  与 HEAD 基线**逐字相同**；唯一新增是 tty 组补挂的 `term_restore.sh`，3 项全绿）。
  注意 `ta:test/term_test.ta` 这条本身是 **tty 状态敏感**的（`stty -g` 快照跨
  `term.enter/leave` 比对，29 项里的 1 项）：同一会话**首跑红、续跑绿**，HEAD 与 B3 两侧
  同样如此 —— 所以那行时不时会变成 INFO，别因为一次 INFO 就删（换个新会话又红）。
- ⚠️ 目标名 `test` 与仓内目录 `test` 同名：`TA_SRCS` 把目录条目当 prerequisite（G1），
  make 又把 prerequisite `./test` 归一成目标名 `test` —— 于是 scripts/adme 的冷启动重建
  `make -B app/main.tabc` 会"顺手"把整个套件当 prerequisite 跑一遍。实测踩到的表现随等待长短
  而不同（同一条因果链）：按旧固定 `sleep 4` 猜早 ⇒ pty 里先跑到的是套件自己的输出，
  脚本 `rc=1` + `transcript does not start with the enter sequence`（该案剩余断言被跳过）；
  换成等满就绪握手则 ⇒ 30s 超时 `rc=124`。所以 `test` 的**依赖与配方都只在 `test` 本身
  是 goal 时才生效**（查 `$(MAKECMDGOALS)`），且它**故意不在 `.PHONY` 里**：phony 会让
  `./test` 变成"永远过期"的 prerequisite，普通 `make` 也会把镜像判成过期（每次都重建）。
  `test_*` 组名不与仓内任何路径同名，不需要这层。
- `make help` 列出的 `test_*` 与真实目标集由 `make help_check` 机器核对（列多列少都 FAIL），
  help 不会漂移成假文档。
- **pty 就绪握手**：6 个 pty 脚本共用 `test/lib/pty_ready.sh` + `test/lib/pty_drive.py`
  （python3 + openpty + select，**不**用 `script(1)` 的日志轮询——那份日志是块缓冲的，
  2s 时还是 0 字节）。就绪判据 = 先见 `ESC[?1049h`（term.enter：备用屏 + raw 建立）
  再见首帧尾部 `ESC[?25h`；顺序敏感，只等 `?25h` 会命中 leave 序列。`--send/--wait/--sleep`
  按 CLI 顺序执行。动机：原稿的固定 `sleep 4` 在冷启动（镜像重建 ~4s）时不够、
  热启动时白等；握手有界超时（ready 30s / 单步 20s / 会话 120s），超时**响亮 FAIL**
  （rc=124 + stderr 驱动诊断，"raise --ready-timeout for a slow cold build"），
  子进程就绪前退出 rc=125、用法错误 rc=126。脚本也不再 sleep 收尾（驱动等 EOF + waitpid）。
  驱动器需要 `python3`：缺它（或驱动器不在位）时脚本以非 0 退出并给出可照抄的安装提示，
  runner 一律记 **FAIL**（不许静默跳过、不许洗绿）。


### 4.6 仓库布局

```
adme/
  design.md  AGENTS.md  Makefile  README.md
  src/term.c  src/text.c                  # 两个 C 模块（docs/c-module.md 契约）
  app/main.ta        # 入口、CLI flag、actor 装配；启动时对 term/text 两 dylib 做 smoke 调用，nil 则报可读错误退出（审查 L1）
  app/editor.ta      # editor actor：布局/焦点/键位分发
  app/buffer.ta      # buffer actor：text.c handle + undo log
  app/view.ta        # buffer+viewport → 可见行（dot/滚动/clamp）
  app/screen.ta      # Screen model + 布局 → Screen
  app/renderer.ta    # Screen → ANSI String（纯函数）
  app/input.ta       # 转义序列/UTF-8 解码状态机
  app/vterm.ta       # VirtualTerm（测试/headless）
  app/cmd.ta         # 命令行（: 命令）
  lib/text.ta  lib/term.ta                # 两个 C 模块的 TA 声明——真源，全仓仅此一份
  lib/text.<ext>  lib/term.<ext>          # make 产物（macOS .dylib / Linux .so；.gitignore 排除；只提交 src/*.c）
      app/main.tabc                           # make 产物：预编译字节码镜像（启动直接跑它；.gitignore 排除）
  .build/main.tabc.src                    # make 产物：镜像的「源码集合清单」（R2-FIX；.gitignore 排除）
  scripts/adme                            # 启动器：产物齐 ⇒ exec tavm -q app/main.tabc "$@"（见下）
  tinyactor.deps                          # 依赖描述（入库）：树名 + 来源，一行一棵
  vendor/                                 # make 产物，整棵不入库（见 §4.6「vendor/ 是生成物」）
  .build/tinyactor-view/lib/              # make 产物：工具链派生树（下面详述）
      lib/*.ta -> $(TINYACTOR)/lib/*.ta   # 工具链模块全量链过来（含 str 的传递依赖）
      lib/{text,term}.ta -> ../../../lib/ # 覆盖成本仓两个 C 模块的声明（见 §4.6）
  test/              # golden/ replay/ *.ta
```

**构建产物 / 启动路径 / 过期判定（R2 / R2-FIX / R2-FIX2）。**

`make`（默认目标）产出**三个**东西，都不入库（`.gitignore` 已含 `*.dylib` `*.so` `*.tabc`；清单落在 git 忽略的 `.build/`），`make clean` 只删产物：

| 产物 | 源头 | 产出方式 |
|---|---|---|
| `lib/text.<ext>`、`lib/term.<ext>` | `src/<mod>.c` + `$TINYACTOR/{ta.h,ta_inline.h}` + 目录 `src/`、`$TINYACTOR/` | `cc -shared -fPIC`（`uname -s` 选 `dylib`/`so`） |
| `app/main.tabc` | **仓库树内任意目录** `*.ta`（递归）+ **目录条目** + 工具链（依赖集合见下） | `<tree>/tinyactor build app/main.ta <临时文件>`（**编译半程只在这里发生**） |
| `.build/main.tabc.src` | 与镜像同集合（**只列路径清单**，不读内容、不 hash） | `scripts/adme --print-image-srcs > <临时文件>`；生成与核对是**同一个函数** |

**`TINYACTOR` 的语义（R2-FIX / DEFECT-2）。** 规范形态 = **工具链树根**（`<root>/tavm`、`<root>/tinyactor`、`<root>/lib/…`），
这也是 Makefile 一直以来的口径（`$(TINYACTOR)/tavm`）。兼容形态 = **CLI 可执行文件路径** `<root>/tinyactor`
（`test/run_all.sh`、`test/term_restore.sh` 的既有约定，不能作废）。消解二义只有一条规则，`Makefile` 的 `TA_ROOT`
与 `scripts/adme` 里逐字同源（两处注释互相点名，改一边必须同步另一边）：

```
<TINYACTOR>/tavm 存在 ⇒ TINYACTOR 就是树根；否则取 dirname 当树根
两种形态都不成立  ⇒ 可读错误（make: $(error) / adme: runtime not found），不是 “No rule to make target”
```

launcher 调重建时**永远传规范化后的树根**（`make -B TINYACTOR="$tree" …`），所以两端不会各持一套解释。

**工具链钉版本（`toolchain.pin` + `ta-*` 五件套）。**（⚠️ 已废弃，2026-12 迁移到
上游标准钉法：`tinyactor.deps` 写 `git+<url>` + 40-hex sha → `tinyactor.lock` →
`tinyactor/scripts/install.sh` 版本私有安装根 `~/tools/ta-<sha7>` → 门禁比对
`--version` 与 lock sha；派生树 `.build/tinyactor-view` 一并退役（#433 已修，
PR #439）。本节以下内容保留为历史裁决记录，机制描述不再生效。）
默认工具链不再是活动 checkout，而是
`$HOME/project/tinyactor-pin`（`TA_PIN_DIR` 可覆盖）—— 一棵 detach 在 `toolchain.pin` 的 `commit` 上、
并且**自己 `make` 过**的 git worktree（源码 ≠ 工具链）。活树 `~/project/tinyactor` 降级为 **canary 对照**。
同一个默认值**三处同源**（`Makefile` 的 `TA_PIN_DIR`、`scripts/adme`、`test/` 下的脚本与 `.ta` 用例），改一处必须同步其余。

| 目标 | 作用 |
|---|---|
| `make ta-status` | 一行状态（挂在 `make` / `make test` 开头；不刷屏、不打 NOTE） |
| `make ta-check` | **报告为主**：`MISSING` / `NOPIN` / `DRIFT` / `DIRTY` / `STALE` / `PATH` / `PASS`，非 PASS 也退出 0 |
| `make ta-gate` | **门禁**：非 PASS 即非零。挂在 `all:` / `test-deps:`，并以 **order-only** 方式挂上三条产出规则（`lib/%.$(EXT)`、`$(IMAGE)`、`vendor`）⇒ **点名产物目标也绕不过**；`TA_LOOSE=1` 是唯一显式降级开关，且自己在 stderr 声明"这次的绿不构成可复现性证据" |
| `make ta-pin [TA_REF=…]` | 升级 = 一次有意识的动作：worktree 就位 → 构建 → 摆出"升了什么"（提交清单 + 消费面 `CHANGED/NEW/GONE`）→ 原子写记录 → `make vendor` → 重建。**构建失败不改记录**；worktree 脏则拒绝（`TA_ALLOW_DIRTY=1` 才放行，且记录写 `dirty yes` + `dirtyfile` 清单，承认自己脏） |
| `make ta-canary [TA_CANARY=…]` | 跟进上游**不动 pin**：对照树无产物时在隔离 worktree 里现建，adme 构建只落临时副本，跑 6 件核心用例（不含 tty 组，输出里明说）；红时**保留**工作目录并贴日志尾 |

记录里 `commit` 只回答"源码树在哪"，`file lib/*.dylib` 这些 **sha256 行才回答"我们吃进去的字节是什么"** ——
worktree 里手改源码或产物骗得过 commit 比对，骗不过哈希。这条把"可复现"从"记一下 commit"提升到"校验消费面字节"。

**交互启动路径故意放行**：`scripts/adme` 在需要重建时以 `TA_LOOSE=1` 重建并往 stderr 打一行提示
（"交互启动放行；手工 make/test 入口仍会拦"）。门禁是给**验证动作**设的，不该把想改代码的人挡在编辑器门外。

上游 `tinyactor.lock`（#441）**不适用**本仓：它锁的是"被 import 的 git 树源码"，而本仓 `tinyactor.deps` 两行来源
都是本地目录（`.` 与 `.build/tinyactor-view`）⇒ 无行可锁；且我们消费的是**工具链二进制**
（`tavm` + CLI + `lib/*.dylib`），那一层 lock 管不到 —— 而"同一份交付跑在两套工具链上"正是出在这一层。

`scripts/adme` 是启动器，**编辑器那一跳稳态只有一个进程**：

```
./scripts/adme <args...>    ⇒    exec <tree>/tavm -q app/main.tabc <args...>
```

`exec` 直接把 shell 换成 tavm，所以**编辑器进程**没有第二次 fork、没有 `make`、没有 `cc`、没有 `tinyactor`；
argv 与退出码原样透传（`--record` / `--replay` / `:q` 的 rc 都等于裸跑 `tavm -q` 的 rc）。
这话只说 `exec` 本身：在它**之前**，过期探测会起 ~8 个**短命**子进程（见下方 ⑦），探测完才 `exec` ——
「无第二次 fork」指编辑器那一跳，不含这些探测（两者合计才是本次启动的真实进程数）。

产物齐全且不过期时，启动就是上面那一行。**实测（本机、同批、n=30 三轮）**：R2-FIX 稳态 median **18.4–18.6 ms**
（min 17.9，打开 1 行文件）；同批裸跑 `tavm -q app/main.tabc` median **4.6 ms**（min 4.4）
⇒ 启动器总开销 ≈13.8 ms，其中下方的依赖探测占大头。改动前 `tinyactor run app/main.ta` 同批测量 median **2095 ms**
—— 差 ~114×。**R2-FIX 的净增量**（同机、同负载、同 harness 的 A/B：把判定式里「清单比对」那一行删掉的对照版
= R2 的稳态路径）median **15.2 ms**（min 14.8，与 R2 验收记录的 15.1–15.4 ms 吻合）⇒ 集合清单净花
**+3.2–3.4 ms**（2 次额外 `find` + 1 次读清单；三步在 launcher 外的独立计时为 ~4.8 ms，含 harness 自身 ~0.85 ms
`exec` + ~1.3 ms `sh` fork 开销），仍低于 5 ms 门槛。**R2-FIX2（G1）同批复核**：稳态 median **18.4–18.5 ms**
（n=15，min 18.1 / max 19.9，打开 1 行文件；两轮取样），仍在 R2-FIX 同一区间；裸跑 `tavm` median **4.6 ms**，
同一 A/B 对照版 median **14.8–15.0 ms** ⇒ 集合清单净花 **+3.5 ms**，与 R2-FIX 同量级（改动见「覆盖范围」）。

**过期判定**：判定权在 launcher（`scripts/adme` 的 `stale_targets()`），真过期才
`make -B TINYACTOR=<规范化树根> <目标>` 强制重建。判定分**三类**，缺一类就会静默跑旧产物：

- **(a) 清单内文件内容变新**：一律 POSIX `find -newer`（本机亚秒精度），扫到的新文件用
  `grep -Fxf .build/main.tabc.src` 过滤（只认上次构建读过的输入）。不能交给 `make`：GNU make 3.81 的
  mtime 只到**秒**，同一秒内的编辑被判 `up to date`（已实测）；所以重建一律带 `-B`。
- **(b) 清单条目消失（删/改名）**：`-newer` 看不见「少了一个文件」——`rm app/buffer.ta` 后没有任何
  mtime 变新，旧镜像就照跑（R2 原样的 BLOCKER-1）。故镜像带一份**源码集合清单**：`make` 构建期用
  `scripts/adme --print-image-srcs` 把当时的集合原子落成 `.build/main.tabc.src`（每行一个路径），
  启动时**逐条核对条目仍然存在**（`xargs ls -d`），缺一条即过期。
  库的输入集合由 `MODS` 显式固定，故取「输入文件必须在」+ `src/`、`$TINYACTOR/` 两个**目录**的 mtime
  （目录项增/删/改名都会推高它），与 Makefile 的 prerequisite 逐项一致。
- **(c) 工具链换树/换种子**：`toolchain_srcs()` 与清单里的**绝对路径行**（`^/`）要求**集合相等**。
  换 `TINYACTOR` 树时新树路径不会「变新」（mtime 可能更旧）而旧路径还在，只有集合比对抓得住（R8）。

**”新增 .ta 不当过期“（HOT-3）—— 对 R2-FIX 「集合增/删/改名」的契约收紧。**
import 只有一种形态 `import "<树名>:<树内路径>"`（tinyactor `docs/ta-language-spec.md` §9.1）：一条 import
指向**一个具体文件**，没有 glob、没有「import 整个目录」。所以**新增一个 `.ta` 永远不会改变镜像**
—— 它要成为输入，必须有某个**已在图内**的文件新增指向它的 import，而那必然改动那个文件 ⇒ 命中 (a)。
旧规则把「新增」也当过期的唯一效果：别人（agent / 测试 / 临时探针）在仓库里建一个没人 import 的 `.ta`，
下一次启动就白等一次全量重建（实测 **21–22 s**）；更糟的是**按键触发的 9p 控制面调用**（`SPC f f`）
也会撞上这一次（见下「控制面快速路径」）。
**代价（已接受）**：（删除）仍照旧过期（(b)），因为不知道它是否在图内——宁可多重一次，也不留 BLOCKER-1
那种静默；新增空目录同理不再触发（目录不进 (a)，只做过存在的集合成员）。
回归证据：`test/launcher_stale_test.sh`（沙箱假 make/tavm，零真编译）。

**控制面快速路径（HOT-3）**：`adme -9p write /ctl` / `-9p read <path>` 是 **9p 控制面**调用（内建
`SPC f f`、`SPC b b`、`SPC y`、`~/.adme/contrib/*`、agent/测试脚本全走它，路径来自 `ADME_CLI_CMD` =
本脚本）。它要的是**能跑的**镜像，不是**最新**镜像（读者是一个已在跑的编辑器实例，重启才用新镜像），
所以 launcher 在**判定之前**就分派：带 `-9p`/`--9p`/`-9p=` 旗标且第一个位置参数是 `read`/`write`
⇒ 直接 `exec tavm`，**跳过 `stale_targets()` 与 `make`**（镜像缺失时给可读错误 + rc=1）。
意义：源码变新不再被一个**按键**翻译成全量重建；重建只发生在**真启动**（`adme [file]`、`--replay` 等）。


**覆盖范围（R2-FIX2 / R2-FIX3 / G1）——镜像的「声明输入范围」，以及范围外的已知静默路径。**
编译器的真正输入是**从 identity 根出发的 import 图**；identity 自指链接
（`vendor/github.com/tiancaiamao/adme -> ../../..`）让仓根任意目录的 `.ta` 都可被 import，
所以集合取**整个仓库树**（不再只是 `app/` + `lib/`；R2-FIX2 关的正是 G1 那条）。

**在范围内 ⇒ 绝不静默跑旧镜像**：仓内**以普通文件 / 普通目录可达**的全部 `*.ta`——任意层级目录
（`app/` `lib/` `test/` `tools/` `vendor/`，乃至构建产物目录 `.build/` 本身）——**删除 / 改名 / 内容变新**
任一命中即重建（**新增**不算，见上「HOT-3」）。范围由一份 `find .` 定义，
**逐字同源**出现在 `Makefile` 的 `TA_SRCS` 与 `scripts/adme` 的 `repo_srcs()`（改一边必须同步另一边）：

```
find . \( -path ./.git -o -path ./.pge \) -prune -o \( -name '*.ta' -o -type d \) -print
```

**范围外 ⇒ 已知静默路径**（每条给成因 + 规避；**当前布局一律不命中**——源都是仓内普通目录里的普通 `.ta`）：

| # | 静默路径 | 成因 | 规避 |
|---|---|---|---|
| ① | `.ta` 经**文件符号链接**、目标是**仓外**文件 | `find -newer` 取链接**自身** mtime（`lstat`），改仓外目标内容不动链接 mtime ⇒ 内容变不触发（**增 / 删 / 改名**仍由集合命中） | **本仓现在正是这一形态**（`vendor/…/tinyactor/lib/*.ta` 46 条链到 `$(TINYACTOR)/lib/`）：内容变新由**工具链那条 `-newer`**（`find "$tree/lib" … -newer "$image"`，绝对路径、跟到真文件）兜住，换树由清单里的绝对路径兜住 ⇒ 已闭合。新加可导入 `.ta` 时仍别让它**只**指向仓外 |
| ② | `.ta` **只经符号链接目录**才可达（链接指向仓外） | `find` 默认不跟随（`-P`）⇒ 不下降该目录（见下「符号链接目录」） | 同上：源放进普通目录 |
| ③ | 源放进**仍被 `-prune` 的根的 `.git/` 或 `.pge/`** | 这两处在排除清单里 ⇒ 其下 `.ta` 不扫；而 identity 仍可导入（实测 `.git/g.ta`、`.pge/x.ta` 均 `make` rc=0，删掉即 `module not found`、rc=2） | 别把可导入源放进 `.git/` / `.pge/`；嵌套 `sub/.git`、`sub/.pge` 反而照扫 |
| ④ | **内容**变了而 **mtime 没变**（`git checkout` 回拨时间戳等） | 内容失效只信 mtime（见下「已知限制 ②」） | `touch` 该文件，或 `make -B <目标>` |

> `.build/` **已从排除清单移出**（R2-FIX3，代价 ~0）：它虽是构建产物目录，但**清单与 tmp 产物都不是 `.ta`**，
> 故把**根 `.build/`** 下的 `.ta` 纳入扫描**不会自我触发**——`.build` 自身的目录项进集合只做**路径**比对、
> **不参与任何 mtime 判定**（见下「目录条目也是集合成员」）；实测连续 8 次稳态启动 0 次重建、产物 mtime 恒定。
> 旧排除清单里的 `.build/` 已删除 ⇒ 终检 X3「放进 `.build/` 的可导入源改了不重建」这条静默路径**已闭合**。

- **目录条目也是集合成员**：目录（含**新增目录本身**）进清单 ⇒ 进得了「条目消失」核对（删了一个目录
  要重建），但不进 `-newer`：产物 `mv` 会推高它所在目录的 mtime，拿目录 mtime 判过期会与产物
  自触发（死循环）。取消「新增即过期」后，新建空目录不再触发重建（无害：目录不是编译输入）。
- **只排除两处，各有理由**（保守方向 = 宁可多重建，不可漏判）：
  - `.git/` —— VCS 对象库，**常态不存**可导入的 `.ta`（`git ls-files` / `find` 都不产出 `.ta`；若放进可导入源则与 `.pge/` 同样静默，见范围外表 ③）；
  - `.pge/` —— agent 过程产物（评审/进度/日志），无 `.ta`、不在模块命名空间（其下可导入源见范围外表 ③）。
  `.build/` **不再排除**（理由见上框）。
- **`-prune` 是根相对路径**：`-path ./.git` / `-path ./.pge` 只精确匹配**根**下那两处；**嵌套**的
  `sub/.git`、`sub/.pge`、`sub/.build` **不剪**、照常扫描（方向 = 多扫，保守安全，不是漏判）；
  隐藏目录（如 `sub/.hidden/`）同理照扫（未声明排除「所有隐藏目录」）。
- **符号链接目录**（`find` 默认不跟随，等价 `-P`）：**只经**符号链接目录才能到达的 `.ta` **不在**集合里
  （如把 `app/sub` 换成指向仓外的链接）。这是**已披露限制**、不静默。当前布局无此情形：唯一的目录链接
  `vendor/…/adme -> ../../..` 指向**本仓自己**（其下内容已被正常扫描，无漏），
  `vendor/…/tinyactor/lib/<mod>.ta` 是 `make vendor` 生成的**文件**链接（`-name '*.ta'` 照样命中、按链接名入清单；
  目标在仓外，但内容变新由工具链那条 `-newer` 命中，见上表 ①）。
  不跟随的另一面：自指链接**不会**把 `find` 拖进无限环（`find -L` 会）。
- **`.dSYM` 剪枝**：递归 `$tree/lib` 时 `-prune` 掉 `*.dSYM`（与 `.git`）。`*.dSYM` 是工具链自测产出的
  DWARF 调试包体，**绝不可能是 `.ta`**；本 checkout `lib/` 下有 29 个，不剪则同一 find 从 ~1.0 ms 涨到 ~4.6 ms
  （一次，×2 find 就吃掉预算）。
- **`test/` 保留、不排除**：将来某个 app 模块可以 `import "…:test/x"`（identity 形态下 `test/` 与 `app/` 同级、
  都在命名空间内），排除它等于留一个静默漏判口子。代价：`touch test/…` 会触发一次**保守**重建（实测接受）；
  **新增** `test/*.ta`（探针/临时测试）不再触发（HOT-3）—— 实测现场就是别人在 `test/` 里反复增删探针。
- **成本（同机同负载，R2-FIX → R2-FIX2 的 A/B，每次 find 取 200 次均值）**：本仓 find `app lib`(0.90 ms) →
  `仓库树 .ta+目录`(1.13 ms)，工具链 find 顶层(0.95 ms) → 递归剪枝(1.00 ms)：每次启动多花 **≈0.3 ms**；
  端到端稳态 median **18.4–18.5 ms**（≤25 ms 门槛，n=15×2 轮，min 18.1 / max 19.9；同机同负载口径，
  数字随机器负载浮动）。集合清单 57 行 → **101 行**（+33 仓内 `*.ta` 全量、**+14** 目录条目〔含根 `.`
  及 R2-FIX3 起新增的 `./.build`〕、+51 工具链 `*.ta` 递归、+3 工具链本体/种子）。
  **单根契约改造后的同一口径复核（本轮，本机）**：清单 **156 行** = 仓内 `*.ta` 82 + `./vendor` 下 51
  （46 条 `vendor/…/tinyactor/lib/*.ta` 文件链接 + 5 个目录条目：`vendor`、`github.com`、`tiancaiamao`、
  `tinyactor`、`…/lib`）+ 工具链绝对路径 23；稳态 median **22.8 ms**（`--virtual`，n=21，min 22.4 /
  max 24.2），同批裸跑 `tavm -q` median **7.5 ms** ⇒ 启动器开销 ≈15.3 ms（R2-FIX2 轮同批是 13.8 ms 差值）。
  两轮的绝对值不可横比（机器负载/系统版本不同：本轮裸 `tavm` 本身就 7.5 ms，而那轮 4.6 ms），
  可比的是**量级**与门槛：仍远低于 ≤25 ms。

依赖集合的实际取值（**两端写的一致**：Makefile prerequisite ↔ `stale_targets()`）：

| 产物 | 判为过期当且仅当 |
|---|---|
| `app/main.tabc` | 产物缺失；或**集合清单**与当前 `image_srcs()` 不同（**仓库树内任意目录**递归 `*.ta` + **目录条目**、`$TINYACTOR/{tavm,tinyactor}`、`$TINYACTOR/lib/bootstrap.tabc`、`$TINYACTOR/lib` 递归 `*.ta`〔剪 `.dSYM`〕任一增/删/改名）；或上述路径任一 `-newer app/main.tabc` |
| `lib/<mod>.<ext>` | 产物缺失；或 `src/<mod>.c` / `$TINYACTOR/{ta.h,ta_inline.h}` 缺一个（⇒ 可读错误，见下）；或 `src/`、`$TINYACTOR/` 目录项变化；或三个输入文件任一 `-newer lib/<mod>.<ext>`。镜像**不**参与：见下 |

- **为什么判定权在 launcher**：见上面 (a)（秒级 mtime）与 (b)（集合）。另一个独立原因：GNU make 对
  「匹配到的隐式规则的 prerequisite 不存在」会给 **rc=0** 的 `Nothing to be done for 'lib/term.dylib'`
  （实测：`rm src/term.c; make lib/term.dylib`）—— 这种措辞不能当失败用，所以 launcher 在调 make
  **之前**先查库输入是否齐全，缺了就直接 `adme: build input missing: src/term.c — cannot rebuild lib/term.dylib`，rc=1。
- **绝不静默跑旧镜像（限定「覆盖范围内」的输入；范围外见上表）**：内容变新（`find -newer`，只认清单内）或清单条目消失（逐条核对）或工具链集合变（换树）任一命中
  ⇒ 重建**成功**才 `exec`；重建**失败** ⇒ 旧产物原地不动 + 可读错误 + 非零 rc；重建后再复查一次，
  仍过期则报错退出（不启动）。回归证据：`rm app/buffer.ta`（无更晚输入）与 `rm app/buffer.ta; touch app/main.ta`
  两条都走到 `module not found: …:app/buffer` → `make: bytecode image build failed; app/main.tabc left untouched`
  → `adme: rebuild failed (…)`，两条 rc=1、镜像 sha 不变；`mv app/buffer.ta app/buffer.ta.x`（改名）、
  `rm lib/text.ta`（删库声明真源）同路。**G1（R2-FIX2）**：仓根**任意**目录的 `.ta` 也不例外 ——
  `tools/probe.ta` 内容变新、删/改名都被判过期并重建（证据见「覆盖范围」）；**新增**不再触发（HOT-3）。
- **原子写**：三个产物都先写 `*.tmp.<pid>.<ext>` 再 `mv -f`；**清单在镜像 mv 之后**才落盘——顺序刻意：
  中途死掉/被 kill 只会让下次启动多重建一次（安全方向），不会出现「清单新、镜像旧」。中断/并发不会留下半写产物。
- **`src/*.c` 变新不重编镜像**（已实测）：镜像里只有字节码，C 调用是运行期按名字 `dlopen lib/<mod>.<ext>`
  解析的；只重编该模块的库，镜像 mtime 不动，行为立即生效。所以两个库与镜像的过期判定互相独立。
- **缺 C 模块库 ≠ 过期**：`scripts/adme` 先按 L1 给可读错误 + 非零 rc
  （`adme: C module library missing: lib/text.dylib (run make in <repo>)`），**不**自动重建 —— 冷启动的正路是 `make`
  （正是 `test/smoke_no_dylib.sh` 断言的语义，它的第 2 段用**临时安装根**制造「宿主旁缺库」那个
    更贴近运行期的事实）；镜像缺失或过期则会自动重建。这里说的是**仓库产物**缺；**宿主旁那份安装
  副本**缺/旧则是相反的（自动装回，见下面「C 函数的运行期查找名」那条）。
- **已知限制**：① 产物是本机本 checkout 的，跨机器/跨 checkout/换 tavm 架构不可复用
  （mtime/清单只保证本树一致，不保证字节码格式/ABI 兼容）→ 换地方 `make clean && make`；
  ② **内容**失效靠 mtime：内容变了而 mtime 未变（如 `git checkout` 带回旧时间戳）看不见 → `touch` 它或 `make -B <目标>`。
  **集合**失效不靠 mtime（清单是纯路径比对），所以增/删/改名在上面这个场景里仍然命中（R2-FIX 补的正是这条）。
  **反方向安全**：输入 mtime **晚于**产物（如未来时间戳）⇒ 每次启动都判过期、反复重建——方向是「多重建」、**不静默**，
  且非 `.build` 特有（任何普通目录里的 `.ta` 同理）；
  ③ `$TINYACTOR/lib` **递归** `*.ta`（剪 `*.dSYM`，理由见「覆盖范围」）。本 checkout：顶层 41 个 stdlib 模块
  + `lib/bootstrap/` 10 个内核源文件 = 51 个，**全进**集合（R2-FIX2 由「只扫顶层」放宽为递归）；
  ④ 编译器的**内核源**（`lib/bootstrap/*.ta`，含 `driver.ta`）因此也**进了**集合（③ 递归的副产品）：改它们会触发一次
  **保守**重建 —— 镜像其实不受它们直接影响（它们只在种子 `lib/bootstrap.tabc` 被重编后才影响编译结果），而重编种子
  本身会让 `bootstrap.tabc` 变新 ⇒ 那条失效路径本就命中。方向仍「宁多勿漏」，代价只是「改了内核源但没重编种子」时多重建一次；
  启动路径**不去写**只读工具链 checkout（失效机制：`tinyactor` CLI `ensure_tavm_driver` 只按 `lib/bootstrap/driver.ta`
  自动重建种子、内核模块改了要 `make bootstrap`——引用源文件注释与 `DRIVER_DEPS`）。
  ⑤ 集合清单用 `find` 的**目录序**，刻意不排序（省一次 `sort` 进程）：同一集合被重排（例如 `rm` 后重放同名文件）
  会表现为一次多余的**保守重建**，不会漏判；要彻底消除就给两端都加 `sort`（+1 次进程）。
  ⑥ 工具链侧（只读 checkout）的**增**由 `-newer` 命中（新文件 mtime 必然更新）、**删/改名**由清单比对命中。
  实测（工具链副本 `/tmp/tc-copy`，真实 checkout 不动）：`rm /tmp/tc-copy/lib/str.ta` ⇒ 57 行清单少一行（R2-FIX 基线 57 行；R2-FIX3 起为 101 行）
  ⇒ 判过期 ⇒ 重建 ⇒ `module not found: str.ta` + `make: … left untouched` + rc=1、镜像 sha 不变；
  `: > /tmp/tc-copy/lib/r3new.ta`（无 import 的新模块）⇒ 判过期 ⇒ 重建成功、镜像字节相同、清单里出现它。
  但「工具链被删坏」（如 `$TINYACTOR/tavm` 没了）launcher 直接 `adme: runtime not found`（rc=1），不去重建 ——
  只读 checkout 的破坏性改动不是我们要救的场景。
  ⑦ 每次启动的依赖探测 = 5 次 `find -newer` + 2 次集合 `find` + 1 次读清单（共 8 次进程；R2 是 5 次，即 +3 次进程 /
  **+3.2–3.5 ms**，同机同负载 A/B 实测）。R2-FIX2 只把那次集合 `find` 的**范围**放宽到整个仓库树（见「覆盖范围」），
  **进程数不变**、`find` 本身只贵 ~0.3 ms，故 8 与本条净花销都不变；
  `make` 侧多了对本仓 `scripts/adme --print-image-srcs` 的一次调用（该文件入库 755）——刻意复用启动核对的那份函数，不留第二份实现。
  ⑧ SIGINT 恰好落在 `mv` 前后时可能看到一行 `mv: rename … No such file or directory` + `make: *** Error 1`
  （仅噪声：产物完好、无 `*.tmp*` 残留、无半写产物，下次启动照样重建）。

**模块引用规则（单根契约）。**

契约文本在 tinyactor `docs/modules.md`：`import` 只有一种写法 `<树名>:<树内路径>`，
落点恒 `<根>/vendor/<树名>/<路径>.ta`，**根 = 入口文件向上第一个含 `vendor/` 的祖先**，
候选只有这一条；没有裸名、没有相对路径、没有搜索顺序、没有第二根。**写出的名字就是
单元身份**（同一个文件不会有第二个名字）。本仓的三种引用形态：

- **自家纯 TA 模块走 identity**：`import "github.com/tiancaiamao/adme:app/<mod>"` →
  `<根>/vendor/github.com/tiancaiamao/adme/app/<mod>.ta`，靠**入库的**自指链接
  `vendor/github.com/tiancaiamao/adme -> ../../..` 指回本仓；`lib/*.ta`、`test/*.ta`
  同形（`…adme:lib/…`、`…adme:test/…`）。解析是字符串拼接 + 一次 `file.read`：
  不读 `$PWD`、不看环境变量。
- **工具链标准库写全名**：`import "tinyactor:lib/str"`（契约把
  工具链也当一棵普通树；`str` / `list` / `os` 这种裸名写法已从契约里删掉，卫生检查
  直接 `error: invalid module name`）。这棵树是 **make 产物、不入库**：`make vendor`
  按 `tinyactor.deps` 建 `vendor/tinyactor -> ../.build/tinyactor-view`，而派生树把
  `$(TINYACTOR)/lib/*.ta` **全量**链到 `.build/tinyactor-view/lib/`。不逐个列举是
  刻意的——`str` 的传递依赖（`dict` / `strconv` / …）不必本仓维护，工具链新增模块自动
  可用。不入库的理由：链接目标随 `$(TINYACTOR)` 变，入库就会在换工具链后静默指错
  （过期判定：清单里已有工具链**绝对**路径，"换了树"必表现为清单不同 ⇒ 重建并重链，
  `make vendor` 只在目标真的变了才 `ln -sfn`，稳态零写）。
- **树名只有一个拼法**：`tinyactor:lib/str` 与 `github.com/tiancaiamao/tinyactor:lib/str`
  指向同一份源码时是**两个身份**（前缀不同），混用会一次炸出上百个 E0004（实测 589）。
  工具链源码自己的 `import "tinyactor:lib/option"` 已经把树名钉死成 `tinyactor`，
  所以全仓一律写它。
- **两个 C 模块（`text` / `term`）写成 `tinyactor:lib/{text,term}`**，
  由 `make vendor` 把这两个落点**覆盖**指回本仓 `lib/{text,term}.ta`。这不是偏好，
  是工具链当前唯一的可用拼写：
  1. `lib/text.ta` 里 `external fn` 的拼写（`text.new` …）必须和运行期 C 注册表**逐字
     相同**——`find_cfunc_autoload` 取名字里第一个 `.` 之前那段去
     `dlopen("lib/<mod>.<ext>")`（macOS `dylib` / Linux `so`，位置固定为**宿主可执行文件
     旁边**的 `lib/`，`host_module_path`，docs/c-module.md §6.2——上游 #653 删掉了 cwd
     优先查找），所以 C 模块名 **就是** `text`。
  2. 引用头在 lowered 产物里被 mangle 成 `qual_prefix(名字)`（含 `: / .` 就压成
     `末段~<hash>`），**唯一例外是 `SELF_IDENTITY` 树的 `lib/` 之下**——只有那里前缀
     保持 verbatim，才与 `external fn` 的拼写对齐。第三方树名下不成立：写成
     `…adme:lib/text`，引用被改写成 `text~<hash>.new`，而声明仍是 verbatim 的
     `text.new` ⇒ `[E0004] module 'text~<hash>' has no export 'new'`（实测 rc=1；
     `as text` 别名救不了——别名只给文件本地短名，不改内部前缀；风险行见 §8 R5）。
  3. 于是「写出名」与「文件归属」在本仓不一致：这两个模块的文件在本仓 `lib/`，写出名
     却挂在工具链树下。**每个声明文件头部都点名了这件事**，别当笔误改。也正因为这条
     覆盖，工具链那棵树不能直接指 `$(TINYACTOR)`，得先摊成 `.build/tinyactor-view`。
  ⇒ **跟进项**（tinyactor issue #433）：让「只含 `external fn` 的声明单元」免 mangle
  （前缀 = 声明的模块名）后，本仓就能把两处 `tinyactor:lib/{text,term}` 改回
  `github.com/tiancaiamao/adme:lib/{text,term}`，删掉派生树那一层。
- **C 函数的运行期查找名不受引用形态影响**：仍 `dlopen("lib/text.<ext>")` /
    `dlopen("lib/term.<ext>")`，但**查找位置不再是 cwd**：上游 #653 之后只看宿主
    可执行文件旁边的 `lib/<mod>.<ext>`（`host_module_path`，唯一位置，没有 `TA_*_PATH`
    之类的搜索路径）。仓库里的 `lib/<mod>.<ext>` 只是**产物**，本仓那 5 个 C 模块
    （`MODS := text term unixsock ts outq`）必须**装到 `$(TINYACTOR)/lib/`**：`make` 装
    （Makefile 的 `INSTALL_LIB` 片段，两个调用点共用：`$(INSTALLED_LIBS)` 真实文件目标 +
    库 recipe 尾部；内容相同不动、先写同目录临时名再 `mv`），`scripts/adme` 只**判**
    （stale_targets (d)：安装副本缺了/与仓库产物不逐字节相同 ⇒ 过期 ⇒ `make -B` 顺手装回去）。
    `scripts/adme` 仍让 **VM 的真实 cwd = 仓根**，但理由只剩 `app/main.tabc` 的相对路径与
    编译半程，与 dylib 无关。
  用户侧的“工作目录”另由 launcher 导出 `ADME_CWD`（调用方物理 cwd）：CLI 相对
  路径、9p `open <path>`、plumber 解析、tmux popup /
  new-window 一律按它解析或启动。直接
  `tinyactor run`（无 `ADME_CWD`）保持旧语义。**`@`/`|`/`<`/`>`/`!` 的 shell 子进程例外**
    （acme 语义，cwd 跟随焦点 buffer）：文件 buffer ⇒ 该文件所在目录，目录视图 ⇒ 所列
  目录本身，无路径 buffer ⇒ 回退调用方 cwd（实现为**协议字段而非脚本前缀**：`ExecReq`
  /`ExecReqIn` 各带一个 `wd` 字段，editor 在请求入队时用 `open_base_dir` 钉死——排队中的
  任务保持它被输入时的目录；脚本字节保持逐字等于选区，单测才能钉住 `<dest|len|script>`。
  exec actor 侧 `cwd_prefix(wd)`：`wd` 非空用它，空则回退 `ADME_CWD`，再回退进程 cwd）。
- **`test/*.ta` 符号链接已全部删除**（A1 时代为旧「按导入方目录搜索」准备，契约下
  没有对应路径）：`test/*.ta` 直接写全名导入 `app/*.ta`，一个文件一个单元名，
  `--emit-kl` 里不再出现同一模块的两份（`buffer$…` 与 `buffer~<hash>$…`）——
  §8 R9 记录的那个隐患随链接一起消失。


### 4.7 里程碑（每级都有可用屏幕）

| 里程碑 | 内容 | 验收线 |
|---|---|---|
| **M0 竖切** | 单窗；open/edit/save；NORMAL/INSERT **封闭键位清单（§5.1，清单外一律 backlog）**；基础 `u`（undo；redo 见 M1.5 U1）；`:` `/` 命令行 + 单行消息/错误显示；文件 I/O 语义（§4.8）；VirtualTerm+golden+replay 骨架；dylib 启动自检；poller 外部 fd 核实（D3） | 已确认：单手键盘完成 打开→编辑→保存，`:w/:q/:/搜索` 全可用，KB 级文件无卡顿。行数预估 **~1600-2400 TA + ~350 C**（±2×，原估偏乐观，审查 L4）。内部三步：①开屏+按键上屏 → ②编辑+保存+undo → ③`:`/`/`+debug 设施收口 |
| **M1 Execute 竖切（= G1 最小闭环）** | ①**exec actor**（**唯一** actor + **spawn 串行** —— 并发 spawn 有真实数据竞争（实测会串/丢数据）；`sh -c`；stdout 经 `net.read` + VM poller **非阻塞流式**读入，绝不阻塞 editor；**必须先 drain 到 `'eof` 再 `wait`**（反序丢输出 + 污染退出码）；语义与实测见 §4.7.1/§4.7.2）②**`+output` buffer**（per-dir、**追加**、`dirty=false`、`:w` 拒绝并提示）③**dot 选区**（`Cur|Range` + charwise/linewise **粒度标记**；选择键 `v`/`V`/`*` 与动作键**正交**，渲染层反显）④**`@` ExecuteDot**（**执行 dot 选中的内容**；裸光标 = no-op + 状态提示，**不隐式扩行/扩词**；整段当**一个** `sh -c` 脚本，不逐行；§4.7.1/§4.7.3）⑤**`\|`**（dot 喂给命令 stdin，**stdout 替换 dot**）⑥**布局 A：上下两窗**（编辑窗/输出窗）+ **leader 键基建**（`space` 前缀，§5.1）+ `SPC w w`/`SPC w k`/`SPC w j` 焦点切换 ⑦多 buffer 切换（`+output` 与文件 buffer 并存所必需）；stderr 归处见 §4.7.2 | 真 pty 闭环：输入 `echo hi` → `V`（选整行）→ `@` → `+output` 出现 `hi`（**流式**，非退出后一次性）；`\|tr a-z A-Z` 原地替换选区；对 `+output` 里的行再 `@`；**`SPC w w` 在两窗间切焦点，按键作用于焦点窗**；`adme --virtual --replay test/replay/m1-exec.jsonl` 全帧一致；`make test_exec_*` 全绿 |
| **M1.5 vim 长尾（插入式，非里程碑）** | ~~redo~~（**U1 已落**：`ctrl+r` + 脏标记 txn-id 判据，§4.3）；`? N` `yy A`；命令行扩充；yank→系统剪贴板（OSC 52 / pbcopy 兜底，审查 M8） | 用户日常**先用到谁就先做谁**（2026-10-18 定调：按键绑定不是关键） |
| **M2 可组合与结构化编辑** | `s///`；**sam 地址文法 + `a/i/d/p`**（地址 + 动词，dot 选区是其特例；「结构化编辑的基础」，用户 2026-10-18 同意后挪）；`\|`/`<`/`>` 三向补齐（acme §4.7.1）；tag 行；多窗/列完善（任意分列、resize） | 结构化编辑成立：地址 + 动词驱动文本；tag 行可点/可执行 |
| **M3 可编程（9p）** | fs actor（unix socket 9p：ctl/body/addr/data/event/rdsel/wrsel 子集）；`adme -9p` CLI；**把 M1 的 exec 协议按 `ExecuteBody`/`ExecuteScratch` 形状暴露到 9p**（§4.7.1「执行协议与 9p 同形」）；plumb 式规则 actor；**9p wire 层测试：TA 侧 fake client + golden 报文序列进常规测试套件（审查 M11——旧死因 3「协议层零测试」的直接对策）** | 外部脚本可驱动编辑器（含：**外部客户端替编辑器执行 dot**）+ 9p golden 测试全绿 |
| **M3.5 基础打磨**（用户 2026-11-18 定优先级：先把手感与「buffer 里跑命令」打磨到能用，plumb/9p 后续） | ①**行号列**（每窗左侧一列，宽度随总行数而定，默认开；列宽在**行构造时**进绝对列换算，与 §6 的样式 run 同一套）②**水平滚动**（仍不软换行；视口多一个左偏移 `lft`，光标越界即跟随，`0` 归零；§4.8）③**`e` 词尾**（§5.1 R3；与 `w`/`b` 共用同一份字符分类）④`$`/`l` 在超宽行的落点与视口跟随（§4.8）⑤两个执行链路 bug：**同一 buffer 第二次 `*`+`@` 无输出**、**新窗出现后 `v` 选区/光标与真实位置偏移** ⑥`+output` 保持只读（用户 2026-11-18 裁定 A，§4.7.1）+ 新增 **`:w <path>` 导出**（只读窗/无名字 buffer 唯一写出路径）⑦`+output` 容量上限（最新 20,000 行 / 2 MiB，丢头按行边界 + 一条一次性标记行）+ **`:oclear`**（清内容与 undo 历史），§4.7.1 | 真 pty：80 列终端打开 200 字符单行，一路 `l` 到行尾每帧新内容都可见（不是停在屏幕右缘）；行号列与文本首列对齐（含 CJK 宽行）；同一 buffer 连续两次 `ls` + `*` + `@` **两次都出结果**；新窗出现后 `v` 的反显区间 = 实际选区字节区间；`+output` 上 `:w /tmp/x` 能落盘且 buffer 仍 `dirty=false`；`make test` 全绿 + `e`/行号/水平滚动新增 case |
| **M3.6 工具链迁移（独立成期）** | **M3.5 一绿就开工**（用户 2026-11-18 裁定：先打磨完再做迁移）。把 `toolchain.pin` 从 `64d1a4e` 升到当时的 `origin/main`。度量已做（内部评审记录）：pin 之后**紧邻第一个** 提交就构建红（bisect `first bad = 22e7924`）⇒ 没有中间安全点；`4c7ad5f` 全量 **564 条 E 错误**（E0004 401 / E0001 128 / E0005 32 / 其它 3，命中 14 模块 ~11k 行）。四类工作：A 裸构造名加模块前缀（机械、可脚本）；B 类型语义收紧（逐函数）；C 穷尽性 match（逐处）；D/E `external fn` 类型收紧、DOWN 改 `lib/down.ta` 声明 ADT、`.kl` 点对删除 + named records。**迁移只能走 `make ta-pin`**（手改 `toolchain.pin` = 伪造证据）；不允许改测试口径去凑绿 | 迁移后：`toolchain.pin` 由 `make ta-pin` 写入且 `make ta-check` PASS；`make test` 案数与迁移前**逐项对照**（新红 0、`known_red.txt` 内容不动）；金标 13/13 逐字节不变（语言迁移不得改变显示行为）；`test/tty_*` 真 pty 全绿；`make test_bench` 数字不劣于迁移前（不含既有 over-budget 项） |
| **M4 语法高亮（tree-sitter）** | **直连 libtree-sitter**（`external fn` 到 `ts_parser_*`/`ts_query_*`/`ts_node_*`/`ts_tree_*` 子集）+ 按扩展名加载 `tree_sitter_<lang>` 动态库 + `highlights.scm` 查询 ⇒ 颜色 run；查询/grammar 缺失或 dlopen 失败 ⇒ 该语言不高亮、不崩（用户 2026-11-29 裁定取消 regex 兜底：没有 grammar 无从兜底，§4.7.13）；**不做**自写 tokenizer；CJK 长尾（组合字符/ZWJ emoji——基础 wcwidth 已在 M0/M1 必达，审查 M9）；config（键位重映射/主题）。**mouse 非目标**（历史里程碑范围；`K` look/plumb 已在 B3-3 落地，§4.7.16；session dump 仍推迟） | 打开 `.ta`/`.rs`/`.md` 三种文件，颜色 run 与对应 `highlights.scm` 命中一致；删掉某语言的 grammar ⇒ 该语言不高亮但编辑/保存不崩（regex 兜底已取消）；`make test` 全绿且 `--bench` 按键延迟无回归 |

### 4.7.1 「执行」在 acme / ad 里的参照语义（M1 的直接依据）

两个参照物都把「执行」定义成**一个把编辑器文本/选区接到 shell 上的协议**，分歧只在**输出回哪里**。

**acme（edwood 为 Go 移植，源码 `~/project/edwood`）—— tag 命令首字符决定三向：**

| tag 命令 | stdin | stdout | stderr |
|---|---|---|---|
| `\|cmd` | 窗口 `rdsel`（= dot/选区） | 窗口 `wrsel` ⇒ **替换选区（原地）** | `cons` ⇒ `{dir}/+Errors` |
| `<cmd` | — | 窗口 `wrsel` ⇒ **插入到选区处** | `cons` |
| `>cmd` | `rdsel` | `cons`（丢弃） | `cons` |
| 无前三者（如 `date`） | — | `cons` | `cons` |
| `Edit = cmd` | — | `{winid}/editout` | — |

证据：`exec.go:888-1000`（`runproc` 的 `pipechar` 分支 + `rdsel`/`wrsel`/`cons` 打开）；`util.go:60-105`（`{dir}/+Errors` 惰性创建、**追加到最后一列尾部**）；`dat.go:104`。

**ad（Rust，`~/project/ad`）—— `@` ExecuteDot = 「9p 事件优先，内置兜底」：**

1. `default_execute_dot`（`src/editor/actions.rs:861`）：展开 dot → `notify_execute` 把 `ExecuteBody`/`ExecuteScratch` **事件写进 9p event 文件**（`src/fsys/event.rs:71-94`）。有客户端在听 ⇒ **外部客户端**执行、把输出写回 `wrsel`/`body`（**原地**；`Req::ExecuteInBuffer`，`event.rs:148-150`）。
2. 没人听时兜底：先当 ad 命令解析，否则 `run_shell_cmd`（`actions.rs:1028`）→ `system.rs:276` spawn `sh -c`，**stdout 与 stderr 各起一线程按行流式**（`send_lines`，`system.rs:297`）→ `AppendToOutputBuffer` → **`{dir}/+output`**（`buffer/buffers.rs:360`、`buffer/mod.rs:55/267`：`DEFAULT_OUTPUT_BUFFER="+output"`、`dirty=false`、**追加**）。该 buffer 不可见时 `show_buffer_in_new_window`（`ui/layout.rs:931`：单列 ⇒ 右侧**新列**；多列 ⇒ **末列尾部**）。

**我们的裁决（M1）**：

- **目的地两种**（与 acme 同构）：`@` ⇒ 进 `+output`（**新窗**）；`|` ⇒ **原地替换 dot**。
- **`+output` = per-dir、追加、`dirty=false`、`:w` 拒绝**，命名照 ad（不叫 `+Errors`，理由见 §4.7.2）。
- **布局 A（用户 2026-10-18 选定）**：上下两窗 + 焦点切换键。acme 的 `+Errors`（末列尾部）与 ad 的 `+output`（新列）都是**开新窗**，与 A 同向；选上下而非左右是终端宽度所迫（代码行比 acme 的文本行更长）。
- **T4 裁决（`<` / `>` / `:|`）见 §4.7.7**（表格、argv 参数化、选区回退、CRLF/stdin 两条数据面裁决都在那一节；与本节 `@`/`|` 的目的地表连起来读）。
- **`|`/`<`/`>` 三向里 M1 只做 `@` + `|`**：`>`（纯副作用）与 `<`（插入而非替换）差别细，等选区模型稳了再分（M2）。
- **dot 选中的内容**交给 `sh -c`（多行 = 一个脚本，**不逐行拆**）：`|`/`>`/`&&`/跨行 pipeline/`for`·`if` 全可用——这是 G1 的核心用例。**措辞按用户 2026-10-18 定名：执行的是「选中的内容」（dot），不是「整段」也不是「行」**；选行是独立操作（§4.7.3 的 `V`），空选区 = no-op。逐行是早期草案措辞，与两个参照物都不符（ad 的 `@` 走 `prepare_command`（`system.rs:207`）**按空白拆分后 exec 首词、无 shell**，连单行 pipeline 都跑不了；acme 的 tag 命令走 shell、是选中内容语义），且逐行是它的真子集 ⇒ 取超集。dot/选区怎么来见 §4.7.3。
- **执行协议与 9p 同形**：内部消息按 `ExecuteBody`/`ExecuteScratch` 的形状定义（谁执行、输出回哪里是消息字段）。M3 只是把同一组消息暴露到 9p —— 这是 ad 的做法，也让「外部客户端替编辑器执行 dot」不需要重写执行路径。

### 4.7.2 stderr 归哪里（裁决 + tinyactor 现状约束）

参照物的做法不同，且**不是随意选的**：

- **acme**：`|`/`<` 的 stdout 已占 `wrsel`（原地），stderr **必须另找地方** ⇒ `cons` ⇒ `{dir}/+Errors`。「`+Errors` 的必要性来自原地替换这个模式」。
- **ad**：`@` 的 stdout 是**追加**而非替换，于是干脆 **stdout + stderr 合并**进同一个 `{dir}/+output`（`system.rs` 两线程都 `send_lines` 到同一 buffer；`run_command_blocking` 先 `stdout.push_str(&stderr)`）。

**我们的规则（一条判据覆盖两种目的地）：**

- `@`（追加模式）：**stdout + stderr 都进 `+output`**（合并，ad 式 —— 一个窗里完成「读错误 → 改命令 → 再 `@`」）。
- `|`（原地替换模式）：**stdout 替换 dot，stderr 进 `+output`**（acme 式 —— 绝不把错误信息插进正文）。

⇒ **M1 不需要两个 buffer**：`+output` 兼作 acme 的 `cons`/`+Errors`。将来若要严格对齐 acme（stderr 单列 `+Errors`），只换规则里的目的地，**协议不变**。

**`@` 无超时，`|` 的 10s 不变（用户裁决，2026-11-05）**：`@` 不设截止，长命令一直占着 exec actor
（期间 `|`/`@` 排队）——这是**设计语义**（对齐 ad 的 `run_command_blocking`：后端被占是后端的
职责，不是编辑器的缺陷），不是漏掉的超时；只有 `|` 承诺 10s 截止与 `exec: timeout`（§4.7.1）。

**`+output` 是只读暂存窗（M1.5 U2 落地，用户裁决 2026-11-05）**：`+output` 的内容**只来自执行**
（`@` 追加、`|` 的 stderr），用户不能往里打字——`i` `a` `o` `c` `d` `x` `p` `|` 与任何会在 INSERT 里
写字节的键**一律拒绝**，状态行提示「`+output` 是只读暂存窗」，正文一个字节不动。拒绝画**一帧**
（看不见的拒绝等于另一种静默丢字）；同一条提示已在消息行上时，重复拒绝画 **0 帧**。
**例外：`u` / `ctrl+r` 允许**——它们重放 buffer 已有的 op，不产生新字节，而且是 U1「每次执行 = 一个
undo 片段」（`settle_outs`）在 UI 上**唯一**可达的路径（一次长跑之后能退回上一段输出）。
只读化同时拔掉了「可编辑但不计 `dirty`」这条丢字路径（`+output` 从不进 `any_file_dirty`，
`:w` 早已拒绝），因此 `dirty` / 退出路径的判据一个字都不用改。

**2026-11-18 复核（用户提问「为什么 `+output` 是只读暂存窗？别的编辑器也这样吗？」→ 裁定 A：保持只读）**：

- 对比参照：**acme** 的 `+Errors` 类窗口其实**可写** —— 因为 acme 每个窗口都有名字、tag 里有 `Put`，
  「可写」不会产生「改了却存不了」的状态；**ad** 无 shell，不适用。本仓没有「每窗皆有名字」的前置，
  可写就会重新掉进那个丢字坑。
- 只读带来一个真缺口：**想要输出内容就没路可走**（不可能 `p` 到别处再存）。
  对策（本裁定新增）：**`:w <path>` 导出** —— 把焦点 buffer 的字节写到任意路径（只读/无名字 buffer
  唯一的写出路径），一次性、**不改 buffer 的单据状态**（`dirty`/`path` 不变，`+output` 仍是 `+output`），
  写失败（权限/目录不存在）一律**报错且零副作用**（同 §4.8 `:w` 的口径）。关窗仍走既有 `SPC w c`。

**2026-11-24 复核（用户裁决 B：`+output` 改为可编辑，推翻 11-05 的只读与 11-18 的裁定 A）**：

- 动因：G1 的闭环是「跑命令 → 看输出 → **对结果再选、再执行**」。只读挡住了其中最自然的一步——
  在 `+output` 里直接修一修结果文本（删噪声行、改参数）再 `@`。既然选区/`@`/motions/`u` 在
  `+output` 上早已 live，把「编辑」也放开是同一逻辑的补全。
- 拆除面：NORMAL 文本变更键（d/x/i/a/o/c/p/`.`/I/A/O）、INSERT 打字、bracketed paste、
  `:` 地址动词 d/a/i/s/`<` —— 全部走与文件窗相同的通用路径（BInsert/BDelete 进 +output 自己的
  buffer actor，undo 沿用 settle_outs 的分段账）。
- **账目边界不动**：`+output` 仍是派生内容——`any_file_dirty` 只数文件窗，编辑不阻塞退出；
  `:w`（无路径）仍拒绝；`:w <path>` 导出仍是唯一落盘路径。用户编辑的可挽回性由 undo
  （含 run 输出与手编混在同一分段账里）与导出兜底。
- 追加语义不受影响：`@`/`|` 的输出仍是**尾追**（含容量上限的丢头），不会覆盖用户已有编辑。

**`+output` 容量上限与 `:oclear`（2026-11-20 裁定，M3.5-D 收尾）**：

- **动因**：G1 的用法本身就是「跑会喷东西的命令」（`find /`、`yes`、`cat 大文件`）。只读 + 无限追加
  ⇒ 两个无界：文本存储无界，**undo 日志也无界**（每次执行 settle 成一个片段）。不设上限，
  live-in-editor 的第一小时就会把内存吃光。
- **上限**：保留**最新 20,000 行 / 2 MiB，先到者为准**（任一到达即开始丢头部）。丢头**必须按行边界**
  （不留半行残片），**尾部逐字节保留** —— 跟随语义（`top` 保持、`G` reattach）与「追加只影响
  末尾」的判据一个字都不用改。
- **标记行**：丢过头部之后，在内容最前面留**一条**一次性标记（如 `[adme: 早期输出已丢弃]`，
  只存在一条，不随每次丢弃累加/改写）。它的作用只是「让你知道上面缺了东西」，不试图精确计数
  —— 精确计数会让每次丢弃都改动头部、破坏「追加只动尾部」这条不变量。
- **`:oclear`**：清空 `+output` 的**内容与它的 undo 历史**。清 undo 是必须的：否则一次 `u`
  就能把刚丢掉的 2 MiB 拉回来，上限等于没有。它与 U1「每次执行 = 一个 undo 片段」不冲突
  —— `:oclear` 是用户显式丢弃，不是编辑。它**不**关窗、不动 `path`/`dirty`、不动外部的
  exec 子进程（那是 `:kill`，§4.7.4）。

**峰值内存口径（B3-4）**：内容上限管的是「留多少行」，峰值 RSS 管的是「为搬运这些字节
临时吃进多少」。实测账：`test/output_gc_probe.ta` 把 REAL exec 的每 chunk 收下即丢，
修前 100k/200k/400k/800k 行的最小 actor arena 依次为 1/2/4/8 MiB；1M 行
（6,888,900 B / 1,682 chunk）在 4 MiB cap 下 `heap=4015 KiB, stack=79872 B` 仍 fatal
⇒ **每 chunk 约 4.2 KiB 常驻**（一个 4096 B 串 + 约 64 B 调用帧）。根因是 `drain` 的
`str.length(s) + drain(...)` 把每个 chunk 挂在 exec 栈上直到 EOF，不是 buffer/mirror。
改成尾递归累加器后，同探针 100k–1M 的最小 arena **恒为 128 KiB**。
第二笔账在 editor：`enqueue` 用 `list.append` 每来一个事件复制整条队列，N=2500×4 KiB
在 16 MiB 预编译镜像下 fatal（旧形 ~180 s；新形 ~0.04 s PASS），改成 `cons` + `view_ok`
一次 `reverse`，顺序逐字节不变。第三笔账是 exec 快于帧 FSM 时，未消费的 ExecOut 堆在
editor 邮箱/堆里（临时探针：200k 行时 s4k=288、3M 行 s4k=4416，q 只在帧结束时归零）。
修法是**信用窗口**：`main` 给唯一的 exec 发 `ExecFlowOn`，`src/outq.c` 维护 VM 内计数器，
exec 每发一个 chunk 记 1，editor 在 `x_out` **真正应用**时还 1，窗口 64（256 KiB）满则
exec `time.sleep(1)` 再读。测试用的假 caller 不收 `ExecFlowOn`，协议零变化；chunk 边界、
顺序、丢弃/看门狗/`:oclear` 语义一字未动。pin 未改（GC arena ×2 的放大只是机制，
不是无 app 侧可修的根因）。
三档整树 RSS（`test/bench_output_rss.sh`，修信用窗前 → 后）：200k 28,000 → 30,880 KiB；
900k 77,776 → 32,864 KiB；3M 180,880 → 40,336 KiB（≤200 MiB）；3M−200k
152,880 → 9,456 KiB（≲40 MiB）；3M 输出结束后 6 s 回落到 33,936 KiB（基线稳态
132 MiB 未变差）。200k 的 +2.9 MiB 是采样抖动（同档另一次为 26,496 KiB），不影响口径。

**tinyactor 现状约束（M1-T0 spike 实测，2026-10-18；证据 内部复核记录；工具链 `~/project/tinyactor@8ac759e`）**：

- **流式成立**：`process.run(cmd, argv)` ⇒ child 的 **stdin/stdout 是管道**，父端 **O_NONBLOCK**，fd 裸交给 `net.read`/`net.write` + VM poller（词汇：`string`=数据 / `'eof`=子进程关闭 / `nil`=未就绪需重试 / `-1`=错误）。3 段输出实测**分时到达**（+2ms / +1014ms / +2024ms）⇒ **「live in the editor」不靠「退出后一次性读」**；纯读循环期间调度器不阻塞（ticker 每 ~102ms 连续跳）。
- **`wait`/`close` 阻塞 worker 线程**（`lib/process.c` 里是阻塞 `waitpid(…,0)`）：NWORKERS=1 时 `wait` 期间**整个 VM 冻结** ≈2s ⇒ **绝不能放在 editor 的关键路径上**；`close` 阻塞到子进程自行退出且**不杀**它（重复调用返回 1，别当信号用）。**NWORKERS 默认 1 是 tinyactor 的刻意设计**（源码 `src/main.c:575-593` + `api.c:213-215`：单线程是语义基准，池只加并行度、不改语义；多核是显式开的能力，宿主可用环境变量覆盖）⇒ adme 启动器**可以**选择 export `NWORKERS=nproc`（真并行：编辑器不再被 `wait` 冻住、大 buffer 渲染有并行度），代价是 MT 路径成为我们的新失败面（我们的 C 模块 `term.c`/`text.c` 靠「对象归一个 actor 所有」的纪律保 MT 安全）⇒ **列为 M1 收口前的探针（先报数字，不默认改）**。**注（2026-10-19 实测）**：多 worker 并发 `spawn` 目前在 tinyactor 里存在**真实数据竞争**（`lib/process.c` 的全局槽位注册表 `procs[]/next_slot/free_head/free_next[]` 全文无锁，TSAN 直报；伴随 fd 串台与卡死），我们已带上 TSAN 原文、最小复现与对照结论提上游 **issue #385**（https://github.com/tiancaiamao/tinyactor/issues/385）⇒ M1-T5 的 `NWORKERS=nproc` 探针**只报数字**，不因「能买到并行度」就打开多 worker。
- **必须「先 drain 到 `'eof`，再 `wait`」**：反序会**丢输出**且退出码被 EPIPE 污染（实测连 `echo` 都变 `code=1`、输出全丢）；正序实测 204800 字节 + `code=0`。
- **stderr 被继承**（写进我们 raw mode 的 fd2 = 花屏）⇒ 统一经 `sh -c` 且按目的地需要 `exec 2>&1` **在子进程侧合并**（已验证 `exec 2>&1` / `{ …; } 2>&1` 都可）⇒ **不需要**给 tinyactor 加 stderr 管道。
- **并发 spawn 有真实数据竞争**（C 侧全局注册表/自由表无锁，站点 `lib/process.c:134/135/137/139/295/296/332`；并发下实测**串数据/丢数据** `total_bad=2`）⇒ **exec actor 唯一 + spawn 串行**是**硬约束**，不是保守选择（「plain 底座全绿」≠ 安全）。
- **`cmd` 必须是路径、无 PATH 搜索**（裸名 ⇒ `Err(spawn failed)`）⇒ 统一 `process.run("/bin/sh", ["-c", script])`。exit 码**原样**返回；`-1` 无法区分「信号死亡 / 陈旧句柄」。
- **模块可达性不是障碍**：加载器是**两级**兜底——「CWD 相对 `lib/<mod>.dylib`」→「**宿主可执行文件旁 `lib/`**」（`src/main.c:270` / `:321-330`），而 `scripts/adme` 用的是**工具链树**的 `tavm`（旁边就有 `lib/`，含 `_tsan` 等变体）⇒ **M1 零接线改动**（不改 `Makefile`、不加 symlink）。加载失败是**响亮 `exit(1)`**（不是静默 nil；`state.md` 里那几条 #203 旧笔记已过期）。

⇒ **M1 不需要任何 tinyactor 改动，也就不触发 G2 上游 PR（决策来自实测，不是保守估计）**。

**例外：并发 spawn 的竞争值得单独记录到上游**（用户 2026-10-18 问「有没有提交 issue」→ 当时**没有**，证据只落在本设计/内部评审记录 §2.5/§3.3）。已复核：当前 tinyactor HEAD `b662626` 的 `lib/process.c` **仍然无锁**（`free_head`/`free_next`/`procs[]`/`next_slot`，站点 134/135/137/139/295/296/332 原样）。M1 靠串行化规避 ⇒ **不阻塞 M1**；但「实测到真实数据损坏」这种结论该留在上游，做法 = 最小复现（2 actor 并发 spawn × N 轮 + `bad` 校验，TSAN 构建必现）+ issue（**不是** PR：修法涉及全局表加锁，属 M1 范围外）。

### 4.7.3 dot / 选区模型（M1-T2 依据；用户 2026-10-18 选型：**统一 dot 模型 + 正交选择键**）

**模型：dot 不是「位置」，是「值域」** —— `Dot::Cur(字符索引)` 或 `Dot::Range{anchor,cursor}`（sam 式；ad 同构：`src/dot/mod.rs` 的 `Dot::Cur/Range`），外加**一个粒度标记**（charwise / linewise）。**选区不是模式**，是 dot 取 Range 时的自然状态。

**统一模型（回答「vim 选择与 dot 冲突吗」）**：只有一个数据模型（上面的 dot），所以不冲突——
- **选择键**（`v` / `V` / `*`）只做一件事：把 dot 变成 Range（或改端点、改粒度）。它们是**并列的操作**，不是并列的模型。
- **动作键**（`@` `|` `d` `x` `p`）只读 dot，**从不自己扩 dot**。
- **两者正交**：选择键各自独立，动作键对所有选区一视同仁 ⇒ 用户不需要「既懂 vim 又懂 acme」，只需记住「选择键 + 动作键」两组（用户 2026-10-18 明确要求）。
- vim 贡献的是**按键肌肉记忆**，ad/sam 贡献的是**数据模型**（dot 是值域，而不是 vim 的 `<`/`>` 标记）；两者在本模型里不冲突 —— vim 的 charwise/linewise 差异被降级成 dot 的一个**粒度标记**（`V` 选整行 = `[行首, 含行尾\n]` 的 char range + linewise 标记，动作用它判行对齐）。

**选择必须看得见**：选区**反显**。M1-T2 的硬验收项，不是可选项（用户 2026-10-18 要求「至少能有办法看到自己在选择」）。

**端点对齐（M1.1 补记，原为悬空的「字符边界」注释）**：`Range` 的两端**都落在 UTF-8 字符边界**上 ——
任何会移动端点或按 dot 切片的地方（motion、`v`/`V` 扩、`d`/`c`、`|` 的输入切片、渲染取字）都不许把
多字节字符劈成两半。断言：CJK 上 `d` 删整个字符而不是半个（`test/m1_sel_ops_test.ta` D3、`m1_sel_test.ta` K11）。

**三档入口（M1-T2 落这三档，全部只写 dot）**：

| 键 | 语义 | 参照 |
|---|---|---|
| `v` + motion | charwise 选择：`v` 记 anchor，后续**既有** motion（`hjkl w b 0 $ ^ gg G`）移动另一端，`v`/`Esc` 退出（dot 退回 `Cur`） | vim 肌肉记忆；底层实现 = ad `TextObject::extend_dot_forward/backward`（`src/dot/text_object.rs`） |
| `V` + motion | linewise 选择：两端按**行**对齐（含行尾 `\n`；末行无换行时不造换行），`V`/`Esc` 退出 | vim `V`；**这就是「选行」的独立操作**（用户 2026-10-18：选行是编辑器基本能力，**与执行正交**，不耦合） |
| `*` | **ExpandDot**（**一次按键的智能扩，定位是便捷别名**，等价 vim 的 `viw`/`vi"`，不是第二套模型）：光标处先试已知对象（文件路径[`:地址`]、URL、成对定界符 `"…"` `'…'` `(…)` `[…]` `{…}` `<…>`），否则 word（`[A-Za-z0-9_-]`）；已是 Range ⇒ 不动 | ad `src/buffer/mod.rs:755`；acme 的对应物是**双击**（`edwood/text.go:1408` `DoubleClick`：`{} [] () <> «»` / 行 / `' " \`` 配对优先，再 alnum 兜底） |

**目录视图的例外（B3-18）**：目录 buffer 里的每个条目都是路径，`*`/`K` 的裸光标扩展选**整个空白分隔 token**（`design.md` 不会退化成 `design`）；plumber 的 cwd 置空、基准目录用该目录自身，于是同名条目只解析到所显示目录，与 acme 把 plumb `Dir` 设为所显示目录一致。普通 buffer 的 word 口径与 cwd 优先级不变。


**空选区的行为（用户 2026-10-18 裁决）**：动作（`@`/`|`）遇到裸光标（`Cur`）⇒ **no-op + 状态提示**（「没有选区」），**不做任何隐式扩展**。理由：
1. ad 的做法是裸光标先 `expand_cur_dot` ⇒ 扩到 **word**（光标在 `echo hi` 上按 `@` 只跑 `echo`；`rm -rf /tmp/x` 退化成只跑 `rm`）——**静默截断参数是危险动作**。
2. **两个参照物都**没有「隐式扩行」这套：acme 的 `|` 输入就是裸 dot（`xfid.go:134`：`rdsel` = `t.file.Reader(t.q0, t.q1)`）⇒ **空 dot = 空输入**（`|wc -l` 得 0）；它按 **button 2 Execute** 时对空 dot 才 `expandRuneOffsetsToWord`（`exec.go:155`）扩到**词**，与 ad 同一个毛病。我们补上「隐式扩行」只会引入「猜」；而「我要这整行」本来就有独立按键 `V`（用户 2026-10-18 明确否决行吸附：一行常常还有别的内容，`grep foo file | wc -l   # 只要前半段`）。
3. 正交模型下「我要这整行」有独立按键 `V` ⇒ 隐式扩行省不了多少事，却引入了「猜」。

**如实记录的代价**：acme 的「光标停在行上一键 Execute」在我们这里是两下（`V` `@`）。这是刻意用**显式性**换**不会误执行**。

**选区的生命周期（用户 2026-11-24 裁决：「选中文本往往只为做 @，做完 @ 自动回到非选中状态」）**：
`@` 的**内置兜底执行**（XAppend 起子进程那条路）在**发车瞬间**收起选区——`sl` 归 `SelNone`、
`an` 归 -1、dot 留在移动端，反白消失。这是可见变化，所以**画恰好一帧**（`@` 自己不画帧的规矩
只约束「无可见变化」）。推论：`V@ @ @` 不再连跑三次——每次 `@` 都要自己的 `V`。**例外**：`@` 的
**外发事件路径**（有人听 `/0/event`，A6 push）**不收起、不画帧**——选区是客户端写回替换
（wrsel 语义）的靶子，push 后必须原样保留；`|` 的监听者 push 同理（`pipe_enter` 本就不收）。
`|` 的**内置替换**清选区是 11 月既有的口径（x_exit），不变。

**dot 的动词**：M1 用 `@`（执行 dot → `+output`）与 `|`（dot 喂 stdin，stdout 原地替换）。M2 补 sam 地址文法后，`:` 行地址（`. $ n /re/ n,m`）与 `a/i/d/p` 共用同一套 dot/range 查询 —— **地址是 dot 的泛化，dot 是地址的特例**（§D5）。

**执行一个「复杂 shell」怎么落地**（用户 2026-10-18 问）：**选中的内容**交给 `sh -c`（多行 = 一个脚本，不逐行拆；理由见 §4.7.1 裁决）—— 「选中的内容」是措辞关键：执行的是 **dot**，不是「行」也不是「整段」（用户 2026-10-18 定名）。于是 `|` `>` `&&` `for`·`if`、**跨行 pipeline** 全都自然可用：

| 想跑的东西 | 操作 |
|---|---|
| 单行命令 `ls -l` | `V` 选整行 → `@`（或 `*` 选一部分 → `@`） |
| 单行 pipeline `find . -name '*.ta'\|xargs grep Win` | `V` → `@`（选中的内容整段给 `sh -c`；`\|` 是 shell 语法，我们不需要懂它） |
| 多行脚本（`for`/`if`/跨行 `\|` 续行） | `v` + motion（或 `V` + motion 选多行）→ `@`（**多行 = 一个脚本**，不逐行拆） |
| 选区当 `sh` 的 stdin（= 把选区当脚本跑，acme 肌肉记忆） | 选中 → `\|sh` |
| 选区当过滤器 stdin，就地看结果 | 选中 → `\|tr a-z A-Z`（stdout 替换 dot） |

**`>` / `<` 在两种语境里是两回事**（用户 2026-10-18 问）：①**shell 重定向** `>` `<` `>>` `2>` —— shell 语法，我们走 `sh -c`，**不需要实现**，写进命令文本即可；②**acme tag 的 `>`/`<`** —— 与 shell 无关，是「选区接到哪个 9p 文件」的三向接线（§4.7.1 表：`>cmd` = rdsel 喂 stdin 且丢弃 stdout；`<cmd` = stdout **插到**选区处）。M1 只做 `@`（≈ acme 无前缀 `cmd` = cons）+ `|`（≈ `|cmd`），另两向 M2 补。

**需要真终端的命令（`nvim` / `emacs` / `ssh` / `less` / `top` / `gdb`…）—— M1 不支持，方向留档（用户 2026-10-18 问）**：

- **为什么不行**：我们占着 tty（raw mode + 备用屏）。子进程拿到同一个 fd 会直接往屏幕上画光标控制序列，它自己的 raw mode/尺寸查询也与我们的终端状态打架。M1 的应对只是**不把这类命令当目标**（`@` 只跑不需要 tty 的命令），并把 stderr 在子进程侧 `exec 2>&1` 收走（否则花屏）。
- **路线 A（推荐先做，成本最小）：终端交接（suspend/resume）**。`term.c` 已有「进 raw mode + `atexit` 还原」的骨架，加一对 `suspend()`/`resume()`：离开备用屏、还原 termios ⇒ 让子进程用真 tty（fd0/1/2 直通）⇒ 子进程退出后重新 raw mode + 全量重绘。`git rebase -i`、`ssh`、`less` 一次性覆盖。代价：编辑器 UI **让位**（不是内嵌）。
- **路线 B（真内嵌，里程碑级）：pty + VT 解析器** —— 正好是「第三方库封成 C 模块」的样板：libvterm 这类成熟 C 库封成 `src/vterm.c`（§D3），TA 侧只做「pty 读字节 → 喂解析器 → 把 cell 网格画进我们的 Screen model」；`forkpty` 由 libc 提供（我们已有 pty 测试经验 `test/lib/pty_drive.py`）。键盘转发、resize、mouse、备用屏语义、高频 diff 性能都要接一遍 ⇒ **不塞进 M1**，M1/M2 稳定后单独立项。
- **不推荐**：只把 pty 原始字节塞进 buffer 而不做 VT 解析（等于 `script(1)` 日志，花屏），除非用途仅是记录/回放。

**明确不在 M1**：`<cmd`（插到选区处）、`>cmd`（纯副作用）、`:|cmd`（dot 当**参数**而非 stdin —— 用户点出的 acme 变种）、`Delimited` 参数化（ad `Alt-i <`/`Alt-i >`）、多选区、regex 与 `g`·`v` 模板（M2）。

### 4.7.4 选择→操作（M1.1 依据；用户 2026-10-21 定调：**靠「选择 → 操作」语义，不强求与 vim 一致**）

**用户裁决（2026-10-21）**：选区必须能删除/修改（`v`/`V` 之后按 `d`/`c` 什么都没发生 = 缺陷）；
但**不追求与 vim 逐键一致** —— 按键最终要能像 emacs 那样由用户自己绑（见本节末「按键可配置」）。
选行的参照是 ad 的 `x`（ad 里选行是一等操作）；我们已有的选行键是 `V`。

**动作键 = 只读 dot，永不扩 dot**（§4.7.3 已立）。M1.1 把这条落到删除/修改上 ——
**空选区也当成「一个字符的选区」**，于是三种粒度收敛成同一句：*先有选区，再操作*。

| 键 | 非空选区（`Range`） | 空选区（`Cur`） |
|---|---|---|
| `d` | 删掉选区；进删除寄存器（charwise/linewise 随粒度）；**一个 undo 事务**；回 NORMAL，dot 落删除起点 | **删光标处一个字符**（不进 pending、不扩选）；同样**一个事务** |

- **一条命令 = 一个事务，`d`/`x` 也不例外**（M1.1 实测修正）：连续两次 `d`（或 `x x`）是**两个**可撤销步，
  与 vim 一致，也是 `§4.2`「`d`（删字符）动手前先 settle」的直接后果。M1.1 之前两次同位置删除会被
  `§4.2` 的同位置合并规则粘成一个事务 —— 那是**实现偏离条文**，已按条文修正（改代码、不改条文）。
| `x` | 同 `d`（**别名**） | 同 `d`（**别名**） |
| `c` | 删掉选区 + 进 INSERT；「删除 + 新输入」合并成**一个** undo 事务（§4.2）；Esc 回 NORMAL | **替换光标处一个字符**（= vim 的 `s`）：删那一个字符 + 进 INSERT，同样一个事务；光标处无字符（空行/隐式行尾空行）⇒ 只进 INSERT、不压额外事务 |

- **行删除 = `V` `d`（规范写法），`dd` 退役**（用户 2026-10-21：「V 是选行，那我们应该是 `V` `d` 而不是 `dd`」）。
  一旦 `d` 自己是立即动作，`d` 就不可能再是「等第二个 `d`」的前缀 —— 两种情况不能共存。
  所以 `d` `d` 现在就是**删两个字符**，而删行统一走「选行 → 删」，与 `V` `c` 改行同构。
  被删掉的 `dd` 的全部边界语义**逐条搬到 `V` `d` 上**，一条不减：linewise 含行尾 `\n`、末行无换行不造换行、
  `G` 停在隐式行尾空行 ⇒ no-op、非首行 `V` `d`+`p` round-trip、首行 `V` `d`+`p` 换位、单行文件删空后仍能 `p` 回来。
- **为什么 vim 是 `x` 删字符而不是 `d`**（如实记录，用户 2026-10-21 问）：这是**历史包袱**，不是设计优点。
  vi 的命令来自 `ex` 的**行编辑命令语言**：`d` 是一个**操作符**，必须带地址/目标（`d3`、`d/re/`），
  在 ex 里裸 `d` 的含义是「删当前行」；Bill Joy 把它搬进屏幕模式后，`d` 自然成了**前缀**
  （`dw` `d$` `dd`），于是「删一个字符」这个最常用的动作只能另起一个单键 —— `x`（助记为 cross out，
  `X` 是反向）。**证据**：vim 里 `dl`（`d` + 右移一格）与 `x` 完全等价 —— `x` 只是 `dl` 的糖。
  我们不在 ex 的血统里，没有「`d` 必须带目标」的包袱，所以按用户的语义：`d` 在裸光标上就删一个字符，
  `x` 留作兼容别名（不主动宣传）。
- **`c` 只一种用法叫 change**（用户 2026-10-21）：非空选区改选区、空选区改一个字符 —— 也就是**不单设 `s` 键**。
  （对照：vim 里 `s` = `cl`，是 `c` 在「一格选区」上的特例；我们没必要为这个特例单开一个键。）
- **linewise 边界**：`V` 选区含行尾 `\n` ⇒ 删整行后下面各行上移；结果与该行过去用 `dd` 的结果**逐字节一致**。
- **寄存器**：linewise 删除进 linewise 寄存器（`p` 粘成整行），charwise 进 charwise（`p` 粘在光标处）。
- **可视反馈**：删完即退选、反显消失，一帧（§4.4 帧纪律）。

**关窗（`SPC w c`，用户 2026-10-21 定名：c = close）**：
- 关闭**焦点窗**；焦点移到剩下的窗。**只剩一个窗时 no-op + 状态提示**（窗口不可全关；退出仍用 `:q`）。
- **最后一个文件窗不许被关**（no-op + 提示）。因为关窗是「隐藏」：`+output` 有 `output_unpark` 能把同一个窗
  再显示回来，而**文件窗没有再显示路径**。一旦焦点在唯一的文件窗上按 `SPC w c` 把它 park 掉，用户就同时失去
  三件事：`:w` 被拒（焦点窗不是文件）、没有键能回到那个窗、`:q` 会绕过 `§4.8` 的脏缓冲保护直接丢弃未保存修改。
  规则表述对将来的多文件窗（M2 分割）依然成立：**可以关窗，但不能关到「没有文件窗」**，且
  `dirty` 判定必须同时看 `Wins.park` 里的窗（纵深防御，`§4.8` 不许有例外）。
- 关 `+output` **只影响可见性**：buffer 与内容保留（per-dir、追加、`dirty=false` 不变），
  下次 `@` 复用同一 buffer 继续追加 —— 关窗不丢输出。
- 关窗与杀进程是**两件事**，互不隐式触发。

**`:kill`（额外命令，用户 2026-10-21 要求单列）**：
- 杀掉**当前正在跑**的子进程及其后代树（与 §4.7.1 的 10s watchdog 同一套 TERM 收树逻辑），
  **窗口保留、已收输出保留**，状态行报 `exec: killed`；退出码按被 TERM 处理（不伪装成 0）。
- 没在跑 ⇒ **no-op + 提示**，不报错。`@` 与 `|` 都适用（同一个 exec actor，§4.7.1）。
- **请求走 per-VM 的路径，不走全机共享指针**：exec actor 在启动时确定一次自己的 kill-flag 路径，
  握手时交给编辑线程，spawn 与 kill 用的是**同一个字符串**。反面教材（M1.1 fix1 修掉）：把路径写进
  `/tmp/adme-kill.path` 这类固定文件、双方「用时才读」—— 同机两个实例时后启动者覆盖指针，
  `:kill` 会**假报 killed 却杀掉别人的子进程**，被杀的实例还谎报 `exec: timeout`。
- **被杀的子进程树上来的 shell 作业提示（`Terminated: 15`）不得进 `+output`**：`+output` 只含子进程自己写的
  字节。收尾重定向与 `|` 同构（外层 wrapper 的 stderr 丢弃、`2>&1` 留在子进程自己的 shell 里）。
- 参照：ad 把 kill 做成**额外命令**而非窗口键 —— 我们照此（不做 `SPC` 绑定）。

**按键可配置（M2 设计项；B3-2 已落地第一版）**：现在是 `key_id()` 封闭清单。用户 2026-10-21 要求方向是
**emacs 式「灵活性留给用户」** ⇒ 键表外置（配置文件 / `:(un)map` 式命令）取代封闭清单，§5.1 的清单
届时退化为**默认键表**（仍是权威，只是可被覆盖）。B3-2 落的是 `~/.adme/config.toml` 的
`[keys.normal]` 只读启动配置（run/send_keys 两种动作），`:(un)map` 仍未做；完整文法与优先级见 §4.7.15。

**undo 现状与后续**：M1/M1.1 是**线性事务栈**（一条命令 = 一个事务，§4.2）。用户 2026-10-21 指出这块
「比较复杂」，要对标 vim（undo tree / undo 块 / 持久 undo）与 emacs（undo list、redo = undo 的 undo、
amalgamate）—— 业界公认 acme 弱、ad 也弱。**M1.1 只保证新动作各自是「一个事务」，不引入 undo tree**；
M1.5 U1 先把线性栈补全：`ctrl+r` redo（`und` 栈 + ack 回带 dirty，见 §4.3），**仍不引入 undo tree**；
模型选型的独立设计笔记另出（内部设计记录），定稿后再改本节。

### 4.8 文件 I/O 语义（审查 M7，原稿完全缺失）

| 项 | 裁决 |
|---|---|
| CRLF | 打开时检测并记忆；内部统一 LF；保存按原格式写回 |
| 尾换行 | 不自动补——字节保真优先 |
| 目录视图（B3-18） | 打开目录走 `fileio.open_file` 的 `fs.list_dir` 分支，生成**排序后的纯文本条目表**（一行一名、无尾换行）；`save_file` 拒绝目录路径。acme 式「文本即对象」：条目可直接 `v`/`K` plumb；与 acme 的差异是不做 tab 列对齐、不给子目录补 `/`（避免把装饰符带进 plumb payload 并破坏 `wname` 精确匹配）。目录窗口的 plumb cwd 置空、基准目录是目录自身（不是其父目录），同名条目不会被 ADME_CWD 里的文件抢先匹配 |

| 非法 UTF-8 | TA 字节串天然保真；view 层显示 U+FFFD 占位；保存写回原字节 |
| 原子写 | `:w` = temp 文件 + rename（M0） |
| mtime 冲突（B3-9a 已实现） | 编辑器为每个路径记住打开/上次保存时的 mtime（`file.stat`，秒级）；`:w`/`:wq` 若发现当前 mtime 与基线不同即拒绝写盘，状态行提示 `File changed on disk since last save (use :w! to overwrite)`，buffer/dot/undo/dirty 全部不变、也不退出；`:w!` 显式覆盖并采纳新 mtime，之后的 `:w` 不再冲突。9p `get`/`open`/`put` 同步刷新基线；`:w <path>` 导出与 `+output` 只读语义不变。基线未知（无路径/stat 失败）时按无冲突处理，不阻塞保存；局限：秒级 mtime，同一秒内的外部改动看不见 |
| 脏缓冲保护 | `:q` 有未保存修改 → 状态行提示不退出；`:q!` 强退（M0） |
| `/` 语义 | M0 字面量子串匹配；**M2-T1 起是正则**（regexp pkg，审查 L8）：`/` 与 `n` 走同一求值器（`app/addr.ta`）。引擎口径：`.` 吃 `\n`（无多行模式）、`^` 锚在**搜索起点**、`$` 在文本末、**没有 `\\` 转义**（匹配 `/` 写 `[/]`、匹配字面 `.` 写 `[.]`）；空模式报 `No search pattern`（与 `n` 同词） |
| 长行 | **不软换行**；M3.5 起**水平滚动**：视口有左偏移 `lft`（屏幕列），光标越界（`l`、`$`、搜索落点、`e`）即跟随，`0` 把 `lft` 归零；行未到末尾时右端不伪装成行尾；极小窗口 view 层 clamp 不 panic（审查 L7） |
| 行号 | M3.5 起每窗左侧**行号列**，默认开（`:` 命令切换留到 config 期）；宽度 = 最后一行行号位数（至少 1）+ 1 空格；行号对应**显示行**（本设计无软换行 ⇒ 逻辑行 = 显示行）；宽度不足时整列隐藏而不是截断数字 |

### 4.9 终端支持矩阵与模式启用清单（审查 M10）

- **启用**：alt-screen(`?1049`)、光标隐藏(`?25l`)、光标显示(`?25h`——帧尾恢复可见)、
  bracketed paste(`?2004`——Event 有 Paste 就必须启用)、**光标形状 DECSCUSR**
    (`ESC[2 q` 块 / `ESC[6 q` 竖杠，A1-R1' 本轮新启用；退出时 `ESC[0 q` 复位)
- **明确不启用**：kitty CSI-u、modifyOtherKeys——键编码变化会使解码表复杂化，键盘优先不需要；
  **SGR mouse(`?1002`/`?1006`)——鼠标非目标**（用户 2026-11-18 定：不需要；`Event.Mouse` 仍留在类型里，
  但编辑器不发，收到鼠标上报按未知转义序列丢弃）
- **基线**：xterm / iTerm2 / Terminal.app / kitty / tmux；启动时 cols<80 或 rows<24 仍可用（clamp），rows<3 报错退出
- input.ta 解码表以 ad `src/key.rs` 的转义序列表为准（实现时照抄全表，锚点见附录 A）

---

### 4.7.5 sam 动词 T2 落地口径（`d` `a` `i` `p` `!`；2026-11-10 定稿）

地址求值（§D5）产出 `a.lo/a.hi`；动词只吃这个 range，不重新解释地址。三个**必须**写死的口径 ——
每一条都是"看起来成功、实际做错了"的靶子，都被独立验收实测钉过：

- **余文（payload / trailing text）两侧不同**：
  `a`/`i` 的余文是**文本**；`d`/`p`/`!` 是**无参**动词，后面出现**任何非空白字节** ⇒ 报
  `trailing text: <余文>` 并**零副作用**（缓冲逐字节不变、事务 +0、`+output` 不追加、**不起子进程**）。
  这条的硬要求是"**余文不许在文法层丢**"：`:2d;` `:2d,` `:2d/cc/` `:1p,` `:1!;` `:1,$!;` 都必须把整段余文送到分派层
  —— 否则 `:1,$!;` 会**把整个缓冲当脚本执行**（敲 A 跑 B）。文法层与分派层用**同一份**"词头"判据
  （`addr.hang_head`），不许各说各话。
- **余文逐字节保真、只切一刀**：命令名后**第一个空白（空格或制表）**是分隔符、被消费，其后**全部字节**是文本，
  **前导/句尾空白都不 trim**（Markdown 行尾两空格 = 硬换行，trim 掉就是静默内容损坏）。
  于是 `:1a␣<TAB>x` 插 `<TAB>x`，`:1a<TAB>x` 等价 `:1a x`；`a`/`i` 紧贴标点（`:1a;`）时标点就是 payload。
- **`a` 的补行条件**：只在"插入点已经在文本末尾、且该处前一个字节不是 `\n`"时补一个 `\n`
  （否则 `alpha⏎bravo`（无尾换行）上 `:2a x` 会得到 `bravox`）。`i` 不需要补行。
- **`+output` 只读对 `:` 与按键一视同仁**：`d`/`a`/`i` 在只读窗上被拒（与按键路径同一句提示）；
  `p`/`!` 仍可用（`p` 只往 `+output` 追加、`!` 只执行）。
- **单事务 / dirty / dot**：每个动词是**一个** undo 事务（一次 `u` 全退）；`d`/`a`/`i` 标脏，`p`/`!` 不标脏；
  dot := 插入起点（零宽）；`p` 在零宽 range 上追加**恰好一个** `\n`（`p: 1 bytes`）。
- **已知口径（不阻塞，但要知道）**：动词后紧跟**数字**（`:2d1`）走 `hang_head` 的既有判据 ⇒ `Unknown command: d1`、
  零副作用；正则地址做 `a` 是 **sam 语义**（地址 = 匹配本身，不是整行）⇒ `:/gamma/a XX` 得到 `gammaXX`，
  README「在 range 之后插一行」只在**行地址**下成立。

### 4.7.6 替换动词 `s/pat/repl/[g]` 的 T3 落地口径（2026-11-10 定稿，M2-T3）

`addr.subst` 只吃地址求值产出的 `a.lo/a.hi`，**外加一个地址层旗标 `ln`**（"这个地址语义上覆盖了整整一行"）。
`ln` 不是字节宽度 —— 空行的字节宽度天然是 0，用 `lo==hi` 判"空 range"会把"存在的空行"误当成"点地址"。

- **逐行扫描**：range 内按行切片分别替换。缺省每行只换**首个**匹配；`g` 只放大**非零宽**匹配
  （`aaaa` 上 `s/aa/X/g` ⇒ `XX`，不重叠）。
- **零宽匹配同一行最多生效一次**：`s/^/X/g` ≡ `s/^/X/`；`s/x*/Y/g` 一行一个 `Y` 且必然终止
  （否则 `s/^/X/g` 会在每字节间插 `X`）。注意这**不是** vim/sed 的语义（它们在 `axa` 上给 `YaYYaY`），
  是"逐行派生 + 零宽一次"的自觉取舍。
- **行地址 vs 点地址**（`ln`）：空行/空缓冲行上的零宽匹配**生效**（`:2s/^/# /` 空行 ⇒ `# `
  —— 否则 `:1,$s/^/# /` 会静默跳过空行，是"看起来成功、实际做错了"）；而**点地址**的空 range
  仍报 `Pattern not found`（裁决 §4.7.5 的零宽 dot 口径不变：裸 `:s/…/…/`、`:.s/…/…/`、
  零宽正则地址 `:/x*/`、`:0`）。
- **一条命令 = 一个 undo 事务**（`BUndoSettle` + 一次 `BReplace`，一次 `u` 全退）；成功标脏。
  无匹配 / 各类报错 ⇒ **零副作用**：缓冲逐字节不变、事务 +0、dirty 不变、dot 不动。
- **转义与报错**（`\` 在替换串里是**唯一**转义）：
  `\/` ⇒ `/`；`\` 后跟任何其它字节（`\1` `\n` `\t` …）与 `&` ⇒ `Bad replacement: <原替换串>`；
  flag 只认末尾 `g`，其余 ⇒ `Bad flag: <余文>`；空模式 ⇒ `No search pattern`（**不**引入 sam 的
  "`s` 重放上次替换"）；坏正则 ⇒ `Bad regex: <引擎原因>`；越界地址沿用 §D5 文案且 `s` 不执行。
- **消息与 dot**：成功 `s: <n> subs`（n 计入全 range）；dot := **第一处替换的起点**（零宽）。
- **`+output` 只读**：焦点在只读窗上时 `s` 与 `d`/`a`/`i` 同线被拒（正文零改动、无事务），
  与按键路径同一句提示。
- **已知、待排期（不阻塞）**：大 range 的 `s` 是**超线性**的（2 万行 / 60 KB 的 `:1,$s/x/y/` ≈ 27 s；
  1 MB 单行 ≈ 0.5 s）。正确性没问题，是每行一次整文本重组的代价。

**待追认（M2-T3，3 条；用户点头前按本文执行）**
1. **空缓冲的角落格**：`:1s/^/X/` 在 0 字节缓冲上插 `X`（幽灵行按"存在的行"处理），而 `:1,1s/^/X/`
   报 `Pattern not found`（重合 `,` 两端在地址层折叠成点）。两者都已钉进测试；这类不对称是否需要改成一致。
2. **裸 `:s/…/…/` 报 `Pattern not found`** 是 §4.7.5 零宽 dot 口径的直接推论，但它是 vim 肌肉记忆的第一条命令
   （vim 里 `:s` = 当前行）。维持"写 `:Ns/…/…/`"，还是给 `s` 一个特例（点地址落到含 dot 的整行）。
3. **超线性**那条：要不要在 M2 内插一张性能卡（如 `:1,$s` / `:1,$d` 大 range 的 O(n) 化），还是推到 M3。

**记账风险（T4 必须处理）**：CRLF 的 `$` 目前有**两个域**——真文件路径行体不含 `\r`（`;` 落在 `\r` 之前，
vyi dos 式正确），而直接 `BInsert` 带 `\r\n` 的文本时行体含 `\r`（`;` 落在 `\r` 之后）。
今天唯一入口是读文件（已归一），所以**用户不可达**；T4 的 `:|cmd` 会把外部输出（可能带 CRLF）灌进缓冲，
**那一轮必须让两域一致**。

---

### 4.7.7 T4 sigil 落地口径（`<` / `>` / `:|`；2026-11-10 定稿，2026-11-11 补 FIX2/FIX3）

- **T4 裁决（`<` / `>` / `:|`；2026-11-10 定稿，依据用户 2026-10-19 原话「选择文本当参数…用 `:|` 传给命令」）**：
  四个 sigil 各占**一个轴**，不互相复制语义 ——  | sigil | 输入 | 输出去哪 | 动正文？ |
  |---|---|---|---|
  | `|`（M1 已有） | 选区 = stdin | **替换**选区（原地） | 是（一个 undo 事务） |
  | `<cmd` | **不喂** stdin（`addr_lt` 传空 stdin） | **插入**到选区起点（选区本身保留） | 是（一个 undo 事务） |
  | `>cmd` | 选区 = stdin | **丢弃**（纯副作用） | 否 |
  | `:|cmd` | 选区 = **参数**（argv） | `+output`（追加） | 否 |
  四条共同点：stderr 一律进 `+output`（绝不插进正文）；命令文本 = sigil 之后的**全部字节**
  （第一个空白是分隔符，其余原样，不 trim —— 与 `!` 同一条"余文不许丢"纪律）。
  **超时不一致（2026-11-11 实测裁决）**：`|`/`<`/`>` 走 `spawn_pipe`，保留 10s watchdog；`:|` 走 `spawn_sh`，
  **与 `@`/`!` 同为无截止**。原因不是偏好而是既有缺陷：`spawn_pipe` 的 wrapper 会把多行 stdout 的
  **chunk 顺序打乱**再进 `+output`（同一段字节走 `spawn_sh` 逐字节正确），而 `+output` 的正确性比超时保护更要紧；
  `:|` 是唯一"stdout 只进 `+output`"的 sigil，故它单独走无截止那条路。要收这个不一致，得先修 `spawn_pipe` 的
  排序（属 exec actor 的账，记在 内部 T4 评审记录 §6.2 与本文件 T4 记账）。
  - **`:|cmd` 的参数化**：选区按**空白（空格/制表/换行）切成多个参数**，每个参数经**单引号转义**后拼进
    `sh -c` 的命令行（等价于 `sh -c '<cmd> "$@"'` 的 argv 语义）。硬要求：**参数内容里的 `$()`/反引号/`'`/换行
    一律不得被 shell 解释**（`$(id)` 必须原样传进去）。零宽选区 = **零个参数**（`:|ls` 照常跑，不算无选区错误）。
  - **空选区**：`<`/`>`/`|` 与 M1 的 `|` 同线 ⇒ no-op + 提示、不 spawn、不入 undo、不标脏；`:|` 例外（见上）。
  - **只读 `+output`**：`<`/`|`（会改正文）在只读窗上被拒；`>`/`:|`/`!`/`p`（不动正文）仍可用。
  - **省略地址（或写 `.`）在三个 sigil 上 = 选区**（sam 的 dot 语义，2026-11-11 补裁决）：`:` 命令族一直
    是**地址驱动**的（裸 `:` = 零宽 dot，`!`/`p`/`s`/`d`/`a`/`i` 全不动，本条约不改它们），但三个 sigil 的输入
    本来就来自选区，若省略地址也按零宽算，用户「选中文本 → 按 `:` → 输 `|sh`」得到的是**零参数静默执行**
    （用户 2026-10-19 原话描述的正是这个姿势）。所以：地址被省略或显式写 `.` 时，若有 standing selection
    （`v`/`V` 起的 `[sel_lo, sel_hi)`）就用它；**显式地址永远优先**（`:2,3|cmd` 用第 2–3 行，与选区无关）；
    无选区时退回原口径（`<`/`>` no-op 提示，`|` 零参数照跑）。cmdline 打开时选区原样保留（既有性质）。
  - **`<` 仍需要一个非零宽 range**（即使它不喂 stdin）：那个 range 只用来决定**插入落点**（起点）。
    所以 `:0<cmd`/`:$<cmd` 都报 no selection，不是“在 dot 处插入”—— 要么先 `v`/`V` 选，要么给个真 range。
  - **归一必须发生在出口一次**（2026-11-11 验收发现的半边归一）：子进程结果落到缓冲/窗口记录之前只算一次
    `dev_acc`，**聚焦与焦点已移走两个分支共用同一个值**。反例（修前）：XInsert 废了而 XReplace 只废了一半
    ⇒ 同一条 `|printf 'R\r\n'` 的字节取决于“子进程跑的时候焦点动没动”，未归一那半给 `aa\nR\r;\ncc\n`（`;` 落在 `\r` 之后）。
  - **argv 的分隔符 = POSIX 空白三件**（空格/制表/换行，**不含 `\r`**，2026-11-11 裁决）：正文里出现孤立 `\r`
    时宁可把它当参数内容（字面），也不静默吃掉一个用户看得见的字节。
  - **`empty command` 文案按 sigil 分前缀**（`<: ` / `>: ` / `|: ` / `!: `）：同一形状、不同前缀，
    让用户知道是哪条没写命令（早期卡片里写的是“四者逐字同一句”，以本条为准）。
  - **`<` 的 dot**：:= 插入文本的起点（零宽），与 `a`/`i` 一致；`>`/`:|` 不动 dot。
  - **行尾惯例（`cf`）只由读入决定，命令输出不许改它**（2026-11-11 裁决，我的 pty 探针发现）：子进程输出里
    出现 `\r\n` 一律在**内容层**归一成 `\n`（`dev_acc`），但**不得**把全文的 `cf` 翻成「CRLF 文件」。
    反例（修前实测）：LF 5 行文件只碰第 2 行，`:2,2<cat crlf.src` + `:w` ⇒ `aa bb\r\nW;\r\nX\r\ngamma\r\ndelta\r\n`
    —— **用户一个字节没碰过的 4 行行尾被改写**。判据：`:w` 是"把缓冲写回文件"，不是"按某条命令的偏好重排全文"。
    副作用：新/空缓冲（cf=0）被灌入 CRLF 内容后 `:w` 写 LF = 归一，接受。
  - **所有 exec 子进程的 stdin 必须是受控 fd**（2026-11-11 裁决，同上）：`spawn_pipe` 本来就有（写完 close ⇒ EOF），
    `spawn_sh` 的 wrapper 前面补 `exec </dev/null;`。反例（修前实测）：`:|cat`（零参数）从编辑器 tty 读 stdin，
    **与用户抢按键**，既没输出也没退出，靠 `:q!` 才收场。这条同时覆盖 M1 的 `@`/`!`（同一个 `spawn_sh`）——
        属**顺手收的安全性缺陷**（"继承 tty" 没有任何正确用法为它背书），不是语义变更。

**待追认（M2-T4，4 条；用户点头前按本文执行）**
1. **`:|` 没有 10s watchdog**（`|`/`<`/`>` 有）：因为 `spawn_pipe` 会打乱多行 stdout 的 chunk 顺序。要么接受这个不一致，
   要么单开卡修 `spawn_pipe` 的排序后统一。
2. **`<` 不能用零宽 range**（`:0<cmd` / `:$<cmd` 都报 no selection）：另一种口径是"零宽 = 插入在 dot 处"，
   与 `a`/`i` 同族、对 vim 肌肉记忆更友好，但会让 `<` 与 `|`/`>` 的空选区口径分家。
3. **`|` 的提示仍是 `pipe: no selection`**，而 `<`/`>` 已改成 `<: `/`>: ` 前缀：要不要为了统一把这句也改掉（会动 M1 的既有断言）。
4. **新/空缓冲（cf=0）被灌入 CRLF 内容后 `:w` 写 LF**：这是"归一"的必然副作用；若希望在空白缓冲上尊重子进程的行尾，
   得让 `cf` 在"空缓冲"这一种情况下例外 —— 目前判定不值得（会让 `cf` 又变成"可被子进程影响"）。


### 4.7.8 窗口树（切分）落地口径（M2-T5；2026-11-11 定稿，提案 内部提案记录 经裁决）

**形状（批准，`Wins` 组换成树 + 焦点身份）**

```ta
pub type LTree { LLeaf(w: Win)  LSplit(dir: int, wa: int, wb: int, a: LTree, b: LTree) }  // dir: 0 = 上下，1 = 左右；wid 由 w.wid 取
// wa/wb = 每叶权重（正整数，出生 1:1）：节点目标份额 = leaf_count(a)×wa : leaf_count(b)×wb（T5c，2026-11-17 定）
type WinsState { Wins(tree, focus /*wid*/, rows, cols, park, next /*wid 发放器*/) }
pub type Win { Win(wid: int, bufs, lines, dot, top, isout, wname, dirty, cf, sel) }  // +wid 一个字段
```

- 原 `abv`/`blw` zipper **降级为派生值** `flatten(tree)`（DFS 读序）；`Focus` 三元组类型删除。
  树与树操作（`flatten`/`take`/`give`/`split_at`/`close_at`/`focus_geo`）都住 `app/win.ta`，**不新开模块**。
- **`wid` 单调发放、close 不回收**：身份稳定，测试可当句柄。用"树路径"当身份的方案被否（close 会让兄弟子树
  整体位移，stale 路径指错窗）。
- **两个被否的形状**（写下来防回潮）：①zipper + 几何树并存（同一窗两份身份，双写必漂移）；
  ②`Win` 里存 `(y,x,h,w)`（几何随 resize/切分失效，"每个动几何的路径记得重算所有窗"正是 §4.7 几何契约要防的事）。

**§4.2.1 纪律 1 的实质不变，但多一条硬规则**

焦点窗的**活状态仍然住在 `doc` 组**（处理器不必判断"当前是哪个窗"）。变的是焦点窗的记录位置：树里那片叶子存的是
**上次快照**（`apply_focus` 交出焦点时写回）。因此：

> **硬规则（T5 起）**：任何"扫全部窗口"的代码（`any_file_dirty`、`nfile_of`、`settle_outs`、`header_of`、
> `win_repl`/`win_ins` 家族、表头计数）都**必须**用 `doc` 的活值替换焦点叶的记录，且这个替换只能有**一份**实现
> （一个 `pane_list(wins, doc)` 类 helper），不许各处自己拼。写错的表现是"焦点窗的改动在别人的扫描里不存在"
> ——帧看着对，`:q` 却漏拒。

**布局求解器（几何仍是纯函数，每帧现算）**

- 等式（逐 split 节点成立）：`dir=0` ⇒ `h_a + h_b + 1 == h`（+1 = 分隔行）；`dir=1` ⇒ `w_a + w_b + 1 == w`（+1 = 分隔列）。
  这是 §4.7「screen 层是唯一几何来源」那条等式在 2D 上的推广，**不是**新契约。
- **不把几何存进 `Win`**：几何 = `(rows, cols, tree)` 的函数，下一帧自动新布局。
- **份额存在 split 节点上（T5c，2026-11-17 定，提案 内部提案记录）**：`LSplit.wa/wb` 是**每叶**权重，
  节点目标份额 = `leaf_count(a)×wa : leaf_count(b)×wb`；`sb = floor(avail×B/(A+B))`、`sa = avail − sb`（**余数恒给 a 侧**），
  `avail` 已扣掉该节点的 1 行/列分隔。三条不变量：
  ① **被动 resize 对权重零写入**（终端 80→60→80 必须回到同一布局；权重的语义是"用户意图"）；
  ② **新 split 出生 1:1，祖先零改动**（所以 24×80 连切两次得 26/26/26、再切一次得 20/19/19/19，gutter 在显示列 27 / 54）；
  ③ **余数给 a 侧**与 T5b 的 `avail/2` 逐字节一致（默认竖切仍 40/39、gutter 仍在第 41 列）。
  推论（**写下来防"修"**）：切哪一侧会带来 ±1 差异 —— 切左叶得 26/26/26，切右叶得 27/26/25。这是"余数给 a"的
  确定性后果，不是 bug；验收断言必须**钉住切分序列与焦点**，不许写成"近似等分"。
- **`+output` 叶所在 split 的份额由 `out_h` 遮蔽，主动 resize 拒绝**（`Cannot resize the output window`）；权重仍存但不生效。

- **最小可读尺寸 `MIN_ROWS=3` / `MIN_COLS=10`**（常量进 screen 层，`TAB_STOP` 先例）。**放不下就拒绝切分**：
  `SPC w s/v` 目标叶切完任一侧小于 MIN ⇒ **no-op + `Not enough room` + 照样画一帧**，不动树。理由：切分是用户的
  **主动动作**，主动动作产出"永远读不了"的窗 = 把内容藏起来（同 `win_close` 拒绝 park 最后文件窗的 loud-refuse 风格）。
- **resize 不受此限**：用户缩终端无法拒绝 ⇒ 压到 MIN 以下时按现行 sweep 语义退化成 0 行 pane（照画、不崩、cmdline/
  message 行仍在）。切分（主动）与 resize（被动）的**不同处置**是刻意的。
- **分隔的呈现**：水平切 = 现行分隔行（`--- [win k/n] …` + 焦点段用 `dot` tag）；竖直切 = **一列 `|`**（ASCII，
  颜色是 `sep` tag —— C1 起的口径，此前是「不加 SGR」），
  焦点判定从"分隔行下面那个窗是焦点"推广为"分隔两侧是否含焦点叶"（纯几何谓词）。窗名/`[k/n]` 仍在全局表头。
- **渲染的坐标规则（T5b-FIX1 落地，2026-11-17）**：`Screen` 的每个 cell（叶子行文本 / 选区 / 搜索命中 / 水平分隔行 /
  竖直 gutter / 状态行 / 命令行）在**构造时**就把样式 run 的列写成**行内绝对列**；`compose_row` 只做字符串拼接、**永不平移**
  （"construction shifts, composition never does"）。理由：把平移放在拼接侧，要求每个 cell 生产点都记得"我还没平移"——
  T5b 首轮正是这样漏掉分隔 cell，`x>0` 的样式静默落到第 0 列，而**错帧上的 tty 断言照样绿**。竖直 gutter 的 cell 现在带一个
  `sep` tag 的 run（列 = 它自己的 x，仍然行内绝对，见 §4.7.11）。
- **n==1 帧字节必须与 pre-M1 逐字节相同**（单叶树 ⇒ 无分隔 ⇒ 现行两道闸原样挡住；golden 集不跑新代码路径）。

**焦点与关闭**

- `SPC w k/j` 语义**升级为几何相邻**（正上/正下），`SPC w h/l` 为左右相邻；`SPC w w` = DFS 读序下一个（尾回环）。
  `[k/n]` 的下标 = 焦点在 DFS 读序里的位置，与循环严格一致。边缘窗按方向键 = no-op + 一帧（现行语义）。
- 关闭焦点叶：**兄弟接管父亲的位置**；兄弟是子树 ⇒ 落到该子树 **DFS 首叶**；焦点叶是根（单窗）⇒ 现行"先下后上"
  兜底（且最后文件窗拒绝，§4.4 不变）。`+output` 窗 close 语义不变（park，`@` 继续追加）。
- **`+output` 窗不允许被切分**（split 目标 `isout==1` ⇒ no-op + 消息）：流式 append 只 patch 焦点镜像，
  双 view 会让非焦点 output view 永久 stale —— 一刀砍掉整类"流式镜像多份"bug。要放开得先把 append 改成广播，列 backlog。

**脏位与 undo（同 buffer 多 view 是新的常态）**

- **`dirty` 的单一真相仍在 buffer actor**；per-view 的 `dy` 只是镜像 ⇒ ack 到达时**广播** patch 树内**所有**
  `bufs` pid 相同的记录。**T4 的 `win_repl`/`win_ins` 那句 "exactly one window matches `bu`" 假设就此作废**
  （在切分世界里它是错的，不是"不适用"）——理由与反例：同 buffer 双 view 时第二个 view 的镜像/dot 会落后，
  表现是"B 窗看不到 A 窗刚打的字"和"`:q` 漏拒"。
- **`u`/`ctrl+r` 事务粒度不变**：undo 日志在 buffer actor，双 view 共享一个日志 ⇒ 在 B 上 `u` 会撤销 A 做的编辑。
  这是**共享真源的必然**（vim 同），不是缺陷；必须保证的是"另一 view 的 `dot`/`top` 指向已缩水文本时不炸"
  ——现行 `view.scroll_top` 的 clamp + `place_cursor` 的 clamp 已是兜底，测试要钉住。

**resize 路径（T5c 定稿，2026-11-17；T5b 只走到"切分/焦点/关闭"）**

C 侧基建早就在且闲置：`src/term.c` 装 self-pipe + SIGWINCH handler，TA 侧 `term.wait_resize()` / `term.size()`
被 `term_test` 钉过，**app 侧零调用者**。补法：`run_term` 分支装配一个 watcher actor（`wait_resize` → `size` →
`send(ed, Resize(r,c))`），editor 的 `handle_ev` 加一臂 `Resize`（内部事件，不经 `decode`，**不占 §5.1 键位**）
⇒ 只重建 `Wins.rows/cols` + clamp **树内每个叶**（不只焦点）的 `top` ⇒ 照常 `settle`/`request` 走 §4.4 帧状态机
（**不新增异步点**）。`--virtual`/`--replay` **不装** watcher（vterm 固定 24×80，fixture 几何不动）。子进程全是管道，
**无 pty 尺寸可传播**。

- **同尺寸 `Resize` 完全早退**（不改状态、不 `request`、不出帧）：拖窗口时 SIGWINCH 会连发同尺寸事件，
  重画既是洪水、又会与紧随的真尺寸帧抢帧。**不去抖、不加 timer**（去抖会引入 §4.4 之外的状态机）。
- **resize 路径不写权重、不重跑 `dy` 同步**：`dy` 是焦点活值的镜像，只有 `pane_list` 每帧那一处同步点（硬规则）。
- resize 之后的一句话不变量：**每个叶的 `top` 满足 `0 ≤ top ≤ max(0, nlines − h)`，且 `dy` 等于 `doc` 活值**；
  帧状态机照旧，缩到 MIN 以下照画（见上）。

- **主动 resize 键的 MIN 口径**：预检的是**目标 split 节点里每个叶的对应尺寸**都要 ≥ MIN，
  不是"侧总宽 ≥ MIN"（多叶侧按总宽放行会把其中一叶压到 <10）。破 MIN / 无匹配轴 / `=` 无目标 ⇒
  **no-op + `Not enough room` + 照样画一帧**，权重不动。
- **`SPC w =` 只改焦点所在的目标 split 节点**（`wa=wb=1`），**不递归**整棵子树（递归会抹掉更深层的用户调整，
  且让 `=` 的语义随树深漂移）。

**待追认（M2-T5，4 条；用户点头前按本文执行）**
1. **`+output` 窗不可切分**（理由见上；反选 = append 全改广播，测试面翻倍）。
2. **`MIN_ROWS=3` / `MIN_COLS=10`，且放不下就拒绝切分**（反选 = 允许退化空窗，每条帧断言都要多一层豁免）。
3. **resize 键形 `SPC w +`/`-`（高）/ `>` / `<`（宽）/ `=`（本 split 节点均分）**，不用 `HJKL`（大写键在现行
   leader 表里是全新区道，且与 `hjkl` 的"移焦点 vs 移窗"混淆）。语义是 "含焦点叶的目标 split 节点，焦点侧每叶权重 ±1 档"。
   **B3-6 改键（2026-11-26，ad 对齐）**：高度收档 `-` 挪到 **`SPC w _`**（shift-minus，语义仍是"减高度"）；
   `-` 让给水平切分、`/` 给竖直切分（ad 的 new-window / new-column 键形），`s`/`v` 保留为切分别名。
   `+`/`>`/`<`/`=` 不动。resize 语义（含 MIN 的 no-op `Not enough room`）零改动，只挪键。
4. **`resize` 可以让窗压到 MIN 以下（退化但不拒绝）**，与"切分必须拒绝"的不对称是刻意的（主动动作 vs 被动事件）。

**T5b 落地记录（已实现，切分/焦点/关闭；resize 留给 T5c）**

- **`LLeaf` 携带整条 `Win`**（形状块已按此改写）：树的叶就是窗口记录的**唯一**存放处。裸 `wid` 会逼出一份
  "wid → 记录"的旁路表，那是被否形状 ① 的变体（同一窗两份身份）。
- **孪生同帧同步**：`pane_list(wins, doc)` 每帧在焦点叶 `win.put` 之后，对**其余** `bufs` 相同的叶调
  `sync_twin_tree`（同帧、各保自己的 `top`、`dy` 取 `doc` 活值）。反例（修前）：普通模式编辑不经过焦点臂，
  未聚焦孪生窗格会一直渲染旧镜像，直到焦点切过去 —— 帧看着对、`:q` 漏拒。
- **同步不许造镜像大串**：`sync_twin_tree` 收**行列表**（调用点传 `str.split`/`flines`）。造串版本让
  `bench_10mb` 每帧一次 ~10MB 分配 ⇒ actor arena 爆（`rc=134`），是真实回归不是理论风险。
- **帧路径两条并存**：n==1 走 `build1`（legacy 路径，golden 闸钉字节 —— 别删），n≥2 走 `build2`。

### 4.7.9 M3「可编程（9p）」落地口径（2026-11-17 定稿；提案 内部提案记录 经裁决）

里程碑定义见 §4.7 表 M3 行（`:671`）与 §7 的映射表（`:1314-1336`）。本节是**裁决后的口径**，与提案的差异都在这里；
提案里标【建议】而本节没写的，就是没被采纳。

**A1 传输层：项目侧最小 C 模块，工具链零改动（否决"改 pin"）**
- 已双证固定工具链没有 AF_UNIX：`grep -rn 'AF_UNIX\|sockaddr_un' tinyactor-pin` 空；`lib/net.c:670` 只有 `socket(AF_INET,…)`。
- 但 `net_accept()`（`lib/net.c:695-713`）对 fd 的协议族**无假设**（EAGAIN ⇒ `vm_watch_fd`+`vm_yield`），
  且 `process.stdout_r` 的 pipe fd 已在走这条路 ⇒ **AF_UNIX 的 fd 直接喂 `net.accept/read/write/close` 是同构用法**。
- 所以：新增 `src/unixsock.c`，只暴露 `unixsock.listen(path : String) -> fd | -1`（`socket(AF_UNIX)`+`bind`+`listen`+`O_NONBLOCK`，
  `sun_path` 超长返回 -1）。**I/O 不复制** net.c 的循环。接线三处：`Makefile` 的 `MODS`、`TOOLCHAIN_VIEW_LIBS`、`scripts/adme` 的 `mods`。
- **不许动 `tinyactor-pin/` 与 `toolchain.pin`**（`ta_surface()` 只哈希工具链树，项目侧 C 模块不在其中 ⇒ 不需要 `make ta-pin`）。

**A2 协议：9P2000（不是 .L），`msize=8192`，小端；报文子集 + 只读 `Tstat`**
- 做：`Tversion/Rversion`、`Tattach/Rattach`、`Twalk/Rwalk`、`Topen/Ropen`、`Tread/Rread`、`Twrite/Rwrite`、
  `Tclunk/Rclunk`、`Tflush/Rflush`、`Rerror`，以及**只读最小 `Tstat`**（真客户端列目录/挂载会发；payload 按 9P2000 stat 定长）。
- 不做：`Tauth`、`Tcreate`、`Tremove`、`Twstat`（后者回 `Rerror "9p: unsupported: wstat"`）。
- qid 只要 `{type, version=0, path=<稳定小整数>}`；`walk` 只从根逐段解析，不支持 `..`。

**A3 客户端模型：最多 8 条并发连接（B3-1 定稿；替代原 v1 单客户端）**
- 每个连接从 `fs9p.fresh(8192)` 得到一套独立 fid/pend 表；router 持有全部连接的 `(fd, pid, state)`，
  每帧处理前用共享 `/log` 的最新文本刷新该连接的日志字段，处理后再把结果日志发布回所有连接。
  第 9 条连接在读任何 9p 帧之前关闭，并在共享 `/log` 留 `9p: too many clients`。
- 连接/断开分别在共享 `/log` 留 `9p: client connected` / `9p: client disconnected`，不再写
  `9p: single client only`。fid ≤ 64；超出 `Rerror "9p: too many fids"`。
- 所有树操作仍经同一个 editor actor 邮箱串行化（`ask(ed, …)` 逐个进入同一 mailbox）；router 只是
  把「该窗此刻所有连接的挂起 event 读总数」聚合成一条 `EdEventListen(wid, router, count)` 再镜像给
  editor，所以多客户端不会把单一窗口的 watcher 互相清掉，也不会让一次事件重复投递。
- 协议报文形状不变；扩展只发生在连接数与 editor 侧的消息口径上。

**A4 文件树与读写语义（含与 acme 的差异）**

| 路径 | read | write |
|---|---|---|
| `/ctl` | 快照：`dot <q0> <q1>` / `addr <q0> <q1>` / `focus <win>` 各一行 | 命令表见 A5 |
| `/log` | 最近 ≤64KiB 事件行（环形，新在尾） | 拒（`9p: readonly: log`） |
| `/index` | 每窗一行 `<win> <path> <dirty> <focus>` | 拒 |
| `/<win>/body` | **只读**：整份正文原始字节 | 拒（`9p: readonly: body`） |
| `/<win>/addr` | 当前地址区间文本（默认 `1,$`） | 地址表达式（复用 `app/addr.ta` 语法） |
| `/<win>/data` | **addr 区间**的文本（无 addr ⇒ 整份） | 替换 addr 区间，**一个 undo 事务**，写后 dot = 写入末字节之后 |
| `/<win>/xdata` | **只读**：dot 选区的原始字节，与 addr 寄存器无关（`SelNone` ⇒ 空串） | 拒（`9p: readonly: xdata`，B3-1） |
| `/<win>/tag` | tag 行（文件名 + 标记） | 只接受改文件名部分；非法 ⇒ `9p: bad tag`（非法集见 A4.1） |
| `/<win>/event` | 只读、**每次 Tread 阻塞一条事件**、可 `Tflush` 取消（A6 载荷） | 拒 |

- **`body` 只读是刻意的**（比提案更严）：外部整份替换会绕过 undo 粒度与 dirty 语义；要改正文走 `addr`+`data`。
- **`addr` 寄存器是「符号表达式」，不是绝对偏移**（M3-T3 裁决）：存在**窗口记录里**（`Win` 的 `ae` 字段，默认 `1,$`，
  属于既有的 `win` 组，不新开组 —— §「新增状态字段时」那条规矩），每次读/用时对**当前正文重新求值**。
  理由：客户端写 `3,4` 表达的是「第 3 到第 4 行」的**意图**，不是字节意图；存绝对偏移的话，键盘插入/删除一行后
  区间就指向旧位置了（外部客户端会读到错的行）。代价：`Win` 记录增一个字段 ⇒ `app/screen.ta`、`test/m1_win_test.ta`
  的构造/匹配 arity 同步改（机械改动，语义零变化）。

- **不引 `rdsel`/`wrsel`**（§7 `:1315`）：外部执行完的输出来回写 `/<win>/addr` + `/<win>/data`，不需要新文件。

**A4.1 `tag` 的「文件名部分」非法集（M3-T3 验收后裁决，权威口径）**
- 写 `/<win>/tag` 只改**文件名部分**（tag 行里尾随标记 `*`/`-` 由 dirty 位决定，不归客户端）。
- 下列情况一律**整拒**：`9p: bad tag`，且 **tag（含旧值）与 dirty 位都不变**（原子性）：
  1. 含 `/`（它是文件名，不是路径）；
  2. 空串；
  3. 含 `\0` 或任何 C0 控制字符（`< 0x20`，含 `\n`/`\t`）—— 会破坏「tag 是一行」这个前提；
  4. **非法 UTF-8**（不要求解码，但要求能安全渲染：宽字符记账会崩）；
  5. 超过 **255 字节**（`NAME_MAX`，与将来 `put` 落盘一致）；
  6. 名字恰为 `.` 或 `..`；
  7. 目标是 **`+output` 窗**（`isout=1`，没有对应文件）；
  8. **含空格或制表符** —— tag 行的形状是「名字 + 空格 + 标记」，**名字是第一个空白前的那个字段**
     （acme 同款：`src/cmd/acme/wind.c:438` `parsetag()` 在第一个 `' '`/`'\t'`（或 `" Del Snarf"`）处结束名字，
     `winsettag1()` 再用 `name + " Del Snarf …"` 重建整行）。带空格的名字**无法表示**：
     要么被重新切词成别的名字，要么每次重绘都走形。故按非法处理，不引入转义语法（acme 也没有）。
- 理由：这些值一旦被接受，症状是**静默走形**（`a/b` 变成显示成两个词的 tag、非法 UTF-8 让后续渲染错位），
  比直接报错难查得多；M3-T3 第 1 轮验收正是实测到 `/`、超长、非 UTF-8 全被接受。
- 校验要放在**写入生效之前**（先算新 tag 串、验完再落），不许「先改再看」。

**A5 `ctl` 命令面**：`dot=addr`（用 addr 文件当前区间定位 dot）、`addr=<addr>`（兼容别名，等价写 addr 文件）、
`get`（从磁盘重读）、`put`（保存）、`del`（关窗，走既有 `win_close` 路径 —— **不是 `:kill`**：`:kill` 是杀 exec 子进程，§4.7.4）。
**B3-1 增补**：`open <path>`、`new`、`echo <msg>` 也走同一条 `EdCtl` 门（`fs9pedge.ctl_write` →
`editor.EdCtl`），不另开消息类型；`open` 把 `open ` 之后的整段余文当路径（首尾空白去掉），`~` 展开，
按调用方 cwd（launcher 导出的 `ADME_CWD`；直接 tavm 运行时才是编辑器进程 cwd）解析，目录/不可读文件回 `Rerror` 带原因，已显示的同一路径只切换焦点、不新开窗；
`new` 开空 unnamed buffer + 新窗口并聚焦；`echo <msg>` 写一条一次性状态行消息。
**B3-10 增补**：`focus <wid>` 也走同一条 `EdCtl` 门，wid 取 `/index` 第一列，可聚焦任何已开窗口
（含 unnamed scratch / `+output`）；非数字或不存在 ⇒ `9p: ...` 且焦点、内容、布局零变化。
它只让 `/index` 的 wid 列变成可写的焦点动词，不新增任何 `:` 命令，也不改上表的 `/ctl` 快照行。
**B3-11 增补**：内核再暴露一个可绑定动词 `buf-prev`（kebab `buf-prev` 归一化为 `buf_prev`，与
`buf-next` 同登白名单与 handler 表）：沿同一 DFS ring 取上一项并环绕，只换焦点，不建 buffer、不改布局。
`SPC b p`（`buf-prev`）与 `SPC y`（`run ~/.adme/contrib/adme-copy`）只写在 `~/.adme/config.toml`，
内核默认 leader 表不为它们加行，也没有新 `:` 命令。`Cmd/Ctrl+C` 归终端 / tmux copy-mode，编辑器收不到，
因此不做直绑；复制走 `SPC y` → `adme-copy` → `pbcopy`。§5.1 默认键位表不变。
**B3-12 增补（2026-12-01，buffer/window 解耦重做）**：纠正 B3-11 遗留的概念混同——buffer 是一等公民，
有稳定 `bid` 与创建顺序，可在没有任何窗口显示时后台存活；window 只持有「当前显示哪个 buffer」的引用
以及自己的 viewport。内核新增独立 buffer registry（含后台 buffer / `+output` / scratch）：
`buf-create` 在**聚焦窗口**显示新 buffer、旧 buffer 转后台且**不开新窗**；
`buf-next` / `buf-prev` 在同一聚焦窗口内沿**创建顺序**循环切显示的 buffer，不改聚焦、不改布局；
`SPC b N` 显示第 N 个 buffer（创建顺序）；`SPC w c` 只关窗口，其 buffer 仍在 registry 中存活、可重显。
双视图与 dirty 广播语义不变：正文与 dirty 是 buffer 级共享，viewport（dot/top/lft/sel/ae）是每窗口级。
机制面新增只读 `/buffers`（每行 `<bid> <path> <dirty> <shown>`，按创建顺序；路径是自由文本、
含空格时从右往左解析）与 `/ctl` 写动词 `display <bid>`（在聚焦窗口显示该 buffer；非数字或不存在 ⇒
`9p: ...` 且内容/焦点/布局零变化）。两者都是 9p 机制，**不是新 `:` 命令，也不新增内核默认键**。
用户侧 `~/.adme/contrib/adme-buffer-list` 改读 `/buffers`、写 `display <bid>`，保留首屏
`</dev/null` EOF 修复、递归 guard、取消零写入与 tmux popup。
`/index` 的 `<wid> <path> <dirty> <focus>` 格式与右到左解析**不变**（adme-ai-send / adme-copy /
adme-ai-bind 依赖），B3-11 四项修复不回退；§5.1 默认键位表仍不变。
**B3-13 增补（2026-12-01，关闭 buffer）**：内核再暴露一个可绑定动词 `buf-delete`（kebab
`buf-delete` 归一化为 `buf_delete`，与 `buf-create` 同登白名单与 handler 表；**零默认键、
零新增 `:` 命令**）。它强删聚焦窗口当前显示的 buffer：不查 dirty、不弹确认，registry 条目
移除、buffer actor 收 `BQuit` 退出；所有显示该 buffer 的窗口（含其他分屏）一起改显创建顺序
上的下一个存活 buffer（末尾环绕到第一个），若它是最后一个 buffer 则新建空 scratch（bid 永不
重用），因此窗口树、wid 与焦点始终不变。`~/.adme/config.toml` 把它绑到 `SPC b d`；§5.1
默认键位表仍不加行。
**B3-14 增补（2026-12-01，重载 buffer）**：内核再暴露一个可绑定动词 `buf-reload`（kebab
`buf-reload` 归一化为 `buf_reload`，与 `buf-create` 同登白名单与 handler 表；**零默认键、
零新增 `:` 命令**）。它把**聚焦窗口**当前显示的 buffer 从盘上重读：走的是既有 M1 读盘路
（`fileio.open_file` + `BLoad` + `wins_mt_set` 刷新 mtime 基线，与 9p `/ctl get` 同一条，
不新造读盘路），因此编辑器内的改动被丢弃、undo 栈与保存点清零、Doc 与 registry 的 dirty 都
回到 0，而 buffer 的 bid / actor 不变（不新建 buffer、不新建窗口、焦点与布局不变）。
`fileio.open_file` 对目录走 `fs.list_dir` 分支，所以**目录视图的重载就是重新列目录**
（"改坏了目录列表 / 目录里多了文件" 都能靠它刷新）。`+output` 窗口、无路径的 scratch、
读盘失败（如文件已被删除）都在消息行报错且**状态零变化**。`~/.adme/config.toml` 把它绑到
`SPC b r`；§5.1 默认键位表仍不加行。
**`open` 绝不走 `:` 命令解析器**（design §计划 1 裁定：`:` 只装 sam 文本命令语言）。
其余（`spawn` / `nomark` / `clearmark` / `menu` / `dump`…）
一律 `Rerror "9p: unsupported: <cmd>"` —— **`spawn` 永不实现**：进程只由 exec actor 起（§4.7.2）。

**B3-1 客户端 CLI（`adme -9p read|write`，对标 `ad -9p`）**：短命进程，完整走
`Tversion/Tattach/Twalk/Topen/Tread|Twrite…/Tclunk`，复用 `fs9p.ta` 的请求构造与 reply 解码；
写入按 ≤8KB 帧分块。`read <path>` 把 Rread 数据原样写 stdout，rc=0；Rerror 写 stderr 一行，rc=1。
`write <path>` 从 stdin 读到 EOF（脚本直传参数时也接受最后一个位置参数作为数据，tty 测试用这条路径），
`ctl` 写入先做 `trim_nl`。socket 发现顺序：**显式 `-9p=<path>` / `--9p=<path>` > env `ADME_9P_PATH`**；
都为假时 stderr 精确写 `adme: 9p: no socket (set ADME_9P_PATH or pass -9p=<path>)` 并 rc=1。
**消歧规则**：先把裸 `-9p` / `--9p` 在 `norm9p()` 里改写成 `-9p=` / `--9p=`（这样它绝不吞掉下一个 token）；
随后仅当「出现显式 9p token」且「`arg.positionals()` 的第 1 项是 `read` 或 `write` 且还有第 2 项」时进入
客户端模式；其余形态（含 `-9p=<sock>` 后跟普通文件名、或没有 9p token）维持编辑器语义。
客户端的 `reply` pid 是它自己，router 通过同一个 socket 回帧；没有额外 actor 或后台轮询。

- **`/ctl` 在 A4 表里是「可写」的**（写 = A5 命令面）。T2 交付的 wire golden `write_ctl` / `OWRITE /ctl` 钉的是
  **`t2_provider` 这个测试桩**的拒绝串（`9p: readonly: ctl`），**不是生产语义** —— 生产桥把 `Twrite /ctl` 解释成命令。
  两者并存是刻意的（golden 锁的是 T2 桩的字节），T5 的真 socket e2e 会另加一条**生产语义**的 `/ctl` 写用例。

**A6 `event` 载荷**：自描述行 + 负载 —— `execute <kind> <srcwin> <destwin> <len>\n<len 字节>\n`，`kind ∈ {body,scratch}`。
- `body` = 整份正文（`<` 的形状）；`scratch` = dot 选中的内容（`@`/`|` 的形状）。
  ⇒ **`<cmd` 也必须走 event 通道**（`kind=body`，payload = 整份正文）：`<` 是 §4.7.7 的 sigil（不是 §5.1 的键），
  它在，就得能被外部接管。只做 `@`/`|` 是漏项。
- `destwin` 说明输出该回哪里：`@` ⇒ `+output` 窗 id；`|` ⇒ 源窗 id（原地替换 dot）；`<` ⇒ 源窗 id（插入落点 = 选区起点）。
- **没人听就内置兜底**（§4.7.1 的 ad 口径不变）：有挂起 `Tread` 才投递外部、否则走既有 `@`/`|`/`<` 路径。
  - **判据的真源是「此刻该窗有没有挂起读」（`pend` 表），不是「曾经读过」**（M3-T4 验收后收紧）：
    客户端读完一条事件、没再挂读，就回到兜底 —— 否则用户按 `|` 会**永久静默无反应**（只有一行 log）。
    实现上每次 `step`/投递后把「该 wid 的挂起读条数」同步给 editor，别用历史帧推断。
- **有人听就不兜底，但必须留痕**（M3-T4 裁决）：一旦该窗的 `event` 有挂起读、请求投给了外部，
  **结果归客户端**（acme 同款：客户端不发回就不算完成，不做超时接管 —— 接管会和客户端写回互相打脸）。
  代价是客户端赖账时用户看不到结果，所以投递必须可观测：`log` 写一行
  `9p: event delivered <wid> <kind> <len>`。没有任何日志就静默消失属缺陷。
- **没有"事件在途队列"**：投递只在有挂起读的那一刻发生（直接配对），所以不存在"排队等人读"
  与"队列满丢弃"这套状态；A9 的上限只管**挂起读**条数（超限 `9p: busy`）。

**A7 生命周期与安全（硬要求，不是洁癖）**
- **开关（M3-T5 裁决 → B3-6 翻转，用户 2026-11-26 定）**：**真 tty 编辑器路径默认监听**；`--no-9p`（/`-no-9p`）
  显式关闭；显式 `-9p` 与 `--no-9p` 同给 ⇒ 报错退出（不静默取舍）。
  **旧裁决的动机与为何不再成立**：原 opt-in 的理由有二。①"编辑器不该因为没传参数就开监听口"（安全默认）；
  ②`--record`/`--replay`/`--bench` 自带另一套主循环，若 9p 默认常开就必须在那三条路径**静默关掉** 9p，
  与「失败必须响、绝不静默降级」冲突。B3-6 的边界同时消除这两条顾虑：默认开的判定与 C2 读用户 config 的
  **同一个真-tty 判定同源**（`app/main.ta` 的 `real_tty_flags` ⇔ `start()` 选 `run_term` 的条件）——virtual /
  replay / headless / golden 等非真-tty 路径**默认就没有 9p**（这是设计边界，不是降级，也不出帧、不出 stderr 行），
  所以不存在"常开然后在特殊模式静默关闭"的问题；这些模式下**显式**传 `-9p` 仍维持既有硬报错
  （`-9p is incompatible with --replay/--record/--bench`）。真 tty 下 socket 权限（父目录 `0700`、socket `0600`）
  仍是唯一鉴权，默认开不放松这条。路径优先级不变：`-9p=<path>` > `ADME_9P_PATH` > `$TMPDIR/adme-<pid>.sock` >
  `/tmp/adme-<uid>-<pid>.sock`（**仅在监听实际开启时求值**；`--no-9p` 下 env 只是普通变量，不建 socket）。
- 路径（**仅在监听实际开启时**求值；优先级见上条）：父目录 `0700`、socket `0600`。
- **stale 检测 = 先 `connect` 探测**：连上 ⇒ 有 live server，报错退出并**绝不 unlink**；`ECONNREFUSED` ⇒ 旧文件，unlink 后 bind。
  （spike 已实测进程退出后 socket 残留且 connect 得 `ECONNREFUSED`。）不提供 `--9p-clean` 子命令。
  - **unlink 前必须 `lstat` 验 `S_ISSOCK`**：connect 的 errno 不是可靠的文件类型判据（Linux 对普通文件也回
    `ECONNREFUSED`，macOS 回 `ENOTSOCK`）—— 不校验就会删掉用户放在该路径的真实文件（M3-T1 验收 V6b 实测）。
  - 路径里含 `\0` ⇒ 直接报错（`EINVAL`）：禁止 `strlen` 静默截断后 bind 到调用方本意之外的路径（V6c 实测）。
- 启动成功后向 **stderr** 打印一行 `ADME_9P_PATH=<path>`；**绝不写 stdout**（真 pty 的 stdout 是帧字节流）。
- 无 `Tauth`：socket 权限是唯一鉴权。第二客户端、世界可读路径都按 A3/A7 拒绝。

**A8 并发与可见性**
- `-9p` 只 attach 后台 actor（仿 `app/main.ta:253-254` 的 exec attach）；listener/连接 actor parked 在 `net.accept/read`，
  **不得挡帧路径**（spike 实测 accept 停驻期主循环 tick 继续 +10）。
- 所有写（body/addr/dot/ctl）都经 `EdMsg` 进 editor 单门；fs actor 不碰 `Screen`/renderer。
- **零可见 UI 变化**：不加窗口、不加模式标签、不动 header ⇒ **13 个默认 golden 一个字节都不许变**。

**A9 背压数值**：`msize=8192`、fid ≤64、挂起 event 读 ≤4、`log` 环形 ≤64KiB；超限 `9p: busy` / `9p: msize exceeded`。

**任务拆分（依赖顺序）**
| 卡 | 内容 |
|---|---|
| M3-T1 | `src/unixsock.c` + `lib/unixsock.ta` + 三处接线 + stale 探测/权限 + spike 级 e2e（外部 Python 连入收发字节、非阻塞证明） |
| M3-T2 | `app/fs9p.ta` 编解码 + fid 表 + 文件树骨架（`ctl`/`log`/`index` 只读面），`test/m3_wire_test.ta` + `test/golden_wire/*.bin`（fake client 逐字节） |
| M3-T3 | 接 editor：`/<win>/{body,addr,data,tag}` 读写走 `EdMsg`，一个 Twrite = 一个 undo 事务；帧数不因非视觉写变化 |
| M3-T4 | `event` 通道 + `ExecuteBody/ExecuteScratch` 暴露 + 外部客户端替编辑器执行 dot 的端到端（含内置兜底仍可用） |
| M3-T5 | `app/rules.ta` 规则 actor + 生命周期/安全收口 + `test/tty_m3_9p.sh`（真 `adme -9p` + 外部客户端 + golden 不变） |

**待追认（M3，5 条；用户点头前按本文执行）**
1. **新增一个项目侧 C 模块 `src/unixsock.c`**（约 50 行，只做 AF_UNIX listen）：不动工具链，但仓库第一次出现除 text/term 外的 C 模块。
2. **`body` 只读 + `data` 按 addr 区间读写**（与 acme 一致、比提案更严）：外部整份替换被禁，改正文必须 addr+data。
3. **新增只读 `Tstat`**（提案建议不加）：理由是将来真挂载/列目录要它，现在加比以后改 golden 便宜。
4. **`event` 用"自描述行 + 裸字节"**（不是 JSON）：一行 `execute <kind> <srcwin> <destwin> <len>` + `<len>` 字节；
   解析器按行读到 `len` 满为止（acme 的 event 行同理，省一个编码器）。
5. **`ctl` 只做 5 条（`dot=addr`/`addr=`/`get`/`put`/`del`）**，`spawn` 永不实现：外部要执行就走 `event`，进程只由 exec actor 起。

### 4.7.10 语法高亮的实现路线：直连 tree-sitter（用户 2026-11-18 定）

用户裁定：**不自写 tokenizer，直接把 tree-sitter 支持进来**。参照物 `ad`（`~/project/ad`）就是这条路，
两层结构（`src/syntax/ts.rs` = tree-sitter，`src/syntax/re.rs` = 正则兜底），本仓照抄结构、换实现语言：

| 层 | ad 的做法 | 本仓做法 |
|---|---|---|
| 解析 + 查询 | `tree-sitter` crate（0.25.x）+ 每语言一个 `tree-sitter-<lang>` crate；`highlights.scm` 查询，capture 名 ⇒ 颜色，重叠取**最后一条**（同 neovim 优先级），不支持 `#lua-match?` 之类自定义谓词，不支持 indent/injection/locals/fold | TA 侧 `external fn` 直连 libtree-sitter 的 **C API**（`ts_parser_new`/`ts_parser_set_language`/`ts_parser_parse`、`ts_query_new`/`ts_query_cursor_exec`/`ts_query_cursor_next_capture`、`ts_node_*`、`ts_tree_edit`）。**查询引擎不重写**：`highlights.scm` 由 tree-sitter 自己编译执行，我们只做 capture→颜色映射 |
| 兜底 | 无 grammar 时用内置正则规则表（ad 的 `re.rs`） | **已取消 regex 兜底**（用户 2026-11-29 裁定）：grammar 缺失/`dlopen` 失败/查询编译失败 ⇒ 无高亮、不崩、不影响编辑、不改脏标记；原 regex 规则表仅为 ad 侧参照，不在本仓实现 |

工程口径（M4 的约束，不是现在的实现步骤）：

- **grammar 是动态库**：每语言一个 `.dylib/.so`，导出 `tree_sitter_<lang>()` 返回 `TSLanguage*`；
  加载走 `dlopen`（`external fn` 到 libc，`RTLD_NOW|RTLD_LOCAL`），扩展名 → 库名映射可由 config 覆盖。
  找不到就降级——**降级路径必须是唯一允许的失败模式**（不许 panic、不许整屏不刷新）。
- **增量解析**：编辑后按 buffer 的 txn 调 `ts_tree_edit` 再重解析**可见区**（不做全文件重解析）；
  `TSTree` 生命周期归**唯一**的语法 owner（actor 独占，不跨 actor 传指针）。
- **结果 → Screen 是 style-run，不是 cell 网格**：颜色按 §6 的性能结论在**行构造时**换算成屏幕列，
  与 CJK/tab 的列换算共用 `view.advw`（宽字符不被劈开）。
- **性能闸**：高亮不得让按键延迟超 §8 L2-12 的预算；超阈值（大文件/单帧超 budget）**先降级为无高亮**，
  再谈优化 —— 与 ad 的取舍一致（ad 也不做无界增量重解析）。
- **依赖是 C 的**：libtree-sitter 进 dylib 构建（与 `lib/text.ta` 的 C 声明同一条路线，§4.6），
  **不引入 Rust 工具链**，也不进工具链树（工具链仍只有 tinyactor 一个 C 依赖面）。

### 4.7.11 颜色层（照抄 ad 的样式模型；用户 2026-11-20 定「M4 照抄 ad，我们提供机制」）

颜色在 M0-M3.5 一直是**四个写死的 SGR**（`StDef`/`StInv`/`StSearch`/`StErr` ⇒ `0m`/`7m`/`33m`/`31m`）。
M4 的第一块把它换成 ad 的形状——**取色规则不发明，逐条抄 `~/project/ad`**：

| 环节 | ad 的出处 | 本仓落地 |
|---|---|---|
| 颜色值 | `src/ui/style.rs`: `Color { r,g,b }`，`TryFrom<&str>` 吃 `#RRGGBB`（无 `#` 也收），`as_rgb_hex_string` 回写 | `app/color.ta` 同形：`Color(r,g,b)`、`from_hex`、`to_hex` |
| 样式 | `src/ui/style.rs`: `Styles { fg: Option<Color>, bg: Option<Color>, bold, italic, underline }`（`Default` = 全空） | 同名同字段，`Styles(fg, bg, bold, italic, underline)`，`none` 表示"不设定" |
| 配色 | `src/config/raw.rs`: `RawColorScheme { palette, bg, fg, bar_bg, signcol_fg, minibuffer_hl, syntax: map<tag, Styles> }`；`palette` 是名字→颜色的间接层（`fg = "fg"` 这种写法先查 palette 再当 hex 解析） | `ColorScheme(bg, fg, bar_bg, signcol_fg, minibuffer_hl, syntax)`；palette 解析归 C2（要 TOML），C1 只吃编译进来的默认表 |
| 取样式 | `src/config/mod.rs::styles_for`: 精确命中 → **逐级去掉点号后缀**（`markup.link.url` → `markup.link` → `markup`）→ 最后落到 `default` | 同一条回退链，`color.styles_for(sch, tag)` |
| 发射 | `src/ui/tui/term.rs::as_ansi`: truecolor `ESC[38;2;R;G;Bm` / `48;2;`，属性 `1m`/`3m`/`4m`，顺序 fg → bg → bold → italic → underline | 同序同字节；**但每次样式转移先发 `ESC[0m` 再发完整 SGR**（ad 不复发复位，相邻 run 之间会漏 `bg`；本仓 M0 起的规则就是"非默认样式之间切换先复位"，保留并记此偏离） |
| 每帧缓存 | `src/ui/tui/mod.rs`: `style_cache: HashMap<tag, String>`，`ConfigUpdated` 时清空 | 每帧一份 `tag→ansi` 的 list（纯函数，无全局；帧尾即弃） |

**tag 词表**（Screen 只携带 tag 字符串，颜色只在 renderer 解析）：

| tag | 语义 | 来源键 |
|---|---|---|
| `default` | 正文缺省 | ad `syntax.default`（C1 无语法高亮，所以整篇正文都是它） |
| `dot` | 选区 / 焦点标记（原 `StInv` 反显） | ad `syntax.dot`（`TK_DOT` 就是 ad 给 dot 选区用的 tag） |
| `search` | 搜索命中（原 `StSearch` 黄字） | **我们加的可选键** `syntax.search`；ad 的配色文件没这个键 ⇒ 回退到 `default`（照旧可用、只是不高亮） |
| `error` | 错误消息（原 `StErr` 红字） | **我们加的可选键** `syntax.error`，同上回退 |
| `signcol` | 行号列 | **派生**，不是配置项：`fg = signcol_fg, bg = bg` |
| `sep` | 窗口分隔线（横分隔行、竖 `|` 列） | **派生**：`fg = minibuffer_hl, bg = bg`（ad 也是拿 `minibuffer_hl` 画分隔） |
| `bar` | 状态栏/头部行（行底色，不是 run） | **派生**：`fg = fg, bg = bar_bg`（ad 的 status bar 就是这个） |

`bar`/`signcol`/`sep` 三个派生 tag **不引入新的配置键**——这样 C2 里 ad 的
`~/.ad/colorschemes/*.toml`（顶层 5 键 + `[syntax]`）可以**直接拿来用**，我们只多两个"写了才生效"的
`syntax.search` / `syntax.error`。

**帧契约（C1 之后的每行）**：`ESC[r;1H` → 该行 base 的 SGR（正文/命令行/消息 = `default`，
头部/状态栏 = `bar`）→ `ESC[2K` → 文本与 run → 行尾 `ESC[0m`。整行底色靠 **BCE（`ESC[2K` 用当前
底色擦除）** 涂满，**不用空格填充到 cols**——帧字节数与今天同量级，不随 `cols` 膨胀；不支持 BCE 的
终端退化成默认底色，仅是外观差异，不影响任何断言。§4.9 的序列白名单相应扩成 SGR 的
{`0m`,`1m`,`3m`,`4m`,`38;2;R;G;Bm`,`48;2;R;G;Bm`}（**不出** `7m`/`38;5;`/`48;5;`）。

**为什么颜色不放在 Screen 里**：Screen 是语义层（`test/golden/*.txt` 是它的 dump，replay 也吃它）。
tag 是语义，RGB 是呈现——把 RGB 挡在 renderer 里面，`--no-color`（C4）与"换配色文件"（C2）都只是
**换一份 scheme 传进 renderer**，Screen/dump/replay 一行都不用动。默认配色 = ad
`RawColorScheme::default()` 的数值逐字照抄（`bg #1B1720` / `fg #E6D29E` / `bar_bg #4E415C` /
`signcol_fg #544863` / `minibuffer_hl #3E3549` / `dot bg #336677` / …），C2 起才允许文件覆盖。

### 4.7.12 配色文件（C2：`~/.adme/config.toml` —— 机制给全，配色归用户）

C1 把"颜色"变成了一件可以整体替换的东西：renderer 收一份 `color.ColorScheme`，Screen/dump/replay
只带 tag。C2 就做一件事——**让这份 scheme 来自用户的文件**，默认值仍是编译进来的 ad 默认表。
所以：**没有文件 ⇒ 行为与 C1 逐字节相同**；有文件 ⇒ 换一份 scheme 传进同一个 renderer，别的层一行不动。

**一句话用法**：把 ad 的 `[colorscheme]` 段搬进 `~/.adme/config.toml`（或指向一个 ad 的 colorscheme 文件），
重启 adme。想回默认就删掉这个文件。**adme 不会自己去读 `~/.ad/config.toml`**（那是 ad 的配置，
自动继承会在"改 ad 的键位/文件类型"时把 adme 一起改坏；用户显式搬一次，语义才清楚）。

**两种形状**（都在 `$HOME/.adme/config.toml` 里，二选一）：

```toml
# A) 内联：ad 的用户配置里 [colorscheme] 段就是这个形状（5 个全局键 + [colorscheme.syntax]）
[colorscheme]
bg = "#272822"
fg = "#F8F8F3"
bar_bg = "#4E415C"
signcol_fg = "#544863"
minibuffer_hl = "#3E3549"

[colorscheme.syntax]
default = { fg = "#F8F8F2", bg = "#272822" }
dot     = { fg = "#F8F8F2", bg = "#408080" }
search  = { fg = "#272822", bg = "#E6DB74" }   # 可选，只有我们认
error   = { fg = "#F92672", bold = true }      # 可选，同上
```

```toml
# B) 指向一个独立的 colorscheme 文件（ad 的 ~/.ad/colorschemes/*.toml 就是这个形状：顶层 5 键 + [syntax]）
colorscheme = "~/.ad/colorschemes/default_dark.toml"
```

路径规则与 ad 的 `PathOrStruct` 一致：`~/` 展开成 `$HOME`；相对路径**相对配置文件所在目录**
（不是 cwd）。B 形状下如果那个文件里还有 `[colorscheme]` 前缀是错的——它必须是**顶层** 5 键 + `[syntax]`，
这正是 ad `data/colorschemes/*.toml` 的形状（`test/fixtures/theme/` 里那几份是 ad@`14a2a7a` 的原文件，
只在首行加了一条 `# copied verbatim from ad@14a2a7a` 的出处注释，其余逐字节相同）。

**解析管线**（三段，每段都纯）：

| 段 | 文件 | 职责 |
|---|---|---|
| 词法/语法 | `app/toml.ta` | TOML 子集 → `TomlDoc(entries, errors)`；每条 entry 带完整点分路径，**错误全收集**（不是遇错即停） |
| 语义 | `app/theme.ta` | 找 `colorscheme` → 内联表或路径 → 按 ad 的规则解析成 `color.ColorScheme`；同样全收集 |
| 呈现 | `app/vterm.ta` / `app/color.ta` | C1 不变：`styles_for(tag)` 解析 → truecolor SGR |

TOML 子集**够用就停**：注释（引号内不算）、`[table]`、点分键、带引号的键（`"markup.link.url"`、
`"function.macro"`——键段内的点不切分）、单行内联表（一层）、数组、字符串/整数/布尔、CRLF。
**不支持**：多行字符串、多行数组、`[[array of tables]]`、嵌套内联表——这些不是"猜着解析"，而是
**报一条带行号的错**然后走回退。判据是 `test/toml_test.ta` 里那条断言：**用户真机上那份 8.8KB 的
`~/.ad/config.toml`（含 `[keys.normal]`/`[filetypes.*]/lsp.*`）整篇解析 0 错误**——ad 写的配置我们读得下，
只是除了 `[colorscheme]` 之外一概不看。

**取值规则**（逐条照抄 ad，`src/config/raw.rs`）：

1. `palette` 是名字→颜色的间接层：键值先查 `[colorscheme.palette]`，**命中就赢**，否则把字符串当
   `#RRGGBB`（`#` 可省）解析。这条对全局 5 键和 `syntax.*` 的 fg/bg 一致适用。
2. `syntax` 条目里**缺 `fg`/`bg` ⇒ 继承全局 `fg`/`bg`**（ad `raw.rs:83-86`）。所以 `variable = { }`
   是合法的整条继承，`constant = { fg = "#FD971F" }` 只改前景、背景跟着全局走。
3. tag 查找：精确命中 → **逐级去掉点号后缀**（`markup.link.url` → `markup.link` → `markup`）→ 落到
   `default`（§4.7.11 的表）。`search`/`error` 是我们多认的两个键，没写就回退，不报错。
4. `bar`/`signcol`/`sep` 三个 tag **不是配置项**，从 5 个全局键派生（§4.7.11）——这是 ad 的
   `~/.ad/colorschemes/*.toml` 能直接拿来用的原因。

**出错怎么办（与 ad 的明确偏离，故意的）**：ad 在加载配置时就把配色当强类型反序列化，坏值会当场失败；
adme 的规矩是**配色永远不能挡住启动**：

- 所有错误**全收集**（缺键、坏 hex、坏 palette 引用、坏 TOML 行、指到的文件不存在……），逐键回退到默认表；
- 启动后消息行显示**一行** `theme: <第一个错误>`（后续错误不刷屏，但在 `theme_test.ta` 里逐个断言过）；
- 完全没有文件 / 文件里没有 `colorscheme` / `HOME` 取不到 ⇒ **静默**用默认（这是正常情况，不算错误）；
- 不认识的小节（`[keys]`、`[filetypes]`）一律静默忽略——这样"把 ad 的整份配置贴过来"也不会报错。

**作用域：只有真 tty 读文件。** `main.ta` 里 `md == "term"` 才 `theme.load()`，virtual/collect/replay
一律 `theme.default_loaded()`。这不是偷懒——`test/golden/*.txt` 与 replay 录制都吃**默认 scheme**，
于是"C2 只改真 tty 的观感，golden/replay 字节零变化"成了力学结果，而不是靠改断言维持的约定。
代价是：任何 golden 都验证不到自定义配色，所以 C2 另有一条**真 tty** 的门禁（见下）。

**测试怎么咬住它**：

- `test/toml_test.ta`、`test/theme_test.ta`（纯函数，无文件系统依赖）：palette 优先、继承、
  点分 tag 回退、错误收集条数、ad 三个原文件的兼容性。
- `test/tty_c2_theme.sh`（起真二进制进 term 模式）：`HOME=<临时目录>` 造一份冲突配色（如
  `bg = "#123456"`），断言帧里的 `48;2;18;52;86` 真出现、默认色真消失；再造一份坏配置，断言
  **仍能进编辑器**且消息行有 `theme: ` 前缀。
- `test/lib/tty_home.sh`：**每个起真二进制的 tty 脚本自己**把 `HOME` 指向自己的临时目录（挂在该脚本
  已有的 `trap EXIT` 上）。理由是一次真实的教训：隔离若只写在 `run_all.sh` 里，`make test` 是绿的，
  而用户单独跑 `sh test/tty_m1_exec.sh` 会读到开发机真的 `~/.adme/config.toml` ⇒ 断言全红但代码没错。
  **测试的可信度不能依赖于"谁调用了它"。** 顺带一条纪律：测试与验证**绝不往真 `$HOME` 写任何东西**。

**怎么换配色（用户视角，三步）**：

1. `~/.adme/config.toml` 里放形状 A 或 B（上面两段可直接抄）；
2. 改值 → 重启 adme 看效果（本阶段没有热重载；`ConfigUpdated` 那条路留给 C4/之后）；
3. 想撤回内置默认：删文件，或注释掉整个 `[colorscheme]` 段。

C3 起 tree-sitter 把 capture 名（`keyword`/`string`/`comment`/…）直接当 tag 用，所以今天写在
`[colorscheme.syntax]` 里的那些键，**语法高亮一上线就自动生效**，不需要第二套配置口径。

### 4.7.13 tree-sitter C 桥（C3a：运行时静态链、grammar 走 dlopen）

用户 2026-11-22 定：**不自建 grammar、不自己编 parser**。机器上 ad 已经装好的
`~/.ad/tree-sitter/parsers/*.so` 与 `~/.ad/tree-sitter/queries/<lang>/highlights.scm`
就是产品形态——拷到 `~/.adme/tree-sitter/` 即可用；第一批语言 = ad 已有 parser 的那 7 个
（`c`/`go`/`json`/`markdown`/`rust`/`scheme`/`tinyactor`）。

**形态照抄 ad（`~/project/ad/src/syntax/ts.rs`），只有链接方式因语言不同而不同**：

| 环节 | ad（Rust） | 本仓（Ta + C） |
|---|---|---|
| 运行时 | `tree-sitter` crate 的 `build.rs` 用 cc 编 C runtime，**静态链进二进制** | `lib/ts.dylib` 静态链 brew 的 `libtree-sitter.a`（0.25）。`otool -L` 只有 `libSystem`，**无 `libtree-sitter*.dylib`** |
| grammar | `libloading` dlopen `<parser_dir>/<lang>.so`，取 `tree_sitter_<lang>` | 同：`dlopen(RTLD_NOW\|RTLD_LOCAL)` + `dlsym`；`.so` 后缀在 macOS 上也**不改** |
| ABI 闸 | `abi_version() < MIN_COMPATIBLE_LANGUAGE_VERSION` ⇒ 报错 | 同，区间 `[13,15]`，错误里带**实际版本与区间** |
| query | 读 `<query_dir>/<lang>/highlights.scm` | 同 |
| 取哪段 capture | `ts_query_cursor_set_byte_range(可见区)` | 同 + 再按 `from <= start_byte < to` 二次过滤（cursor 的 byte range 单独用不够精确） |
| 增量 | `ts_tree_edit` + 复用旧树 | **第一批不做**：按「文本逐字节相等」缓存上一棵树，编辑后才重 parse。增量是 C3b/之后的优化项 |

**接口（只两个函数，失败一律是字符串，不许退出进程）**：

```
ts.open(so, lang, query)          -> "ok|<handle>"            | "err|<code>|<detail>"
ts.captures(handle, text, from, to) -> "ok|<has_error>|<caps>" | "err|<code>|<detail>"
<caps> = "<start_byte>,<end_byte>,<capture_name>;..."        // 只有字节偏移，行/列换算归 Ta 侧
```

- 错误码：`bad_args` `oom` `bad_lang` `no_so` `no_symbol` `abi` `set_language` `query_read`
  `query_compile`（带 `TSQueryError` 与字节偏移）`bad_handle` `parse_failed`。
- `<handle>` 是进程生命周期注册表里的整数 token：**同一个 `(so, lang, query)` 三元组复用**
  （不重复 dlopen、不悬空）；`dlopen` 句柄**永不 close**，与 ad 的 `_lib` 字段同构。
- `has_error` 来自 `ts_node_has_error(root)`：**有语法错照常返回 capture**，高亮不因半截代码熄灭。
- `from/to` 先夹到 `[0, len]`，反向区间自动交换；空文本、`from==to`、越界都只是"返回更少的 capture"。
- **谓词不求值**：`#eq?`/`#match?` 能编译、枚举不崩，但没有上下文可求值——与 ad 的
  `SUPPORTED_PREDICATES = []` 同口径，求值留给接入方（本阶段不接）。
- **为什么在句柄里缓存 parse**：C3b 会对**同一快照的多个可见窗口**反复查询；按文本逐字节
  相等命中，多窗口只 parse 一次，编辑后自然失效。另一个候选（一次返回全量 capture、Ta 侧筛）
  会把整份 capture 列表编码成大字符串再逐窗口重扫，不划算。

**与 §4.7.10 的两处有意差异（记录在案，不是遗忘）**：

1. §4.7.10 写「grammar 缺失 ⇒ 正则兜底（ad 的 `re.rs`）」；**本阶段不做 regex 兜底**（用户 2026-11-29 再次裁定：没有 grammar 无法兜底，M4 验收行同步移除该要求），
   降级终点是"这篇不高亮"。理由：用户这一批语言都有真 grammar，兜底表没有验证对象，
   先按 §4.7.10 的性能闸口径走最简降级。
2. §4.7.10 写「`ts_tree_edit` 增量 + 只重解析可见区」；**本阶段先按"缓存整棵树 + 编辑后全量
   reparse"**，因为实测（下表）100KB 以内还在交互预算内。增量是否必要，由 C3b 接进事件循环后
   的按键延迟实测决定。

**性能（raw runtime，`tinyactor` grammar + `tinyactor/highlights.scm`，同机）**：

| 输入 | parse | parse + 全树 query |
|---|---:|---:|
| `test/replay/burst-1k.jsonl`（21 KB，json） | 2.1 ms | 3.9 ms |
| 合成 100 KB | 5.2 ms | 9.3 ms |
| `app/editor.ta`（239 KB，仓内最大） | 11.1–12.8 ms | 18.4–20.9 ms |
| 合成 1 MB | 48–54 ms | 80–95 ms |

结论直接决定 C3b 的形状：**≤100KB 可以每帧全量重算；239KB 已破 §8 L2-12 的 16ms 按键预算；
1MB 必须降级**。所以接线时"可见区裁剪 + 缓存 + 超阈值降级无高亮"是硬要求，不是优化项。

**测试怎么咬住它**（`test/ts_test.ta`，纯 Ta，不依赖用户机器资产）：

- fixture 进仓库：最小 parser `test/fixtures/ts/json.so`（34KB，来自 `~/.ad/tree-sitter/parsers/`，
  sha256 记在报告里）+ 它的 `highlights.scm` + 一个 61 字节 `.json` 样本；另有坏 query、
  带谓词的 query 各一份。
- 断言**精确三元组**（窄区间 `[20,32)` 的 4 条 capture 的字节区间与名字），不是"颜色好像变了"。
- 错误路径逐条：无 `.so`、找不到符号、query 读不到、`query_compile` 带偏移、坏语言名、坏 handle。
- 边界：空文本、`from==to`、`to` 越界、反向区间、同一句柄重复调用结果一致。
- 未覆盖（明写在测试输出与报告里）：**ABI 不符**在本仓 fixture 里构造不出来（只保留 C 侧检查）；
  `~/.adme/tree-sitter/` 真实资产不存在时那条测试显式 SKIP。

### 4.7.14 高亮接线（C3b：每帧只喂「可视行 + 上方有界上下文」）

C3a 的桥只有 parse + query 两个原语，没有编辑器耦合；C3b 决定"每帧 parse 哪段、capture 怎么落到
24 行屏幕上"。结论：**永远不 parse 全文**，也不做增量树——每帧喂一个有界窗口，成本与文件大小解耦。

**窗口与三个闸**（`app/syntax.ta`，常量集中在文件头）

| 名字 | 值 | 作用 |
|---|---:|---|
| `CTX_LINES` | 512 | 窗口总行数 = 可视行 + 上方上下文行（`min(可视行数, …)` 兜底：可视区比它高时取可视行数） |
| `CTX_BYTES` | 32768 | 窗口拼接后的字节上限，超了本帧不喂 parser |
| `LINE_CAP` / `FILE_CAP` | 4096 / 4 MB | 单行超长 / 文件过大 ⇒ 本帧无高亮（一行 4MB 的 minified 文件不值得 parse） |
| `FRAME_BUDGET_MS` | 16 | 兜底：整帧超预算就返回空 runs，宁可无色也不拖慢按键 |

**为什么需要"上方上下文"**：从 `/*` 块中部开始一屏时，可见行本身不含任何 opener，
只看可见区会把它 parse 成垃圾（实测：40 行块注释从中段起屏，会冒出 4 种以上颜色）。
所以窗口向上取 `CTX_LINES - 可视行` 行；**parse 的是整窗，进 Ta 的是只与可视区相交的 capture**。

**overlap 语义不是可选项**：`ts.captures_overlap()`（`src/ts.c`）比 `ts.captures()` 多一条判定
`eb <= from || sb >= to ⇒ skip`——**起点在 from 之前、终点跨过 from 的节点（块注释/多行字符串）
必须算命中**，否则上一条的修法等于没修。`ts_query_cursor_set_byte_range` 单独用不够精确
（它按节点起终点筛，会漏掉这类跨边界节点），二次过滤是硬要求。

**每帧的 5 步**（`syntax.frame_query`）：`detect` → `ts.open`（进程级注册表，非每帧成本）→
`captures_overlap(整窗文本, 可视区字节区间)` → 只把跨可视行的 capture 换算成 `SynRun(line, col, len, tag)`
→ `merge_runs` 把语法 run 排到最底层。屏幕上是一条 run 列表，语法层与 search/选区/dot 的合并规则见 §4.7.11。

**性能（同机、真资产、`tinyactor` grammar，`app/editor.ta` 5628 行 / 240 KB，21 行 × 80 列，1000 帧）**

| 滚动位置 | p50 | p95 | runs 非空 |
|---|---:|---:|---:|
| 首屏 | 1.0 ms | 1.0 ms | 1000/1000 |
| 25% | 1.0 ms | 1.0 ms | 1000/1000 |
| 50% | 1.0 ms | 1.0 ms | 1000/1000 |
| EOF | 0.9 ms | 0.95 ms | 1000/1000 |

1 MB 合成文件同量级（0.9–1.1 ms）；100 KB 也是 1.0 ms 一档。**帧成本与文件大小无关**，
因为窗口恒定 512 行 / ≤32 KB，而 `ts.captures_overlap` 按文本逐字节缓存上一棵树，
按键时窗口文本变了就重 parse **一窗**（不是一文件）。

**踩过的坑（写在这里免得后人再踩）**：第一版把「可视区」算成"整个窗口"（`skip=0` 时两者等价），
于是 512 行窗口回吐 1500+ capture，而 capture→run 的换算对每个 capture 都走完 512 行 ⇒
O(capture × 上下文行) ≈ 70 万步 ⇒ **首屏 630 ms 后触发预算闸，整帧静默无色**（不报错、不降级提示）。
小文件测试全绿（整窗==可视区，走不到这条慢路径），只有拿 240 KB 真文件在首屏才炸。
现在的形状：capture 的取用范围 = 可视行字节区间（不是窗口），行span/列游标每帧只算一次，
成本 = O(触及可视行的 capture × 可视行数)。**回归测试**：`test/syntax_test.ta` 的
`large frame has runs at top=0/200`（512 行 ctx / 21 行可视，断言 runs 非空 + 耗时 < 8 ms）、
`test/tty_c3_hl.sh` 的 `large file first screen / middle / EOF keeps syntax colour`（生成 ≥3000 行文件）。

**开关与降级**：`md=="term"`（真 TTY）才 `syntax.load()`，其它入口（`--virtual`/`--replay`/`--headless`）
走 `syntax.off()`——所以既有 84 个非 tty 用例的帧逐字节不变（golden/replay 全绿是这条的直接证据）。
`parser_dir`/`query_dir` 默认 `~/.adme/tree-sitter/{parsers,queries}`，由 `~/.adme/config.toml` 覆盖（§4.7.12）。
资产缺失时只有**显式配置**的语言报一行 `syntax: <lang>: <reason>`，内建默认表静默跳过（不许因为
用户没装 parser 就把编辑器变吵）。

**未覆盖（明写）**：① 增量 parse（`ts_tree_edit` + 复用旧树）没做——第一个 ☰ 键就会让窗口文本变、
缓存全失效，收益要等"大窗口 + 逐键"实测再定；② ABI 不符的 parser `.so` 在本仓 fixture 造不出来
（C 侧检查在，只有真实资产能触发）；③ 用户自定义 `[filetypes.*]` 新增语言的端到端 tty 用例只覆盖
内建 7 个 + 配置覆盖路径（单测里覆盖）。

### 4.7.15 用户键位与两个内建 leader 命令（B3-2）

本节是 §5.1 清单的**可执行扩展口径**：清单仍是默认键位的唯一权威；用户只能**覆盖**，不能新增清单外
的内建键。配置只在真 TTY（`md=="term"`）启动时读一次，虚拟/replay/collect 完全不读，所以既有
golden/replay 帧逐字节不变（同 §4.7.11/§4.7.13 的 `md` 闸）。

**文件与文法**：`~/.adme/config.toml` 的 `[keys.normal]`，键是 TOML 带引号字符串，值是内联表。
键串按 ASCII 空格分 token：

- 首 token 为 `<space>` ⇒ leader 序列，后面的 token 依次是路径；`"<space> f f"` ⇒ 表行
  path=`f`、key=`f`（任意深度，沿用 §2.1.6 的数据表语义，没有二层限制）。
- 单个可打印字符（`N`、`>`、`<`、UTF-8 单字）⇒ NORMAL 直接键覆盖。
- `C-<x>`（`x` 为 ASCII 字母）⇒ 解码成 `input.Ctrl(code)`，与 `C-f` 等既有控制键同命名空间。
- 特殊键名 `<enter>` `<tab>` `<bspace>` `<esc>` `<up>` `<down>` `<left>` `<right>` `<home>` `<end>`
  `<pgup>` `<pgdn>` `<del>` `<backtab>` 与 `<space>` 由 `app/input.ta` 的**同一张名字表**解码
  （`named`/`event_name`）；`<page-up>`/`<page-down>` 是 `<pgup>`/`<pgdn>` 的别名。表外的名字 ⇒
  该条跳过 + 启动状态行一条 `keys: ...` 提示，不崩。所有坏条目（以及可能的 theme 错误）合并成
  **一条单行** `EdStartupMsg`，条目间用 ` | ` 分隔、裸 `\n` 一律替换掉——状态行的模型是「Row 是一行」，
  不能让消息把屏幕上滚、顶掉 header；每条消息的全文仍在字符串里，单测逐条核对。

值三选一：`{ run = "<program>" }`、`{ send_keys = "<key…>" }`，或 `{ builtin = "<动词>" }`（**B3-5 新增**：把内建动作挪到任意键路径。**B3-6 扩集**：动词 = **全部内建 leader handler**（`win_*` 全家族 + `open_file` + `sel_to_term`，见 §5.1 leader 表），`_` 规范形与 `-` kebab 形都收（`win-split-h` = `win_split_h`），B3-5 首批三个 kebab 名（`plumb`/`open-file`/`sel-to-term`）原样兼容；分发走与默认键**同一个**具名 handler，只挪键不换语义。未知名仍走 `keys: <键>: unsupported binding` 单行错误）。`send_keys` 的值按同一文法再解码：
`<...>`/`C-x` 各算一键，裸可打印串按 UTF-8 码点逐字展开（`gg` = 两次 `g`），空格分 token；
全是不可识别名字的值 ⇒ 跳过并提示。既不是字符串、`run`/`send_keys`/`builtin` 同时出现两个或以上、或都没有、或 `builtin` 的值不在动词集合内 ⇒ 跳过并提示（同一 `keys: <键>: unsupported binding` 型单行消息）。沿用 §4.7.12 的容错：坏条目跳过，其余条目照常生效，编辑器照常起。

**优先级与分发形状**：用户绑定先查（单键走 `handle_key` 的一层查表，leader 走同一张表的
`user_leader_step`），命中即不再进 `normal_ev`/`leader_table()`；未命中才走原封闭清单。所以
`SPC f f` / `SPC o t` 被用户重绑时内建让位，且大分发器不为这两键增加 `if`。

**动作语义**：

- `run` = 把 `<program>` 交给唯一的 exec actor（`ExecReq(script, wd, XAppend)`，`sh -c`、异步、串行、无看门狗、
   child 自己的 shell 内 `exec 2>&1`），stdout+stderr 一起流进 `+output`；编辑器只发消息，不轮询、
    不等待。cwd 跟随焦点 buffer（文件 buffer ⇒ 所在目录，目录视图 ⇒ 所列目录，无路径
  buffer ⇒ 调用方 cwd；见 §4.6 的 ADME_CWD 段）。
- `send_keys` = 解码后的 `input.Event` 一次性喂回 `feed()`（与 replay/虚拟键同一入口），可以拼出
  leader 序列。深度封顶 1：展开出的键若又命中另一条 `send_keys` 绑定，该次展开被忽略并写状态行，
  防止自环；命中 `run` 绑定仍允许执行。
- `builtin`（**B3-5 新增**）= 调用与默认键完全相同的内建 handler（`plumb` ⇒ `do_plumb`、
  `open-file` ⇒ `builtin_open_file`、`sel-to-term` ⇒ `builtin_sel_to_term`），所以重绑只挪键位。
  嵌套守卫沿用 `send_keys` 的深度封顶语义：`send_keys` 展开出的键（depth == 1）若命中一条
  `builtin` 绑定，该次触发被忽略并写状态行（`builtin: nested binding ignored`）——builtin 动作
  不得经注入事件循环触发；真键（depth 0）不受影响。

**env 传递（无 `os.setenv`）**：`scripts/adme` 在 exec 编辑器前把自己的绝对路径 export 成
`ADME_CLI_CMD`；main 把 `ADME_9P_PATH`（9p opt-in 时非空）与读到的 `ADME_CLI_CMD` 交给编辑器，
编辑器在每个 `run` 前拼 `export NAME='…'; ` 前缀（POSIX 单引号转义）交给 `sh -c`，因此 run 出来的
脚本及其子进程都能用 `"$ADME_CLI_CMD" -9p write /ctl`。**tmux popup 是例外**：真 tmux 只把 server env
白名单传给 popup 命令，这两个自定义变量到不了 popup 的 bash；所以 `SPC f f` 把同样的 `export` 前缀
（与 `env_prefix` 同一套单引号转义）**嵌进 `bash -c` 的程序文本**里，整个程序文本再作为一个单引号
转义的 argv 项交给 tmux。裸 tinyactor 启动时两个 env 都可能缺，run 机制照常，只是依赖它们的两个内建按
下面规则降级。回写只有 9p ctl `open-here` 一条通道。`open-here` 与该 popup 绑定：把输入路径（已由 popup 折叠为绝对）加载进**一个新 buffer actor**，并在**当前聚焦窗口**显示它；旧 buffer（含未保存修改）写入 buffer registry，可经 `SPC b` / `ctl display` 找回。无分屏、wid 与焦点不变（与 `buf-create` 同一条路径）；通用 `open <path>` 仍是另一条独立 ctl 动词，语义不变：路径已在窗则聚焦，否则新建窗口+新 buffer，供外部 9p 客户端与 plumber 使用。

**内建 `SPC f f`（找文件）**：条件 = `$TMUX` 非空、`ADME_CLI_CMD` 非空且 9p 已开。popup 的
**基准目录跟随焦点 buffer**：文件 buffer ⇒ 该文件所在目录（裸 `deps.ta` 就在它旁边补全和命中）；
目录视图 ⇒ 所列目录本身（与 plumb 的 B3-18 口径一致）；无路径 buffer ⇒ 回退调用方 cwd
（`ADME_CWD`）。程序形状（tmux 收到的 argv）为：

```
argv:    display-popup -E -d <基准目录> bash -c <program>
program: export ADME_9P_PATH='…'; export ADME_CLI_CMD='…'; p=; read -e -p "open file> " p || exit 0; [ -n "$p" ] || exit 0; case "$p" in ~*) ;; *) case "$p" in /*) ;; *) p="$PWD/$p";; esac; if [ -d "$p" ]; then p=$(cd -- "$p" && pwd -L) || exit 0; else d=$(cd -- "$(dirname -- "$p")" 2>/dev/null && pwd -L) && p="$d/$(basename -- "$p")"; fi;; esac; printf "open-here %s\n" "$p" | "$ADME_CLI_CMD" -9p write /ctl
```

`<program>` 是一个 POSIX 单引号转义后的 argv 项（外层再转义一次，路径含空格/`'` 也安全）。
`<基准目录>` 在 editor 的 `sh -c` 里展开成上表规则的绝对路径；popup bash **在写 ctl 前自己把
非绝对、非 `~` 的输入转成 `$PWD/$p`，并用 `cd + pwd -L` 把 `.`/`..` 文本折叠掉**（bash 会
校验折叠结果；symlink 拼写不变，新 buffer 的路径稳定；父目录尚不存在的新
文件保留原样）。折叠是**必须**的：目录视图会原样存下 ctl 收到的路径，下一次 popup 的
`-d`/`$PWD` 继承它，不折叠则 `/x/./../x` 形态逐跳累积。`/ctl open` 对其他 9p 客户端保持
「相对 = 调用方 `ADME_CWD`」的契约不变（`fs_open`/`caller_path` 未动）。**不再**有「popup
里的 bash 从继承 env 拿到变量」这回事（真机白名单会丢掉它们）。空输入或 `read` 失败
（取消）⇒ 不写 ctl、零副作用。

任一前置不满足 ⇒ 状态行 `SPC f f: needs tmux / run via scripts/adme with -9p`，零副作用。

**内建 `SPC o t`（选区 → 新终端）**：条件 = `$TMUX` 非空。dot 必须是字符/行选区（`v`/`V`），
裸光标与空选区 ⇒ 状态行 `SPC o t: no selection (v or V first)`，零副作用（与 `@` 同屋规）。
选区文本按 POSIX 单引号规则转义后作为 `sh -c` 的**一个参数**传给：

```
new-window -c "$PWD" -- sh -c '<选区单引号转义后的原文>'
```

`top`、`cargo run`、带空格/单引号的命令都不被二次解释；无 tmux ⇒ 状态行
`SPC o t: needs tmux`，零副作用。

### 4.7.16 Plumber：`K` 的进程内规则引擎（B3-3）

本节是 §5.1 中 `K` 的可执行口径。Plumber 是**进程内纯规则表**：`K` 给一份文本，规则表返回
一个动作，编辑器自己施加该动作。引擎不起常驻子进程、不轮询；只有 `exec` 动作经 B3-2 的**唯一**
exec actor 起一条 `sh -c`，异步、stdout/stderr 流式进 `+output`（§4.7.1/§4.7.2）。

**取材**：NORMAL 模式下 dot 选区非空 ⇒ 直接取选区字节；空 ⇒ 走 `expand_sel`（与 `w`/`b`/`*`
同一套词分类，光标在词中间取所在词，含 `/`、`:` 的路径/URL 按整串取）。载荷 = 取材结果去首尾
空白后的串；取到空串 ⇒ `plumb: empty dot` 状态提示 + 零副作用（与 `@` 裸光标同屋规）。

**配置文法**（`~/.adme/config.toml`，与 `[keys.normal]` 同一文件、同一次加载；只在真 TTY 读）：

```toml
[plumber]
defaults = true          # false = 整组内建默认规则关闭
open_cmd = "open"        # URL/mailto 内建规则用的命令，可改（如 xdg-open）

[plumber.rule.<名字>]    # 每条规则一个表；名字用于报错定位
pattern = "^https?://"   # vendored regexp 子集：字面量、. [...] ^ $ | () * + ?
action = "exec %s"       # open | open-line | exec <cmd>（<cmd> 里每个 %s 都替换）
```

**不支持 `[[array of tables]]`**（§4.7.12 的 TOML 子集裁定）：多条规则写成多个
`[plumber.rule.<名字>]`。用户规则**按文件出现顺序**先匹配，内建默认在后，**第一条命中即止**；
坏条目（pattern 编译失败、缺字段、未知 action、`defaults`/`open_cmd` 类型错）**逐条跳过**并在
启动消息行汇成 `plumber: <名字>: bad pattern|bad action`（与 §4.7.12 的容错口径同款），不挡启动、不崩。

**动作种类**：

| 动作 | 语义 |
|---|---|
| `open` | 复用 B3-1 ctl `open`：路径已在窗 ⇒ 聚焦既有窗，否则新窗；不另起一套 open |
| `open-line` | `<路径>:<行号>`：按上面语义 open 后，用现有 `addr` 行寻址（`fs_range`/`fs_set_dot`）把 dot 定到该行；行号越界 ⇒ 焦点留在已开/新开窗 + `plumb: bad line: <N>`，不崩 |
| `exec <cmd>` | 每个 `%s` 换成载荷的 POSIX 单引号安全转义（含 `'` ⇒ `'\\''`）；整条脚本经 exec actor 执行 |
| 无命中 | `plumb: no rule for <载荷前 24 字节>`，正文/焦点/子进程全部零副作用 |

**内建默认规则**（`defaults = false` 可整体关闭；路径存在性才放行）：

1. `https?://…` / `mailto:…` ⇒ `exec <open_cmd> %s`（默认 `open`，macOS `open`；命令可配）。
2. `<路径>:<行号>`（行号为 ≥1 的十进制数，路径部分按第 3 条的存在性判）⇒ `open-line`。
3. 路径形态且存在：先按绝对/`~/` 展开，再相对编辑器 cwd，最后相对当前 buffer 所在目录 ⇒ `open`。
4. 以上都不命中 ⇒ no rule 状态行。

**与 ad 的对齐表**（ad `src/plumb.rs` + `data/plumbing.rules`，只读参照；ad 共 6 条默认规则）：

| ad 规则 | adme 处置 | 理由 |
|---|---|---|
| URL ⇒ `xdg-open` | **取**（内建第 1 条，命令改 `open` 且可配） | 同一路由意图；平台命令不同，用 `open_cmd` 抹平 |
| `file:line:col` ⇒ edit + `addr` | **取，缩到 `file:line`**（内建第 2 条） | 有意范围裁定：`K` 的定位口径是行，列寻址不进本期；路径存在性判与 addr 行寻址照做 |
| git commit（`data from git …`） | 不取为内建；用户可用 `exec` 规则自己配 | 机制不适用：ad 依赖 `data from` 把外部命令输出**改写载荷** + `$wdir` 变量，本引擎只做「匹配 → 动作」，不做载荷改写/变量表 |
| 图片 ⇒ 图片 viewer | 不取为内建；用户可用 `exec open %s` | 有意范围裁定：viewer 归属用户机器，内建只负责 URL 与编辑器内打开 |
| PDF ⇒ `zathura`/`xdg-open` | 不取为内建；用户可用 `exec` 规则 | 同上；`arg isfile` 判据已由内建路径规则的 `file.exists` 覆盖 |
| man 索引 `name(section)` ⇒ `data from man …` | 不取 | 机制不适用：依赖 `data from` 生成合成数据 + `action=showdata` 属性，本引擎无属性/合成数据通道 |

ad 的 `src`/`dst`/`attrs`/`wdir`/`cur` 消息头与变量替换也不搬到 adme：`K` 的载荷只有文本，
cwd 与 buffer 目录由编辑器在调用 `choose` 时直接给出（§4.7.16 配置文法不含这些字段）。

### 4.7.17 Bracketed paste：事件派发位置与三模式语义（B3-7）

输入解码属 `app/input.ta`（既有 `ESC[200~ … ESC[201~` → `Event::Paste(text)`，大粘贴分块，
体内裸 ESC 不成键），本节的裁定只在编辑器侧：**Paste 是数据，不是按键**。

**换行归一化（B3-16）**：终端把粘贴里的 Enter 发成 CR（常为 CRLF），而不是 ground
路径的 `Key("enter")`。`input.ta` 在生成 `Paste(text)` 前把 `CRLF`/裸 `CR` 归一成 `LF`，
否则 buffer 里会得到不被行索引识别的 0x0d：多行塌成一行、行号与光标全错。归一化在
事件边界完成（分块跨 `CR`+`LF` 也覆盖），编辑器侧仍逐字插入、不重新解释负载。


**派发位置**：`app/editor.ta` 的 `handle_ev`（非 key 事件入口）在 `handle_key` 之前匹配
`Paste(txt)` → `paste_ev`。因此粘贴负载不进 `keyscfg.match_single` / leader / `key_id`：
用户绑定、leader 与被粘贴的 `i`、`:`、`ESC` 等字节互不干扰；input.ta 的解码语义与
B3-2 键位表均未改。

| 模式 | 语义 |
|---|---|
| INSERT | `BInsert(d, payload)` 逐字插在光标处；光标落在插入字节**之后**（`d + len`）；保持 INSERT |
| NORMAL | 同样逐字插入（**不执行 vim 命令**）；光标落在插入字节之后，保持 NORMAL（后续分块自然续接）；不进选区操作 |
| CMD | 原样 append 到命令行缓冲 `ci`，保持 CMD（`ESC` 不退出命令行）；文档零改动 |

空负载是 no-op；`+output` 焦点窗拒绝文本变更（走既有 `ro_refuse`），与其他写入同源。
分块到达的粘贴按 `input.ta` 的每块一个 `Paste` 事件逐块插入，编辑器不按字节重解释，
不合并、不解码、不丢字节（含换行/制表/UTF-8/裸 ESC）。验证：`test/paste_test.ta`
（三模式 + 特殊字节 + 10240 字节分块）与真 pty `test/tty_b3_7.sh`（fixture HOME、
`:w` 后逐字节比对，NORMAL 下的 `i` 绑定 tripwire）。

### 4.7.18 `y` 寄存器与系统剪贴板边界（B3-8）

**`y` 是只读的 `d`**：NORMAL 下 `y` 是操作符（`yw` / `yj` / `y$` / `yy` / `yf` / `yG` 等，motion 集合与 `d` 对齐），VISUAL（`v` / `V`）下 `y` 直接复制当前选区并退出选区。它写入的**就是 `p` 读的同一个寄存器**：charwise 写 `RegChar`，linewise 写 `RegLine`，`p` 的粘贴规则完全不变（linewise 粘下一行、charwise 粘在光标处）。count 照旧作用于 motion（`2yw` / `2yy`）。

- **不写 buffer**：`y` 不发 `BufMsg`、不建 undo 事务、不动 dot/选区字节；空目标或非法 motion 保留旧寄存器并只重绘一帧，Esc 取消 pending 操作符。`+output` 上同样安全（2026-11-24 起 `+output` 可编辑，`y`/`p` 走通用路径）。
- **不碰既有键位**：`x` / `d` / `p` 行为不变，B3-6 的 `SPC w -/_` 等绑定不变；`y` 只占 `key_id()` 新 id 52 与 count 前缀豁免。
- **与任务卡的描述差异（以代码为准）**：卡里说「`dd` 填充 RegLine」已过期——实现中 `x` 和两次 `d` 都写 `RegChar`，linewise 寄存器来自 `V` + `d`（§4.7.4）。`y` 按**现存 `d` 的真实语义**对齐：`V` + `y` / `yj` / `yy` 写 `RegLine`。

**系统剪贴板是编辑器外部的边界，不是新键位**：`contrib/adme-copy` 从 9p `/index` 的焦点行读 wid、从 `/<wid>/xdata` 读选区，经临时文件原样喂给 macOS `pbcopy`（保留尾部换行 / 空行 / UTF-8 字节）；空选区报错且不碰剪贴板。`/index` 的 path 列是自由文本（可空、可含空格），焦点一律**从右往左**取末列（同一修正也用于 `adme-ai-send`），但 `/index` 输出格式本身不变。

- Cmd/Ctrl+C 属于终端 / tmux copy mode，编辑器收不到该键，所以**不直绑 Cmd+C**，也**不设默认键**：用户自行配 `"<space> y" = { run = "sh ~/.adme/contrib/adme-copy" }`（见 `contrib/README.md`）。
- Cmd+V 能用是因为 B3-7 的 bracketed paste（§4.7.17）：系统剪贴板 → 终端 → `Paste(text)` 事件 → 逐字插入，编辑器不把负载当按键。
- 本次只做 `pbcopy`，不做 OSC 52 / 编辑器内建剪贴板；脚本无编辑器改动，`--sock` / `--cli` 可在 run shell 外显式指定。

## 5. 验收场景（P0）



### 5.1 M0 键位清单（审查 M6；R3 起：**清单是权威，spec 是它的可执行化**）

**清单演进规则（R3 立）**：本节清单是键位的**唯一权威**；`app/editor.ta` 的 `key_id()` 只是它的
可执行化（封闭清单，清单外返回 0 = 忽略）。**扩展键位必须先改本节**，再让实现跟上；反过来，
实现里出现本节没有的键位即违约。新增/删除键位时必须同步修正受影响的条文（§4.7 里程碑表、
下面各 Feature 段、本节的"清单外"名单），保持文档自洽。

- **NORMAL**：`h j k l` 移动；`w b e` 词移动（`w` 下一个词首 / `b` 上一个词首 / **`e` 词尾**，M3.5 新增，语义见下）；`0 $` 行首尾；**`^`** 行内首个非空白；`gg G` 文件首尾；**`d`** 删光标处一个字符（`x` 是它的别名）；
  **`space`** 前缀键（leader；**M1 新增**，语义见下）；
  `i a` 进 INSERT；**`I`** 行首首个非空白 + INSERT、**`A`** 行尾 append + INSERT（**B1 新增**，2026-11-20 用户点名，语义见下）；`u` undo；**`ctrl+r`** redo（**M1.5 U1 新增**，G2：重放被 `u` 掉的事务，见 §4.3）；`n` 下一匹配；`:` `/` `?` 进命令行/正向/反向搜索（**B3-9b 新增 `?`**，方向记在模式里，`n` 沿当前方向、`N` 反向）；**行删除走 `V` `d`**（先选行再删；`dd` 已退役，理由见 §4.7.4）；
  **`p`** 粘贴最近一次删除；**`o`** 在光标行下方开新行并进 INSERT、**`O`** 在光标行上方开新行并进 INSERT（**B1 新增**，语义见下）；**`ctrl+e` `ctrl+y`** 视口下/上滚一行、
  **`ctrl+d` `ctrl+u`** 视口下/上翻半屏、**`ctrl+f` `ctrl+b`** 视口下/上翻一屏（B4 新增，语义见下）；
    **`@`** 执行 dot（**M1 新增**，语义见下与 §4.7.1）；**`|`** dot 喂 stdin + stdout 替换 dot（**M1 新增**，§4.7.2）；
        **`v`**（charwise 选择）/ **`V`**（linewise 选择，即**选行**）/ **`*`**（ExpandDot）（**M1 新增**，§4.7.3）；
  **`K`**（plumb 光标下的词 / 非空选区；**B3-3 新增**，§4.7.16）；
  **`SPC f f`**（tmux popup 找文件，经 9p ctl `open-here` **在当前窗口显示新 buffer**：不开新窗、wid 不变、旧 buffer 保留；**B3-2 新增**，§4.7.15）、
  **`SPC o t`**（选区文本进 `tmux new-window` 执行；**B3-2 新增**，§4.7.15）；
    上面三键都是**默认键**：`[keys.normal]` 的 `{ builtin = "plumb" | "open-file" | "sel-to-term" }`
  （**B3-5 新增**，§4.7.15）可把各自的内建动作重绑到任意键序——默认键保持不变，用户绑定
  查表在先；显式重绑同一键（如 `"K"`）才覆盖默认。**B3-6 起** `builtin` 动词扩为全部 leader
  handler（含 `win_*` 全家族，kebab 形兼容，见 §4.7.15），所以上面所有 `SPC w …` 键同样可被
  `{ builtin = "win_split_h" }` 等重绑到任意键序。
  行号列与水平滚动是**显示层**行为，不新增键位（`0` 兼做 `lft` 归零，§4.8）；
    **`SPC b`**（**B3-9b 新增**：列出并切换已打开的 buffer，见下）；
    **`d`** / **`c`** / **`x`** 在**非空选区**下 = 删除 / 删除并进 INSERT / 删除（`x` 是 `d` 的别名）（**M1.1 新增**，§4.7.4；空选区下 `d` 删一个字符、`c` 改一个字符（= vim 的 `s`，**不单设** `s` 键））；**`SPC w c`** 关闭焦点窗（**M1.1 新增**，见下）
- **INSERT**：可打印字符（含 `d` `p` `o`——模式决定语义，INSERT 里它们永远是普通字符）、
  Enter、Backspace、Esc、**`^C`**（退出 INSERT：与 Esc **同一条退出路径**，连 undo settle 一起等价，
  M1.5 U2 新增）、**Tab**（插入一个 `\t` 字节；B4 新增，语义见下）
- **命令行**：`:` 后接 `w` `w <path>`（**M3.5 新增**：导出到任意路径，只读/无名字 buffer 唯一的
  写出路径，一次性且不改 buffer 的 `path`/`dirty`，§4.7.1）`q` `q!` `wq` `kill`；
  **`oclear`**（**M3.5-D 新增**：清空 `+output` 内容与其 undo 历史，不关窗、不动 `path`/`dirty`，§4.7.1）；`/` 后接模式 Enter 跳转、Esc 取消；`?` 后接模式 Enter 反向找上一个匹配、Esc 取消（**B3-9b 新增**，语义见下）
  （`kill` = 杀掉当前正在跑的子进程，**M1.1 新增**，语义见 §4.7.4）
- 清单外一律 backlog（B4 后仍未做：`yy`、多 buffer、OSC 52 剪贴板、
  `ctrl+o`/`ctrl+i` 跳转表与 `zz` 系列、`}`/`{` 段移动；**M1 后仍未做**：窗口菜单其余项
  `SPC w s`（分割）/`SPC w h l`（左右窗）、which-key 提示和 `SPC b` 多 buffer 菜单（**B3-9b 已落地**，见下）；
      **用户自定义键位（emacs 式 `define-key` 那一档）已在 B3-2 落地**：`[keys.normal]` 的默认键表仍由本节权威给出，用户绑定只做「查表在先」的覆盖，见 §4.7.15）

- ESC 与转义序列消歧超时 **40ms**（input.ta 状态机参数）

**R3 新增键位语义**（用户可见行为，逐条可测；实现在 `app/editor.ta`）

- **`V` `d`（删当前行，linewise）—— M1.1 起行删除的规范写法**（`dd` 已退役：`d` 现在自己就是一个动作，`d` `d` = 删两个字符；理由见 §4.7.4）：`V` 先把光标行选成 linewise 选区（含行尾换行），`d` 再删它。删掉光标所在行的**行内容**，以及该行的**行尾换行**——删除区间是
  "本行行首 → 下一行行首"，所以**本行带换行符时缓冲确实少一行**；而落在**末尾无换行的末行**时那里
  没有 `\n` 可删（`a\nb\nc` 在 `c` 上 `V` `d` ⇒ `a\nb\n`，**可见行数不减少**：空出来的那一行还在）。
  被删文本进**删除寄存器**（linewise）供 `p` 用。光标落到**被删行上一行的行首**——正是
  `p`（"粘到当前行下方"）能把该行放回原处的位置，于是非首行的 `V` `d`+`p` 是 **round-trip**
  （行序与内容等价）。被删行是**首行**时没有上一行，光标停在该行原来的位置（此时 `p` 把该行
  粘到当前行下方，即 vim 的换行交换语义，不是 round-trip）。光标停在**隐式行尾空行**
  （`G` 停在最后一个 `\n` 之后，该行没有自己的字节）时 `V` `d` 是 **no-op**：不动文本、不压
  undo、不动光标与寄存器。边界：单行文件 `V` `d` ⇒ 空缓冲（仍能 `p` 回来）。
- **`p`（粘贴寄存器，寄存器不被消耗，可重复粘）**：linewise（`V` `d` 来的）⇒ 文本作为
  **一整行插到当前行下方**，光标到新行行首；当前行是最后一行且文件无结尾换行时，分隔用的
  `\n` 由 `p` 补上。charwise（`d` 删字符来的）⇒ 文本**插在光标处**，光标停在这段文本的第一个字节。
  没有删除历史（或寄存器为空）⇒ **纯 no-op**：不发 buffer 消息、不压 undo、不崩，只重绘一帧。
- **`o`（下方开行 + INSERT）**：当前行行尾插 `\n`，光标到新行行首并**立刻进 INSERT**；新行上
  后续输入与这个 `\n` 是同方向连续插入，按 §4.2 合并成**一个事务**，所以**单次 `u`** 撤销
  "开行 + 该行全部输入"（Esc/光标移动切事务——§4.2）。空文件 `o` ⇒ 造出第一行（`"\n"`）；
    末行 `o`（文件无结尾换行）⇒ 补 `\n` 得到空行。
- **`I`（行首首个非空白 + INSERT；B1 新增，用户 2026-11-20 点名）**：光标移到**当前行第一个非空白字节**
  并立刻进 INSERT；整行为空白或空行 ⇒ 移到**行首**（列 0）。它与 `^` 是同一条「首个非空白」
  运算，但 `I` 是**一个原子动作**（`^` 的 NORMAL 语义一个字节不改）：只重绘一帧，不进 undo；
  INSERT 的第一笔输入才开事务（§4.2）。`+output` 等只读 buffer 里 `I` 与 `i` 同样被拒。
- **`A`（行尾 append + INSERT；B1 新增）**：光标移到**当前行行尾之后**（最后一个非换行字节的下一格）
  并立刻进 INSERT —— 与 vim `A` 同义。它与 `a` 的差别只有落点：`a` 在光标后一格，`A` 恒定行尾。
    空行 / 全空白行 ⇒ 落在该行行首。末行**无结尾换行**时落在最后一个字节之后（不是文件的隐式行尾空行）。
  **Esc 后 dot = 插入点**（最后一个插入字节的下一格），不做 vim 的「退回一格」—— 本编辑器的 dot 是
  **插入点不是字符**（§4.2 的位置模型），`i`/`a`/`I`/`A`/`c`/`o` 全都同一个落点规矩。
- **`O`（上方开行 + INSERT；B1 新增）**：`o` 的镜像 —— 在当前行**行首**插 `\n`，光标落到新行行首并
  **立刻进 INSERT**；新行后续输入与这个 `\n` 同方向连续插入，按 §4.2 合并成**一个事务**，
  所以**单次 `u`** 撤销「开行 + 该行全部输入」。首行 `O` ⇒ 造出新的第一行；
  空文件 `O` ⇒ 与 `o` 相同（造出第一行 `"\n"`）。只读 buffer 里与 `o` 同样被拒。
- **`e`（词尾；M3.5 新增，用户 2026-11-18 点名要）**：把光标移到**当前词最后一个字节**；已经在当前词最后一个字节上时，移到**下一个词的最后一个字节**。
  「词」的判据与 `w`/`b` **同一份**（`[A-Za-z0-9_]`，跨行不断词，换行算边界）——三个键共用一套字符分类，绝不各写一份。
  与 `w` 的差别只有落点：`w` 落**词首**、`e` 落**词尾**（落点字节上就是该词最后一个字符，不是它后面那个空白）。
  边界：当前词后没有下一个词 ⇒ **停在缓冲末尾最后一个字节**（不越界、不报错）；空缓冲 ⇒ no-op；
  行尾是词尾时 `e` 停在行末字符上（不是下一行行首）；能跨行（`w` 本来就跨行，`e` 与它同族）。
  纯光标移动：不压 undo、不动寄存器、不改 `dirty`；每次按键画一帧（与其它移动键一致）。
- **`d` 没有 pending 了（M1.1 改）**：`d` 是**立即动作**（非空选区 = 删选区、空选区 = 删一个字符），
  所以「`d` 之后跟一个不相干键」这种半截状态**不存在**。仍带 pending 的前缀只剩 `g` 与 `space`
  （`gg` / leader）；`g` 之后不是 `g` ⇒ 取消 pending、吸收该键、只重绘一帧（无未定义行为、不崩）。
  pending 前缀每次按键各出一帧；同一批输入里的 `gg` 由 drain 串行吃下，只多出一帧。
- **事务边界**：`V` `d` / `d`（删字符）/ `c` / `p` / `o` 动手前先 `BUndoSettle`（§4.2 settle）⇒ **一条命令 = 一个可撤销
  事务**（连续两次 `p` 各自可 `u`，`V` `d` 与随后的 `p` 也是两个事务）；`o` 内部仍与后续输入
  合并（见上）。
- **`u-after-open`（R3 修的语义缺陷）**：**加载文件不是编辑**。打开走 `BLoad`（写内容 +
  清空 undo 事务日志），所以"打开后没做任何编辑直接 `u`"⇒ **缓冲内容不得被清空或改变**，
  只在消息行提示 `Already at oldest change`，`:w` 写回与原文件逐字节一致。编辑后 `u` 照常
  撤销（`x` ⇒ `u` 恢复内容与光标）；再按 `u` 只提示、不崩。三处打开路径全走 `BLoad`：
  `app/main.ta`（真 TUI）、`app/replay.ta`（`--virtual --replay` 会话）、`app/buffer.ta` 的
  `BLoad` 实现本身。
- **与 vim 的显式偏离（R3-FIX1 汇总归档，行为不变）**：**M1.1 注**：下文所有 `dd` 一律读作 `V` `d`
  （行删除的规范写法是「选行 → `d`」，`dd` 已退役，理由见 §4.7.4；语义本身逐条未变）。以下五处要么真的与 vim 不同、要么只有
  对照 vim 才能读懂；逐条都有测试或实况核对（`test/r3_keys_test.ta` 98 项 + R3-FIX1 复核）：
  ① **首行 `dd`+`p` = 两行换位**（`a\nb\n` ⇒ `b\na\n`）—— 与 vim **相同**（vim 也是"粘到当前行
  下方"，首行没有上一行可回，所以同样是换位）；② **非首行 `dd`+`p` = round-trip**（`a\nb\nc\n`
  在 `b` 上 `dd` 再 `p` ⇒ 原样）—— 与 vim **不同**：vim 的 `dd` 后光标停在接位的那行（`c`），
  `p` 于是变成向下交换（⇒ `a\nc\nb\n`）；③ **有结尾换行的文件上 `G,dd` = no-op**（`a\nb\nc\n`
  ⇒ 不变）—— 与 vim **不同**：vim 的 `G` 停在末行**内容**（`c`）上，`dd` 会把末行删掉
  （⇒ `a\nb\n`）；④ **charwise `x`+`p` = 原处还原**（`abc\n` ⇒ `abc\n`，光标停在贴回的字节上）
  —— 与 vim **不同**：vim 的 `p` 粘在光标**之后**（⇒ `bac\n`）；⑤ **单行无结尾换行文件的
  `dd`+`p` = 逐字节还原**（`z` ⇒ `z`，1 字节、不补 `\n`）—— 与 vim **不同**：vim 会留下幻影空行
  /把换行补上（⇒ `\nz\n`）。以上五条都是**已知且有意**的：动其中任何一条都要先改本节清单。

**B4 新增键位语义**（用户可见行为，逐条可测；实现在 `app/editor.ta`）

- **视口平移族（`ctrl+e/y/d/u/f/b`）——竖直滚动只有一个状态：视口顶行 `top`**：水平方向 M1-M3
  只有截断显示、无滚动；M3.5 起视口多一个左偏移 `lft`（§4.8，**自动跟随光标、不新增键位**），
  `top` 仍是**唯一**的竖直滚动状态。`app/view.ta` 的 `scroll_top` 早已是它的最小
  滚动算子，但 B4 之前它**只被光标移动被动推动**（每帧由"让光标可见"重算）；B4 让键位能**主动**推它。
  六个键都是"把 `top` 平移 N 行，再让光标跟着新窗口走"：`ctrl+e`=`+1`、`ctrl+y`=`−1`、
  `ctrl+d`=`+⌈h/2⌉`、`ctrl+u`=`−⌈h/2⌉`、`ctrl+f`=`+h`、`ctrl+b`=`−h`，其中 `h` = body 高
  （`screen.body_h(rows)`，与渲染同一来源；**不引入"页"这个新常量**）。规则两步，且**平移量按
  clamp 后实际生效的量算**：① `top' = clamp(top + N, 0, max(0, nlines − h))`（与 `scroll_top` 同一个
  clamp ⇒ 文件短于一屏时 `top` 恒 0、六键全 no-op）；② `cur' = clamp(cur, top', top' + h − 1)`。
  两条推论都是**有意的**：光标在屏中部时按 `ctrl+e`/`ctrl+y` ⇒ **光标不动**（vim 同）；按
  `ctrl+f`/`ctrl+b` ⇒ 光标被带到新屏的**边界行**（vim 的 `ctrl+f` 也把光标送到新屏首行附近）。
  另：列（`cb`）不变；**不切 undo 事务**（不动文本，但仍与所有移动键一致先 `BUndoSettle`）；到顶/到底
  继续按 ⇒ **no-op**（只重绘一帧，不报错、不绕回）；`top` 只被 clamp、不被"修正"——渲染侧
  `place_cursor` 把落在体区外的光标 clamp 进体区（§4.4），所以任何路径下光标都在屏内、不 panic；
  平移后紧跟 `j`/`k`/`l`/`h` 从 clamp 后的**实际**位置继续（不跳回平移前的位置）。
- **`^`（行内首个非空白字节）**：跳到本行第一个既非空格也非 `\t` 的字节；**整行全空白或空行**
  ⇒ 停在**行尾**（= 该行字节长度处；隐式行尾空行 ⇒ 0）；跨行不动；列语义与 `0`/`$` 同族。
- **INSERT `Tab`**：插入**一个 `\t` 字节**——不做 expandtab、不折算 8 空格、不做自动缩进（M0 无
  config，§7 `config/` 归 M4）。显示层按 §4.4 的 tab stop 展开（B2 已落地）⇒"插入 tab 后屏幕列按
  制表位跳"可测；`:w` 落盘是**原始 `\t` 字节**（§4.8 字节保真）。与相邻可打印字符同方向连续插入 ⇒
  同一个 undo 事务（§4.2），即"打完一行含 tab 的文本，单次 `u` 整段撤销"。
- **与 vim 的显式偏离（B4）**：① `ctrl+f`/`ctrl+b` **没有** vim 的"保留两行上下文"（vim 翻页留两行
  重叠，我们就是"平移一屏 + 光标 clamp 到边界"）；② `ctrl+d`/`ctrl+u` **没有** vim 接近文件尾/首时的
  保底对齐特例，一律 clamp；③ 文件短于一屏时 `ctrl+e`/`ctrl+y` **恒为 no-op**（vim 会滚出屏幕外留空行）。
    三处都是**已知且有意**：动其中任何一条都要先改本节清单。

**B2 新增键位语义：计数前缀（counts）**

- `1`–`9` 在 NORMAL 起计数；计数已开始时 `0`–`9` 继续追加（`12j`、`30G`）；**计数未开始时 `0` 仍是「行首」**。
- 一个计数只被**下一个键**消耗一次：执行时按计数一次到位（`50j` 一帧跳到目标行，不是「重复 50 次画 50 帧」）；
  目标越界则 clamp 到 buffer 边界，不报错。
- 计数适用于：移动 `h j k l w b e 0 $ ^ gg G`、选区延伸（`v`/`V` 后的同一个移动键，⇒ `v3wd` 是
  「选 3 个词再删」）、`d`/`x`（删 N 个字符）、`c`（删 N 个字符并进 INSERT）、`p`（粘贴 N 次）、
  视口滚动 `ctrl+e/y/d/u/f/b`。
- **不设 operator-pending 状态**（与 `dd` 退役同一条理由，§4.7.4）：`d`/`c` 不会「等一个 motion」。
  所以 **`d3w` / `3dd` 不存在**；等价写法是 `v3wd` / `V3jd`。少一个状态机，少一类歧义 —— 这是有意的。
- 计数待定期间**必须可见**：数字显示在命令行行（与 vim 的计数回显同位），每次按键重绘一帧；
  `Esc` 取消计数并吸收该键（与 leader 的 `Esc` 同族，也不压 undo）。
- 已知偏离：`3x` **不跨行拼接**（到行尾即停，不把下一行并上来）；`3u` 不做（计数 undo 留 backlog）。
- **选区非空时 `d`/`c` 的计数被忽略**：删的就是选区（选区本身已经由计数移动定好了大小），
  不再叠加字符数。

**B4 新增键位语义：行内跳转 / 段落（`f F t T` `;` `,` `%` `ge` `{` `}`）**

> 全部只在 **NORMAL** 生效。命令行的 `f`（sam）与 `%` `,`（地址语法）语义**一个字都不变**。

- `f{char}`：光标**之后**（不含光标字节）本行内第一个 `{char}`，落在该字节上；`F{char}` 反向。
  找不到 ⇒ **不动光标**、只报一行 `Pattern not found: <c>`（与搜索同一措辞族）。
- `t{char}` / `T{char}`：同向但停在目标字节**前一格** / **后一格**（vim `t`/`T`）。
- `;` / `,`：重复上一次 `f`/`t`/`F`/`T`（同向 / 反向）。没有可重复的记录 ⇒ 只重绘一帧（报一行）。
- 计数（§5.1 counts）：`3f,` = 本行第 3 个 `,`；不满 3 个 ⇒ 不动光标（不 clamp 到行尾 —— 跳转要么精确命中要么不做）。
- `%`：从光标处（含光标字节）向后找本行第一个 `()[]{}`，跳到它的匹配处（**跨行**，纯字符计数，
  不分语言、不认字符串/注释）；本行没有括号 ⇒ 吸收该键 + 一帧。
- `ge`：上一个词尾（`e` 的镜像）—— 与 `w`/`b`/`e` 共用同一份字符分类。
- `{` / `}`：上一段 / 下一段的段首（段 = 空行分隔的块：`}` 落到下一个空行之后的第一个非空行，
  `{` 落到上一个空行之前的段首）；已在首/末段 ⇒ 只 clamp 不报错。
- **与 vim 的显式偏离**：① `f`/`t` **只在本行**，不跨行；② `%` 不做「按语言语法匹配」「`#if`/`#else` 跳转」；
  ③ `{`/`}` 不认 vim 的 `sections` 选项。

**B5 新增键位语义：`.` 重复与 `N` 反向搜索**

- **`.`**：重放**最近一次改文本的事务**，在当前 dot 处按**同一语义**再做一遍：
  - 插入类（`i a I A c` 的输入片段）⇒ 在当前 dot 处插入同一段文本；
    `o`/`O` ⇒ 再按原方向开一行再插同一段（开行 + 输入仍是**一次** `u`）。
  - 删除类（`d`/`x`/`c` 删掉的字符数）⇒ 在当前 dot 处删同样多；`V d` 删的**行数** ⇒ 从当前行向下删同样多行。
  - `p` ⇒ 再粘一份。
  - 计数：`3.` = 连做 3 次，且**合并成一个** undo 事务（vim 同行为）；`3.` 的 3 不叠加到被重放命令自己的计数上。
  - 还没产生过改文本事务 ⇒ `.` 只重绘一帧（不改文本、不压事务、不算错）。
  - 与 vim 的显式偏离：**不重放移动与选区扩展**（本编辑器没有 operator-pending，`.` 只记「改文本」这一件事）；
    **不重放 `@` / `|` / `<`**（那是外部进程，一次一进程，不该被 `.` 悄悄再开一个）；
    `u` **不清**改动记录（沿用 vim 行为：`u` 之后 `.` 仍重放那次被撤销的改动）。
- **`N`**：`n` 的反向（上一个匹配），可连续按；当前没有搜索模式 ⇒ 吸收该键 + 一帧。

**B3-9b 新增键位语义：`?` / `SPC b` / which-key**

- **`?`**：与 `/` 对称的反向搜索。Enter 前从当前 dot 向前找**上一个**匹配（环绕、空模式、
  `Pattern not found` 与 `/` 完全同语义；未命中不动 dot）；命中后状态里的模式记为 `?pat`，
  `n` 继续按**记下的方向**找、`N` 按反方向找——`/` 之后 `n` 仍前进、`N` 后退，两者可交替。
  `Cmd.pat` 以首字节 `/` 或 `?` 记方向，模式本身不含该前缀；`:` 命令行的 `Search` 分支仍正向。
- **`SPC b`**：状态行列出当前可见窗口对应的已打开 buffer，按树序编号 `1:`、`2:`…（含 `+output`）；
  紧接数字键只**切换焦点**到该 window/buffer（沿用 `SPC w` 的 `focus_window`，一个 frame），
  不新建 buffer、不重排布局；越界数字与 `Esc` 吸收该键并清提示。`+output` 仍只读。
- **which-key 提示**：leader 处于 pending 时，**状态行**显示当前路径可用的后续键（根路径
  `f o w b`；`SPC w` 后显示 `w k j h l s v c …`），取自 `leader` 表本身，下一次按键或 `Esc`
  后清除；只显示、不参与派发（按键仍走同一张 leader 表）。提示留在状态行而非命令行，是为了
  让命令行保持空、原生光标不离开编辑区（M1 pty 帧契约）。

**M1 新增键位语义（leader 键基建 + 窗口；用户 2026-10-18 拍板）**

- **`space`（NORMAL）= 前缀键 / leader**（spacemacs 式）：按 `space` 进入 **pending** 状态，后续一个键走
  **leader 键表**；键表里没有的键或 `Esc` ⇒ **取消 pending 并吸收该键**（不执行、只重绘一帧；与
  `d` 单按的 pending 语义同族，见上一段）；pending **不设超时**（M0/M1 时提示仍在 backlog，**B3-9b 起**状态行给出后续键提示）。
  INSERT 里 `space` 仍是**普通空格字符**；命令行里 `space` 也是普通字符。**与 vim 的显式偏离（M1）**：
  NORMAL 的 `space` 不再是「右移一字符」——这是**有意**让渡给前缀键（spacemacs/doom 同做法），
  右移请用 `l`。本键是**长期基建**：`space` 开头的键位以后会成批增加，新增时先改本节。
- **`SPC w` = 窗口前缀（leader 子表）**：
  - `SPC w w` 焦点切到**下一个窗口**（M1 两窗时即「上下互切」）；
  - `SPC w k` 焦点切到**上**窗；`SPC w j` 焦点切到**下**窗（**M2-T5 起语义升级为几何相邻**：正上/正下，
    不是「布局序相邻」）；
  - **`SPC w h`** / **`SPC w l`** 焦点切到**正左** / **正右**窗（**M2-T5 新增**，§4.7.8）；边缘窗 no-op + 一帧；
    - **`SPC w s`** 水平切分（上下两叶，焦点留上）；**`SPC w v`** 竖直切分（左右两叶，焦点留左）
    （**M2-T5 新增**；放不下 = `MIN_ROWS/MIN_COLS` 不满足 ⇒ no-op + `Not enough room` + 一帧）；
    **B3-6 新增默认键（ad 对齐，2026-11-26）**：**`SPC w -`** = 水平切分、**`SPC w /`** = 竖直切分
    （ad 的 new-window / new-column 键形——用户按 `-` 想分窗，原来却落在 resize 上，被误读成"没支持"）；
        `s`/`v` 保留，语义与 `-` / `/` 完全相同（纯别名，同一 handler）；
  - **`SPC w +`** / **`SPC w _`** 焦点所在的目标 split 节点**焦点侧每叶权重** ±1 档（高度轴；
    **B3-6 改键**：收高度从 `-` 挪到 `_` = shift-minus，见 §4.7.8 追认 3）；
    **`SPC w >`** / **`SPC w <`** 同（宽度轴）；
    **`SPC w =`** 把所在 split 节点权重置 1:1（**M2-T5c 落地**，2026-11-17 定口径；T5b 只把 `=` 绑成「定义好的一帧」，
    因为那时份额是 solver 现算的、没有可偏移的存储尺寸；`+`/`-`/`>`/`<` 在 T5c 之前是清单外 = 忽略）。
    破 MIN / 无匹配轴 ⇒ no-op + `Not enough room`；目标是 `+output` 节点 ⇒ `Cannot resize the output window`（§4.7.8）；
    `+`/`-`/`>`/`<` 与 `<`/`>`/`|` 的**命令行动词**是不同通道（leader 表 vs `:` 行首），不冲突；
  - `SPC w w` = DFS 读序下一个（尾回环）；
  - **`SPC w c`** 关闭**焦点窗**（**M1.1 新增**，c = close；只剩一个窗 ⇒ no-op + 状态提示；
    关 `+output` 只影响可见性，buffer 与内容保留、下次 `@` 继续追加；与 `:kill` 互不隐式触发，§4.7.4）；
  - **焦点在哪个窗，后续按键就作用于哪个窗的 buffer**（编辑窗/输出窗同权）。
- **M1 窗口模型 = 布局 A**（用户 2026-10-18 选定）：编辑窗与输出窗**上下两窗**；窗高由 **Screen 层
  （唯一几何来源，§4.7 的 `screen.*` 契约）**给出；**多窗口是确定方向**（用户 2026-10-18「多窗口
  肯定是会有的呀」）⇒ M1 的窗口模型要按「**窗口列表 + 唯一焦点**」建，**不要**写成「两窗特例的
    补丁」；M1 落 `SPC w w`/`SPC w k`/`SPC w j`，**M1.1 补 `SPC w c`（关闭）**，
    **M2-T5 补分割/左右窗/resize（`s v h l + - > < =`，§4.7.8；B3-6 起 `-`=水平切分、`/`=竖直切分、
  resize 收高度 = `_`）**；which-key 提示见下（B3-9b）。
- **选择键（M1 新增，三档并列、只写 dot）**：`v` + motion = charwise 选择；**`V` + motion = linewise 选择（选整行）**；`*` = ExpandDot（成对定界符 / 文件路径[`:地址`] / URL / word 的智能扩，等价 vim `viw`/`vi"`）。三者与动作键（`@` `|` `d`…）**正交**；**选区反显可见**；空选区下动作 = no-op + 状态提示。模型与理由见 §4.7.3。
- **`@` ExecuteDot**（M1 新增）：**执行 dot 选中的内容**（裸光标 = 无选区 ⇒ **no-op + 状态提示**，**不隐式扩行/不隐式扩词**）；多行 = 一个脚本交给 `sh -c`；**输出进 `+output`**（新窗，stdout+stderr 合并）。选择键（`v`/`V`/`*`）见 §4.7.3；语义与证据见 §4.7.1/§4.7.2 与附录 A。
- **`|`**（M1 新增）：dot 喂给命令 stdin，stdout **替换 dot**；stderr 进 `+output`（§4.7.2）。

### P0 Feature: M0 编辑竖切
**Acceptance Scenarios:**
1. `adme file.txt` → alt-screen 显示内容；§5.1 清单内键位全部生效；`i` 进 INSERT 输入可见；Esc 回 NORMAL
2. `:w` 写回磁盘（temp+rename 原子写）；`:q` 退出且终端完全还原（raw mode/alt screen/光标），异常路径也还原（term.c atexit 兜底）
3. `/pattern` 跳到首个匹配；`n` 下一个（M0 是字面量子串；**M2-T1 起正则**，语义见 §4.8 与 D5）
4. `:q` 有未保存修改 → 状态行提示且不退出；`:q!` 退出
5. 失败路径：只读文件 `:w` → 消息行显示错误、缓冲内容不丢；`adme 不存在文件` → 报错、退出码非 0
6. **异步渲染一致性**（审查 H1）：replay 用例在渲染往返进行中注入按键序列 → 最终 Screen 与同一序列串行输入的结果逐帧一致
7. 性能（测量点客观化，审查 M12）：t0=term.read 返回（C 侧打点）→ t1=term.write 调用，均进 record jsonl；`adme --virtual --replay test/replay/bench-1mb.jsonl --bench`：1MB 打开 ≤200ms、按键 t0→t1 ≤16ms
8. 压测清单：10MB 文件 open/save 各 10 次记录耗时（审查 L5）；input 突发（按住键连发）无消息丢失
9. `--virtual` + replay：给定事件 jsonl，最终 Screen 与 golden 逐帧一致

### P0 Feature: buffer actor + undo（M0 基础 undo；redo 已在 M1.5 U1 落地——审查 H2，原稿此处与里程碑表矛盾；`dd` 原稿归 M1，R3 已提前进 §5.1 清单）
**Acceptance Scenarios:**
1. INSERT 内连续输入 n 字符 → 单次 `u` 整段撤销
2. `x` 删字符后 `u` → 文本恢复且光标回原位（`dd` 同理；R3 起 `dd`/`p`/`o` 在 M0 清单内，语义见 §5.1）
3. undo 记录不持有 text.c handle，只有数据 → buffer 关闭重开后 undo 栈语义仍自洽（M1 多 buffer 时验证）
4. 打开文件后未编辑直接 `u` ⇒ 内容不变（加载走 `BLoad`，不入 undo 日志——R3 修的缺陷，§5.1）

### P0 Feature: 调试设施
**Acceptance Scenarios:**
1. 无 TTY 环境（CI）跑 `--virtual --replay case.jsonl` 产生确定性最终 Screen 并 exit 0/1
2. renderer golden 测试进入常规测试套件（`tinyactor run` 可执行）
3. `--record` 产生的 jsonl 手工可读（事件与人操作一一对应）

---

## 6. 边界条件与特殊情况

- **resize 竞争**：Resize 是事件，串行进 editor，不与帧渲染并发；渲染中 resize 下一帧自然生效
- **大文件（10MB）**：text.c 侧持有，渲染只 slice 可见行；大删除的 undo 记录是单条大 string——已知限制，接受
- **CJK/宽字符**：text.c 全字节偏移；**基本 wcwidth 在 M0/M1 必达**（`char_width` 进 text.c 区间表——审查 M9：用户是中文日常用户，CJK 对齐坏四个里程碑 = G1 不成立，正是旧失败模式复发条件）；M4 只收长尾（组合字符/ZWJ emoji）。B3-17：区间表补齐 BMP 内 East Asian Width W 的 emoji/符号（✅ U+2705、❌ U+274C、⭐ U+2B50 等），否则同一行后面的光标列/选区高亮整体偏 1；带 VS16 的 emoji 与 ZWJ 序列仍属长尾。

- **send 深拷贝**：actor 间只传小消息 + handle id；渲染取行走 BView 单次快照，不传整屏文本（审查 M4）
- **input 突发**（按住键、快速滚动）：M0 第一周专项压测；若复现 TA send 丢消息 bug → 停下修 tinyactor（PR），这是 G2 的一部分，不是绕开它
- **process 并发不安全**：架构上只有 exec actor 允许 spawn（约束优先于修库）
- **TA 库 handle 所有权**（审查 M5）：`buffer.ta` 等含 C 全局态的模块与 `process` 同一约束——handle 单 actor 独占（editor actor）；M0 第一周读 `lib/buffer.c` 确认 unsafe 是模块级还是 handle 级，结论写回本节
- **崩溃时终端还原**：term.c atexit + TA 侧 supervisor；最坏情况文档写明 `reset`
- **VM 迁移**：只依赖共享 C 层接口，不碰 VM 内部；tinyactor 侧修复保持 tavm/lispvm 同步（其仓库政策）

---

## 7. Completeness Checklist 对照

以 edwood 的 acme 表面清单 + ad 模块清单 + tinyactor 能力清单为基准逐项回应：

### edwood（acme 表面）
| 项 | 处置 |
|---|---|
| 9P root files（cons/index/log/new…） | 🔀 merged → M3 fs actor 精简子集（ctl/log/index）；单进程无 per-window proc fs 需求 |
| per-window files（addr/body/ctl/data/event/rdsel/wrsel/tag/xdata） | 🔀 merged → M3 提供 body/addr/tag/event；rdsel/wrsel 由 exec actor 管道替代（不需要 9p 往返） |
| Button command table（Cut/Put/Get/…） | 🔀 merged → vim 键位 + `:` 命令行承载同一命令集 |
| Sam 命令集 | ⏸️ 地址文法+`a/i/d/p` M1；`s///` M2；`x/g/v` 模板推迟（用户反馈驱动） |
| 3-button chording | ⏸️ non-goal——用户明确键盘优先，且 2026-11-18 再次确认**不要鼠标**；chord 若要则做成 drag-argument 形式 |
| 500ms tag commit timer / Dump/Load | ⏸️ 推迟（随 plumb/tag 那期；M4 只做语法高亮） |
| Plumber | ✅ B3-3 落地：进程内规则引擎 + `K`（§4.7.16）；ad plumb.rs 同路线，只有 `exec` 动作起子进程 |
| zerox clones / 全局 seq undo | ⏸️ 单 buffer actor 天然无 clone；多 view 共享一 buffer 在 M2 |

### ad（模块清单）
| ad 模块 | 处置 |
|---|---|
| buffer/（gap buffer+undo） | ✅ buffer actor + text.c + TA undo log |
| dot/（selection model） | ✅ view.ta 的 dot/range/text-object |
| editor/（event loop/chording/minibuffer） | ✅ editor actor；chording 按 edwood 项 deferred |
| exec/（sam 语言） | ✅ addr.ta + exec actor（D5 最小命令集） |
| fsys/（9p） | ✅ M3 fs actor |
| mode/（NORMAL/INSERT + trie keymap） | ✅ editor actor 内键表（TA 侧用 dict/match 而非 trie，规模小） |
| regex/（3.4k 自研引擎） | 🔀 merged → tinyactor-pkgs `regexp`（不重写引擎） |
| syntax/（tree-sitter+fallback） | 🚧 M4 —— **直连 tree-sitter**（`external fn` 到 C API + 按扩展名加载 grammar 动态库 + `highlights.scm`），无 grammar 时不高亮（regex 兜底已取消，用户 2026-11-29）；**不自写 tokenizer**（§4.7.10） |
| ui/（layout+renderer） | ✅ screen.ta + renderer.ta |
| lsp/ | ⏸️ non-goal until 需要时 |
| plumb.rs | ✅ M3 规则 actor |
| system/（剪贴板/外部命令） | 🔀 merged → OSC 52 + exec actor pbcopy（M1，审查 M8——原稿漏项） |
| config/ | ⏸️ deferred → 键位重映射/主题在 M4（M0-M3 硬编码；审查文档质量 4——原稿漏项） |

### tinyactor（能力清单）
mpc / file / process / dict / log / C-module / poller / json / bufio：✅ 全部进入设计（§4 对应模块）；
regexp/unicode：✅ 来自 tinyactor-pkgs；termios/raw-mode：✅ 新 C 模块 term.c；**语言层无缺口需先补**——所有已知缺口都是运行时 bug 类（send 丢失、process 并发），按 G2 边做边修。

---

## 8. Risks

| 风险 | 影响 | 对策 |
|---|---|---|
| R1: TA send 丢消息 bug 在 input 高频路径复现 | 高 | M0 第一周专项压测；复现即修（tinyactor PR），不绕 |
| R2: 渲染性能不达标 | 中 | 已按审查 M4 改造：Screen 为行串+style-run 非 cell 网格；行构造走 C 字符串拼接（handle 单 actor 独占，见 §6）；wcwidth 进 text.c；瓶颈认知修正：**actor 往返次数 > 字符串拼接**；以 --record t0/t1 数据说话 |
| R3: lispvm 迁移期运行时变动 | 低 | 只依赖共享 C 层；不碰 VM 内部 |
| R4: 范围蔓延回 acme 克隆 | 中 | 里程碑验收线锁定；新键位/新表面一律进 M4 之后的 backlog |
| R5: 第三方树名下的 C 声明文件不可用 → `E0004`（构建直接失败） | 高 | `lib/text.ta` 的 `external fn text.*` 必须与 C 注册表逐字相同，而引用头被 `qual_prefix` mangle 成 `text~<hash>` —— `unit_prefix` 只对 `SELF_IDENTITY`（发行版自己）树的 `lib/` 之下免 mangle。本轮实测：`app/view.ta` 把引用改成 `…adme:lib/text` 后 `[E0004] module 'text~3838245990' has no export 'char_width'` rc=1；加 `as text` 别名**救不了**（别名只给文件本地短名，不改内部前缀），报错逐字相同。对策：C 模块声明一律写出工具链树名（§4.6），改引用形态前先 `--emit-kl` 确认没有 `~<hash>` 单元名；根治在上游（跟进项见 §4.6 / tinyactor issue #425） |
| R6: 唯一入库的符号链接（自指 `vendor/…/adme`）必须被还原成**真链接** | 高 | `core.symlinks=false`（Windows 默认）/ 不支持符号链接的文件系统 / 不还原链接的解包器，会把它还原成「内容就是 `../../..`」的普通文本文件，于是 `<根>/vendor/github.com/tiancaiamao/adme/` 不是目录：本轮实测 `git -c core.symlinks=false clone` 后 `tinyactor build app/main.ta` → `module: error: module not found: github.com/tiancaiamao/adme:app/buffer`（ENOTDIR）rc=1。对策：检出后自检 `ls -ld vendor/github.com/tiancaiamao/adme` 是链接；`make vendor` 生成的那棵树同样是链接（不入库，故不受 clone 影响，但要求文件系统支持 `ln -s`） |
| R7: 自指链接使 `vendor/…/adme/…` 无限可递归 | 低 | `vendor/github.com/tiancaiamao/adme -> ../../..` 使嵌套路径无限（实测深度 5 仍解析到与 `app/buffer.ta` 同一 inode）。不受影响的两类：git 不跟随符号链接（`git ls-files -s | awk '$1==120000'` 只有这 1 条）；编译器只做字符串拼接 + `file.read`、不遍历目录（tinyactor `driver.ta` 的导入解析）。`make` / `scripts/adme` 的 `find` 不带 `-L`，不进链接，故 `vendor` 下只有目录条目进镜像输入清单。**会遍历目录或跟随符号链接**的工具（打包、备份、索引、文件搜索）才会看到重复/无限路径；带环检测的（如 BSD `find -L`）能自行止损。对策：此类工具排除 vendor 或不跟随链接 |
| R8: 换工具链（`TINYACTOR=`）后产物/链接可能是旧树编的，且**静默** | 中 | 单根契约只有一次解析、没有遮蔽，选错树不会报错——`vendor/…/tinyactor/lib/*.ta` 指哪棵树，import 就落哪棵。对策（已有机制，本轮核实）：`.build/main.tabc.src` 清单里是工具链**绝对**路径，换树必表现为清单不同 ⇒ `scripts/adme` 判过期 ⇒ `make -B app/main.tabc` 重建镜像**并**重链 vendor（order-only prerequisite）⇒ `tavm` 与声明来自同一棵树。残留静默面：只换 `tavm`/声明内容而不换路径时靠 `-newer` 判定，若新树文件 mtime 更旧则不触发（工具链 checkout 的 mtime 通常随 checkout 更新，风险低）；要彻底消除需在清单里加树路径的指纹（未实施） |
| R9: ~~自家模块在 test 构建下被编成两个单元~~（已消除） | — | 成因是 `test/*.ta` 符号链接 + 旧「按导入方目录搜索」：同一文件既有裸名单元又有 identity 单元，两份各自 spawn actor（当前无行为影响，但模块级状态会各持一份）。契约只有一种写法 ⇒ 链接删除（§4.6），`--emit-kl` 里同一模块只剩一个单元名。行保留仅为记录这段历史 |

---

## 9. 附录

### A. 内联的关键外部语义（无上下文实现者/subagent 不读外部仓库也能动手）

- **poller retry 协议**（tinyactor `src/net.c` listen-fd 注册路径）：fd 就绪回调可返回 nil 表示需要重试；M0 第一周核实 C module 能否走同一注册路径注册 self-pipe 读端。实现时以 net.c 源码为准
- **undo 事务合并规则**：相邻同方向 insert 且光标位置连续 → 同一事务；INSERT 退出或光标跳转 → 切新事务；删除事务记录 {pos, 被删文本}，undo 时恢复文本并回置光标
- **`@` ExecuteDot 语义**（ad `src/mode/normal.rs:235`）＝**文本即命令**：取 **dot 选中的内容**（裸光标 = 无选区 ⇒ no-op + 提示，**不隐式扩行/扩词**），**整段**交给 `sh -c`（多行 = 一个脚本，不逐行；ad 自己其实无 shell，我们取 acme/shell 的超集语义）。**输出目的地**与 `|` 的区别（acme 证据见 §4.7.1/§4.7.2）：`@` ⇒ 追加进 `+output`（新窗，stdout+stderr 合并）；`|` ⇒ stdout **替换 dot**、stderr 进 `+output`。dot 选区模型（M1：`Cur|Range` + charwise/linewise 粒度，选择键 `v`/`V`/`*` 正交于动作键，**无隐式扩行**）与 sam 地址文法（M2）的关系见 §4.7 里程碑表
- **转义序列解码表**：以 ad `src/key.rs` 全表为准（ESC [ A/B/C/D=方向、ESC O P-S=F1-F4 等），input.ta 实现时照抄

### B. 审查处置记录（GLM-5.3 独立审查，报告 /tmp/acme-ta/design-review.md）

- H1（异步渲染协议）→ §4.4 重写 + 场景 6；H2（M0 范围矛盾）→ §4.7/§5 对齐；H3（SIGWINCH）→ D3 + M0 核实任务
- M4→§4.2/§6；M5→§6；M6→§5.1；M7→§4.8；M8→M1/§7；M9→D3/§6/M4；M10→§4.9；M11→M3；M12→§4.5/场景 7
- L1→§4.6；L2→§4.3；L3→§4.5；L4→§4.7 行数；L5→场景 8；L6→M1；L7/L8→§4.8
- 文档质量项：附录 A 内联外部语义；验收命令化（M1/M2）；§7 补 system//config/；R4 乱码已清理
- 挂起项：附录 A 的 poller 协议细节、M5 的 buffer.c 结论——均需 M0/M1 开工首周读源码核实后写回
- **L6（process.c 管道读是否流式）已闭环**（2026-10-18 读 `/tmp/ta-head/lib/process.ta` 文件头）：**流式可得**（父端 fd O_NONBLOCK + `net.read`/poller），但 **stderr 继承**（须 `2>&1` 或走 G2 加 stderr 管道）、**并发 spawn v1-unsafe**（exec actor 唯一）、`close` 阻塞。结论已写进 §4.7.2