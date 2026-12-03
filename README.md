# adme

adme 是一个终端里的 acme 风格文本编辑器 / 文件管理器：buffer 中的文字就是
可操作对象。选区可以通过 `|` 过滤、`@` 执行，光标下的路径可以用 `K` plumb
打开；打开目录会得到一张可直接 plumb 的纯文本条目列表。

## 快速开始

需要 macOS 与 tinyactor 工具链；首次构建先按文末「新机器/新 clone 怎么起步」准备工具链，再执行：

```sh
git clone https://github.com/tiancaiamao/adme.git
cd adme
make
./scripts/adme README.md   # 打开文件
./scripts/adme .           # 目录视图：列出当前目录，名字可直接 plumb
```

常用命令：`make test`（全套测试）、`make ta-check`（校验工具链 pin）、
`make ta-pin`（在本机重新钉工具链；相关内容不提交到公开历史）。

## 文档地图

- `README.md`：交互速查、9p 控制面、测试与工具链 pin
- `design.md`：完整设计与历史裁决；§5.1 是键位权威表
- `app/`、`src/`、`lib/`：编辑器主体、终端 / 显示层、tinyactor 模块声明
- `test/`：`.ta` 单元、golden、真 pty、replay 与 bench

## 管道命令 `|`

选区上按 `V` 后 `|<cmd><Enter>`：选区文本作为 stdin 喂给命令，stdout **原地替换**选区。

- **10s 上限**：命令及**全部后代进程**（含 `sh -c` 孙进程、`make`/`git | pager`
  等嵌套子进程）超过 10s 未结束即被整树终止，状态行报 `exec: timeout`。
- **超时不写回**：被 watchdog 终止（退出码 143）时 buffer 与选区**原样不动**，
  只报 `exec: timeout`；命令自身正常退出（含非零码）仍照常替换 stdout。
- stderr 分道：stderr 进 `+output` 缓冲，不插正文。

## 执行命令 `@`

选区上按 `V` 后 `@`：选中文本整段当一个 `sh -c` 脚本执行。

- stdout（合并 stderr）流式追加进 `+output` 窗口（首次输出时惰性创建，
  放在焦点窗**下方**，**焦点不动**——要看输出自己 `SPC w j`）；退出码显示在
  状态行（`exec: exit N`）。
- 裸光标（无选区）按 `@` = no-op + 状态提示，不隐式扩行。
- 执行不阻塞编辑：输出流式上屏期间按键照常响应。
- `+output` 是 per-dir 缓冲：追加、不计 dirty、`:w` 拒绝写它。
- **`+output` 只读**：`i`/`a`/`o`/`c`/`d`/`x`/`p`/`|` 以及 INSERT 里会写字节的键
  一律拒绝，状态行提示「`+output` 是只读暂存窗」，正文一个字节不动。`u`/`ctrl+r`
  仍然可用——它们走的是每次执行留下的输出片段（见下），不是用户文本。
  用 `:` 动词也守同一条线：`d`/`a`/`i` 被拒，`p`/`!` 可用（见「地址 + 动词」）。

**`@` 没有截止**：不设 10s 上限，长命令会一直占着 exec actor 直到自己结束
（期间 `|`/`@` 排队等待）——这是设计语义（对齐 ad 的后端行为），不是漏掉的超时。
只有 `|` 承诺 10s 截止与 `exec: timeout` 语义，这条没有变。
`:1,$! <…>` 走的是同一条 `@` 路径，所以它**也没有 watchdog**（子进程继承 stdin，
状态行只在子进程自然退出时报 `exec: exit N`）；挂住时用 `:kill` 收树。

## 选择→操作 `d` / `c` / `x`

`v`（charwise）/`V`（linewise）选中后按 `d` 删除、`c` 修改。**空选区也当成
「光标下一个字符」的选区**，所以这三个键都是立即动作，没有前缀命令：

- `d`：删掉选区（charwise/linewise 随粒度，进对应粒度的删除寄存器）；
  光标处无字符（行尾、空行、隐式行尾空行）⇒ no-op，不压 undo 事务。
- **行删除 = `V` `d`**（`dd` 已退役：`d` 自己是立即动作，所以 `d` `d` 现在
  就是删两个字符）。`V` 选区含行尾 `\n`，删完整行后下面各行上移。
- `x`：`d` 的兼容别名（不主动宣传）。
- `c`：删选区 + 进 INSERT，「删除 + 新输入」是**一个** undo 事务（Esc 后一次
  `u` 全回来）；空选区时 = vim 的 `s`（替换一个字符），光标处无字符 ⇒ 只进
  INSERT，同样一个事务。
- 一次操作只画一帧，删完即退选（反显消失）。

## 关窗 `SPC w c` 与 `:kill`

- `SPC w c`：关闭**焦点窗**，焦点移到剩下的窗；只剩一个窗 ⇒ no-op + 状态提示
  （窗口不可全关，退出仍用 `:q`）。关 `+output` **只影响可见性**：buffer 与
  已收输出都保留，下次追加（`@`）复用同一个窗口继续写，旧内容还在。
- `:kill`：终止当前正在跑的子进程**及其后代树**（与 `|` 的 10s watchdog 同一套
  TERM 收树），窗口与已收输出保留，状态行报 `exec: killed`（退出码按被 TERM
  处理，不伪装成 0）；没在跑 ⇒ no-op + 状态提示，不报错。`@` 与 `|` 都适用。
- 关窗与杀进程是两件事，互不隐式触发。

## 多 buffer

- 窗口模型 = 窗口列表 + 唯一焦点；`+output` 出现后布局 A 为上下两窗。
- `SPC w w`/`SPC w k`/`SPC w j` 切换焦点；`SPC w c` 关焦点窗（见上）；按键作用于焦点窗。
- `+output` 与文件 buffer 并存互不串扰；`u`（undo）/`ctrl+r`（redo）在文件窗
  里只管那个文件的文本，在 `+output` 窗里走的是「每次执行的输出片段」。不串。

## 目录视图

打开目录（例如 `./scripts/adme .`）会把条目按字典序列成纯文本：一行一个名字，
不给子目录补 `/`，避免装饰符混进 plumb 载荷。列表里的名字可以直接选中后按
`K` 打开；在目录 buffer 里裸光标的 `*` 扩展为整个空白分隔 token，所以
`design.md` 不会被截成 `design`。条目按**所显示的目录**解析，不会被
`ADME_CWD` 里的同名文件抢先匹配；`:w` 会拒绝写回目录。

## Plumb：`K`

`K` 把选区（或光标下的词 / 路径）交给进程内 plumber，按配置里的规则表匹配：
默认规则可打开文件或 `路径:行号`，并执行配置的 `exec` 动作；无命中时只在状态行
提示，正文与焦点不变。规则文件格式见 `design.md` §4.7.16；`[keys.normal]`
里可用 `{ builtin = "plumb" }` 改绑。

## 地址（`:3` `:$` `:/re/`）与正则搜索

`:` 后面除了 M0 的 `:w` `:q` `:wq` `:kill`，还认 sam 地址文法（design §D5）：

| 地址 | 含义 |
|------|------|
| `n` | 第 n 行（1 基；`0` = 文件开头的零宽位置），整行**含行尾 `\n`** |
| `.` | 当前光标（零宽） |
| `$` | 最后一行 |
| `/re/` | 从光标**之后**找 `re`，找不到就回卷文件头再找一次；落点 = 匹配头 |
| `a+n` / `a-n` | 以 a 的**尾/头**所在行为基，往后 / 往前 n 行 |
| `a+/re/` | 从 a 的尾之后找（回卷同上）；`a-/re/` = a 头之前**最后**一个匹配 |
| `a,b` | 范围 [a 的头, b 的尾)；`,b` = `.,b`，`a,` = `a,$`，`,` = `.,$` |

- **裸地址 = goto**：`:3` `:$` `:1+1` `:/gamma/` `:2,4` 都把光标移到范围头
  （行地址 = 行首，匹配 = 匹配头）。
- **动词**（M2-T2，M2-T3 增 `s`）：`d` / `a` / `i` / `p` / `!` / `s` 六个已实现，其余 `x` `g` `v` 仍报
  `Not supported yet: <v>`、**一个字节都不改**、光标不动。

  | 动词 | 语义 | 消息行 |
  |------|------|--------|
  | `:addr d` | 删掉 range，dot 落到删除点（零宽）；零宽 range = 不动文本、不报错 | `d: <n> bytes` |
  | `:addr a 文本` | 在 range **之后**插一行（余文逐字节保真：**第一个空白**（空格或制表）是分隔符，其后全算文本，**句尾空白/制表也不 trim**）。「插成一行」只在**行地址**下成立；正则地址的 range = 匹配本身，文本**紧贴匹配末尾**插入（不另起一行）：`:/gamma/a XX` 得 `gammaXX`（sam 语义） | `a: <n> bytes` |
  | `:addr i 文本` | 在 range **之前**插一行（同上，余文逐字节保真） | `i: <n> bytes` |
  | `:addr p` | range 的原始字节追加进 `+output`（不抢焦点、不 dirty、不入 undo；末尾不是 `\n` 就补一个，**`n` 含补的那个 `\n`**；零宽 range ⇒ 追加一个空行 = `p: 1 bytes`） | `p: <n> bytes` |
  | `:addr !` | range 的文本当命令执行（`sh -c`，与 `@` 同一条 exec 路径：stdout/stderr 进 `+output`，不改缓冲） | `exec: exit N` |
  | `:addr s/pat/repl/[g]` | range 内**逐行**替换：每行从左到右找 `pat`；缺省只换**每行第一个**匹配，`g` 放大**非零宽**匹配（零宽匹配同一行最多生效一次，故 `s/^/X/g` ≡ `s/^/X/`）；`^` 锚行首、`$` 锚行尾（不含 `\n`）；空 `pat` = `No search pattern`；一个都不匹配 = `Pattern not found` 且零副作用 | `s: <n> subs` |
  | `:addr <cmd` | stdout **插入**到 range 起点（range 文本保留，dot = 插入文本的起点，一个 undo 事务）；空命令报 `<: empty command`；10s watchdog 与 M1 的 `|` 同（`exec: timeout`，超时不插入） | `exec: exit N` |
  | `:addr >cmd` | range 文本当 stdin，stdout **丢弃**（纯副作用：正文、dot、脏位全不动）；stderr 进 `+output`；10s watchdog 同 | `exec: exit N` |
  | `:addr \|cmd` | range 文本按空白（空格/制表/**换行**）切成**参数**，逐参单引号转义后 argv 直达（`$`、反引号、`'`、`*` 字节不被 shell 解释）；stdout 进 `+output`；零宽 range = 零参数照常执行；正文/dot/脏位不动 | `exec: exit N` |

  三个 sigil 在**地址省略**（裸 `:|cmd`）或**显式 `.`**时读当前 standing selection（`v`/`V` 起的选区）——这是「选中文本当参数，按 `:`，打 `|sh`」的原话姿势；**显式行/正则地址永远优先**（`:2,3|cmd` 与选区无关），其余动词（`d`/`a`/`i`/`s`/`p`/`!`）与裸地址 goto 不受影响。 另（FIX2）：子进程的**输出**只把内容里的 `\r\n` 归一成 `\n` 进正文，**从不改变文件自身的行尾惯例**——`cf` 在读入时定：CRLF 文件被灌入 LF 输出后 `:w` 仍全 CRLF，LF 文件被灌入 CRLF 输出后 `:w` 仍全 LF（新/空缓冲被灌入 CRLF 内容后写 LF = 归一，可接受）；所有 exec 子进程的 stdin 都是受控 fd（spawn_sh 接 `/dev/null`），零参数 stdin 读者（`:|cat`）不会再抢 tty 按键。

  空命令与零宽面（都不起进程、零副作用）：动词后只有空白 ⇒ 同形前缀的四句 `!: empty command` / `<: empty command` / `>: empty command` / `|: empty command`；`<` / `>` 打在**零宽 range** 上是 no-op 提示，各自带前缀（`<: no selection (v or V first)` / `>: no selection (v or V first)`），而 **`|` 键**（V 后按 `|`）的文案保持 `pipe:` 前缀（无选区 `pipe: no selection`、空命令 `pipe: empty command`）。`<` **不喂 stdin**（子进程 stdin 为空，range 文本保留），插入落点全靠 range ⇒ 需要**非零宽 range** 才有落点。


  `s` 的 `n` 数的是**实际替换次数**（非零宽匹配各计 1；零宽匹配每行最多计 1）；正则引擎与 `/` 同一套（`^` 锚**搜索起点**、`$` 锚**文本末尾**、无 `\` 转义，逐行切块后 `^`/`$` 即行首/行尾口径，见 M2-T3 报告 §6）。

  每个动词 = **一个 undo 事务**（一次 `u` 完整回退）；`p` / `!` 不产生 undo、不改脏标记。
  `<` 产生一个事务；`>` / `|`（argv 形态）不动正文，也无 undo。已知限制：`|`（argv 形态）走 spawn_sh 直通流，**没有 10s watchdog**（同 `!`/`@`，挂住用 `:kill`）；`+output` 流式分帧可能在行末字节前断行（显示面老债）；`<` / `|` 在只读 `+output` 窗被拒（`+output 是只读暂存窗`），`>` / `p` / `!` 照常可用。
  `a` 落在「末行且文件没有尾 `\n`」时先补一个 `\n`，**插入文本自成一行**（`n` 含它）。
  `p` 追加 range 的原始字节，末尾不是 `\n` 就补一个（零宽 range ⇒ 追加一个空行）。
- **余文的分隔符 = 第一个空白（空格或制表）**：紧跟动词的那个 `Tab` 是分隔符、
  不是文本。`a` / `i` 的余文是逐字节保真的文本，所以「想插一行以 Tab 开头的文本」
  要这样打：
  ```
  :1a<TAB>x     ⇒ 等价于 :1a x（Tab 被当分隔符消费，payload = "x"）
  :1a␣<TAB>x    ⇒ 插入 "<TAB>x"（先打一个空格，再打 Tab：Tab 是 payload）
  :1a␣␣x        ⇒ 插入 "␣x"（分隔符之后逐字节保真，含前导空白）
  ```
- **`d` / `p` / `!` 不吃参数**：它们后面还有非空白字节就报 `trailing text: <余文>`，
  并且**零副作用**（不改缓冲、不 dirty、不入 undo、**一个进程都不起**）——
  `!` 的命令文本只能来自 range（`:1,$!` 执行 buffer 的那几行，不是你多打的那几个字）。
  `a` / `i` 的余文才是文本（见上表）。纯空白不算余文（`:2d␣␣` 照删）。
  「非空白字节」**包括标点**：动词后面直接跟标点也算余文，一样报错、一样零副作用 ——
  `:2d;` `:2d,` `:2d/cc/` `:1p,` `:1!;` `:1,$!;` 全是 `trailing text: …`
  （`a` / `i` 那边则是 payload：`:2a;` 插的就是一行 `;`）。
- 焦点在只读的 `+output` 窗上时，`:addr` 的 `d` / `a` / `i` / `s` 与 `x` 键一样被拒
  （`+output 是只读暂存窗`，正文一个字节不动）；`p` / `!` 照常可用（它们不碰文件缓冲）。
- 地址错就报错、不动：越界 `Address out of range`；无匹配 `Pattern not found`；
  正则编译失败 `Bad regex: <引擎原因>`。
- **`/` 与 `n` 是正则搜索**（同一个求值器）：`/a.b` 的 `.` 匹配任意字节——**包括 `\n`**
  （引擎没有多行模式）。引擎口径：`^` 锚在**搜索起点**、`$` 在文本末尾；**没有 `\` 转义**，
  要匹配 `/` 写 `[/]`，要匹配字面 `.` 写 `[.]`。空 `/` = `No search pattern`（与 `n` 同词）。
- 已知限制：`%` `;` `'` `x` `g` `v` `|` 模板等 sam 语法**未实现**（分别落到
  `Unknown command: …` / `Not supported yet: x|g|v`；`d` `a` `i` `p` `!` `s` 已实现，见上表）。
  另两处也落 `Unknown command: …`、零副作用：动词后紧跟数字（`:2d1`）；正则地址没打收尾斜杠
  （`:/gamma`）—— 示例里的正则地址都**带收尾斜杠**。
- 裸 `:s/pat/repl/`、`:.s/pat/repl/`（含 `:/pat/s/…/…/` 打在零宽匹配上）的 dot 是**零宽点地址**
  ⇒ `Pattern not found`；替换当前行请写 `:Ns/pat/repl/`。空缓冲的第 1 行是「存在的行」：
  `:1s/^/X/` 能插入 `X`（重合的 `:1,1` 按点地址口径仍报错）。
- 大 range 的 `s` 目前是**超线性**的（20000 行 / 60 KB 的 `:1,$s/x/y/` ≈ 27 s；1 MB 单行 ≈ 0.5 s）：
  已知、待排期优化，功能正确。

## 键位表（速查，权威版见 `design.md` §5.1）

| 模式 | 键 | 作用 |
|------|----|------|
| INSERT | `Esc` / `^C` | 退出 INSERT（两条路**等价**：都关掉当前 undo 事务） |
| INSERT | 可打印字符、`Enter` `Backspace` `Tab` | 插入（`Tab` 插一个 `\t` 字节；插入归一个 undo 事务） |
| NORMAL | `i` `a` `o` `c` | 进 INSERT |
| NORMAL | `h` `j` `k` `l` `^` `$` | 移动（`^`=首个非空白） |
| NORMAL | `ctrl+e` `ctrl+y` `ctrl+d` `ctrl+u` `ctrl+f` `ctrl+b` | 视口翻页 |
| NORMAL | `v` `V` | 起选区（charwise / linewise） |
| NORMAL | `d` `c` `x` `p` | 删/改/删（`d` 的别名）/粘 |
| NORMAL | `u` / `ctrl+r` | undo / redo |
| NORMAL | `@` / `\|` | 执行选区 / 管道过滤选区 |
| NORMAL | `SPC w w` `SPC w j` `SPC w k` | 切焦点 |
| NORMAL | `SPC w c` | 关焦点窗 |
| NORMAL | `:` / `/` | 命令行 / 搜索 |
| `:` 行 | `Tab` | 插入一个 `\t` 字节（基线是「忽略」）。注意它**不**改变分隔符口径：紧跟动词的第一个空白（含 Tab）仍是分隔符，所以 `:1a<TAB>x` = `:1a x`；要插 Tab 开头就写 `:1a␣<TAB>x` |

清单之外的控制键（NORMAL 下的 `^C`、`ctrl+g`、`ctrl+a` 等）**静默忽略**：不画帧、
不改状态。

## 9p 控制面（`-9p`）

`adme -9p` / `adme -9p=<path>` 在启动时监听一个 AF_UNIX 9P2000 子集 socket；
**9p 默认开（B3-6，2026-11-26 翻转原 opt-in 裁决）**：真 tty 编辑器启动即监听（路径取默认值
`$TMPDIR/adme-<pid>.sock`，无 TMPDIR 则 `/tmp/adme-<uid>-<pid>.sock`）；`--no-9p`（/`-no-9p`）显式关闭；
显式 `-9p` 与 `--no-9p` 同给 ⇒ 报错退出。`--virtual` / `--headless` / `--replay` / `--record` / `--bench`
等非真-tty 路径默认**不**监听（设计边界，不是降级；显式 `-9p` 撞上后三者仍报错退出）。成功时
**stderr** 打印一行 `ADME_9P_PATH=<path>`，stdout 不因此多一个字节。

路径优先级：`-9p=<path>` > `ADME_9P_PATH` > `$TMPDIR/adme-<pid>.sock` >
`/tmp/adme-<uid>-<pid>.sock`。裸 `-9p` 不吞后面的文件名。父目录 `0700`、
socket `0600`；路径被 live server 占用或非 socket 占位时启动失败（非零退出、
stderr 含路径与原因），不会静默降级，也不会删掉别人的 socket。进程退出
（正常退出或 SIGINT/SIGTERM）由 atexit 按监听时记下的 inode unlink 自己 bind
的路径，不会误删已经接管同一路径的后继者。


v1 只服务**一个**客户端：第二个连接 accept 后立即关闭，`/log` 写一行
`9p: single client only`；第一个连接随后照常读写。断连会丢弃该连接的全部
fid 与挂起读，重连是全新 fid 表。

可见路径：`/ctl`、`/log`、`/index`，以及 `/<win>/{body,addr,data,tag,event}`。
`body` 和 `event` 只读；`addr` / `data` / `tag` 写都经 editor 的既有 `EdMsg`
单门。`/ctl` 可写 5 条命令：`dot=addr`、`addr=<expr>`、`get`、`put`、
`del`（关焦点窗，走既有 `win_close`，**不是** `:kill`）；其余命令一律
`9p: unsupported: <cmd>`，包括永不实现的 `spawn`。

`/<win>/event` 每次 `Tread` 阻塞一条事件，载荷是
`execute <kind> <srcwin> <destwin> <len>\n<len 字节>\n`（`kind` 为 `body` 或
`scratch`）。只有该窗**当前有挂起读**时，`@` / `|` / `<` 才交给外部客户端；
外部写回 `addr` + `data` 后正文才变。客户端掉线后挂起读清零，键位立刻回到
内置路径。`--virtual` / `--headless` 可与 `-9p` 同用；`--replay` / `--record` /
`--bench` 组合显式报错退出。

## 测试


- `make test`：全套（单元 + golden + 真 pty + replay + bench）。
- `make test_m1`：M1 竖切一条命令 = 7 个 `test/m1_*_test.ta` +
  7 条真 pty 脚本（含 `tty_m1_e2e.sh` 端到端闭环）+ 2 条 M1 replay fixture。
- `make test_ta` / `test_golden` / `test_tty` / `test_replay` / `test_bench`：单组。

## 工具链钉版本（toolchain pin）

**问题**：工具链（`tavm` + `tinyactor` CLI + `lib/*.dylib`）不是 adme 的 import
依赖，是**我们用的工具**。它漂一下，同一份交付就跑在两套工具链上 —— 2026-11-05
实测上游 `main` 在 5 小时内漂了 5 次（`228b8e9 → … → 64d1a4e`），编译产物中途被
重编一次，前 6 件测试与长套件因此跑在**不同二进制**上。所以：默认要可复现，
升级要是一次有意识的动作，而跟进上游不能被我们挡死。

### pin 是什么

- **`toolchain.pin`**（git 跟踪，唯一真相）：记 `commit`（钉的 sha）、`path`
  （pin worktree 在哪 —— 本机路径；由 `make ta-pin` 写入，公开历史不携带本机绝对路径），
  `origin`（上游主仓库）、`dirty yes|no` + 若干 `dirtyfile <path>`（这 pin 是从干净树
  还是脏树钉的、脏了哪几个文件），以及
  **消费面哈希** —— 我们真正吃进构建的那批文件（`tavm` + `tinyactor` +
  `lib/bootstrap.tabc` + `lib/*.ta` + 运行期 dlopen 的 `lib/*.dylib`，排除
  `*_asan/_tsan/_cov` 变体）每个的 sha256。光有 commit 不够：worktree 里一旦有人
  手改源码/产物，commit 比对就被骗过去了，哈希不会。
- **pin worktree**：上游主仓库的一个 `git worktree`，detached 在 pin 的 commit 上，
  并且**自己 `make` 过一遍**（源码 ≠ 工具链）。默认路径
  `$HOME/project/tinyactor-pin`（`TA_PIN_DIR` 可覆盖）。放在 adme 仓库之外 ⇒
  `make clean` / `git clean -xdf` 带不走它。
- **默认就用它**：`Makefile` 的 `TINYACTOR` 默认 = `$(TA_PIN_DIR)`，
  `scripts/adme` 同源。活树 `~/project/tinyactor` 已降级为 canary 的对照树。
  `TINYACTOR=…` 仍可覆盖（临时对照用）。

`make` / `make test` 开头会各打一行状态（日志自带上下文）：

```
toolchain: 3f2e450 @ $HOME/project/tinyactor-pin [PASS]
```

### 校验：`make ta-check`

```
$ make ta-check
toolchain: 3f2e450 @ $HOME/project/tinyactor-pin [PASS]
```

状态词（多个问题并列时报最严重的那个当状态，其余逐条列出）：

| 状态 | 含义 | 怎么办 |
|------|------|--------|
| `PASS` | 树在、HEAD==pin、消费面哈希一致；工作区干净 —— 或脏得**与记录一致**（`dirty yes` 且清单相同，另给一条 `NOTE`） | 什么都不用做 |
| `MISSING` | pin worktree 不存在或没建（缺 `tavm`/`tinyactor`） | `make ta-pin` |
| `DRIFT` | 树在，但 HEAD ≠ pin 的 commit（列出 `旧..新` 的条数与首行） | 想跟上去就 `ta-pin`；不想就用 `ta-canary` 先测 |
| `DIRTY` | 已跟踪文件有未提交改动，且不是记录里那份脏清单（手改会骗过 commit 比对） | 处理掉那些改动，或重钉 |
| `STALE` | 文件内容与 pin 记录的 sha256 不符（产物被重建/手改） | 查原因；确认无误就 `make ta-pin` 重钉 |
| `PATH` | 实际消费的树 ≠ 本机 pin 记录里的 `path` 行（两侧都做过物理路径规范化；仅当本机记录含 `path` 时检查） | 用记录里那棵树（别再传 `TINYACTOR`），或 `make ta-pin` 重钉 |
| `NOPIN` | 没有 `toolchain.pin` 的 commit 行（首次） | `make ta-pin` |

#### 哪些入口守门、哪些放行

默认工具链已经是 pin worktree（它自己不会漂），所以"非 PASS"意味着**可复现性声明
是假的**。因此构建与测试入口**默认 fail-closed**：

| 入口 | 非 PASS 时 | 为什么 |
|------|-----------|--------|
| `make` / `make test` / `make test_m1` / 其它 `test_*` | **非零退出**，报 `make: ERROR 工具链 [DIRTY] 不是 PASS —— 拒绝继续` + 下一步（`make ta-pin` / 还原命令 / `TA_LOOSE=1`） | 这里的绿是要当证据用的，不能带病 |
| **直接点名产物目标**：`make lib/text.dylib` / `make app/main.tabc` / `make vendor` | **同上，非零退出**（门禁以 order-only prerequisite 挂在产物规则上：不参与过期判定 ⇒ 不加剧重编，但先于产物执行） | 否则存在 "点名产物目标就能用非 PASS 工具链编出一个 adme" 的假绿通道 |
| `make ta-check` / `make ta-status` | 退出码 0（**报告为主**），打全细节 | 人手查状态时不该被自己拦死；`TA_STRICT=1` 可让它非零（旧语义保留，且现在只是"更严"） |
| `./scripts/adme`（交互启动） | **降级启动**：重建走 `TA_LOOSE=1`，并在 stderr 打一行 `adme: 注意 工具链不是 PASS（看 make ta-check）—— 交互启动放行；手工 make/test 入口仍会拦` | 用户要改代码，却被门禁拦在编辑器门外是荒谬的；但不静默 —— 你知道手里的工具链带病 |
| `./scripts/adme --print-image-srcs` / `test/*.sh` 直跑 | 不看 pin（`--print-image-srcs` 是构建期清单生成；`test/*.sh` 只在经 make 调用时受门禁） | 清单生成不依赖工具链；直跑脚本是排查手段 |

临时实验要带病跑一次：**显式**降级，且它会在 stderr 留一行"我知道我在降级"：

```
$ TA_LOOSE=1 make           # make: WARNING TA_LOOSE=1 —— 工具链 [DIRTY] 不是 PASS；我明确知道我在降级
$ TA_LOOSE=1 make test      # 同上；这次的绿不构成可复现性证据
```

### 升级：`make ta-pin [TA_REF=<sha|branch|tag>]`

缺省 `TA_REF` = 上游 `main` 当前 head。做的事：worktree 就位（不存在就
`git worktree add --detach`）→ `git checkout --detach <目标>` → 在那棵树里
`make` 建工具链 → **摆出升了什么** → 写钉记录 → `make vendor` → `make clean && make`
重建 adme。

纪律（都在 recipe 里，不是口头约定）：

- worktree 有未提交改动就**拒绝升级**。`TA_ALLOW_DIRTY=1` 才放行，但它的语义是
  **"把你现在这些手改后的字节钉进去"** —— 它**不会**还原/覆盖任何改动（改动仍在），
  而是把脏内容写进记录，并在记录里留 `dirty yes` + 每个文件的 `dirtyfile <path>`：
  那棵树从此被判为"钉时就是脏的"（清单一致 ⇒ `PASS` + 一条 `NOTE`，所以说"恒 DIRTY"
  是旧行为）。想让 pin 干净：提交或还原那些改动，再 `make ta-pin` 一次。
- 工具链构建失败 ⇒ **不改**钉记录，worktree 停在新 commit 上（`ta-check` 会报 `DRIFT`）。
  新建出来的半成品 worktree **留在盘上**便于按日志排查，同时打印怎么清：
  `git -C <origin> worktree remove --force <dir>`。
- 一定会打印：`旧 pin → 新 pin`、`git log --oneline 旧..新`、以及**消费面哈希变了
  的文件**（`CHANGED` / `NEW` / `GONE`），所以"升级会带来什么"是看得见的。
- 重建走 `make clean && make`（不赌增量）：产物是老工具链编的，而 mtime 判定只到秒。

### 跟进上游：`make ta-canary [TA_CANARY=<树>]`

拿**比 pin 更新**的上游跑一遍 adme 的构建 + 6 件核心用例，**不动 pin**：

- 对照树默认 `~/project/tinyactor` 当前 HEAD，`TA_CANARY=<path>` 可指定任意树。
- 对照树没建过 ⇒ 在**隔离副本**里现建工具链（`git worktree add` 到 `$TMPDIR`，
  主树一个字节都不写），输出里说明落点。
- adme 那一侧的构建产物也只落在临时副本里（`tar` 出一份 adme 工作树到 `$TMPDIR`），
  不污染本仓的 `app/`、`lib/`、`.build/`。
- 跑 `buffer` / `editor` / `m1_exec` / `m1_pipe` / `m1_sel_ops` / `r3_keys` 六件
  `.ta` 用例；**tty 组（真 pty）不跑**，输出里明说。
- 有红 ⇒ **证据留着**（不删临时目录），打印真实路径 `$work`（含 adme 副本与每件的
  `<case>.log`），并当场贴出每件日志的尾部 15 行；全绿才清理。
- 结论一行，退出码 0=PASS、非 0=有红：

```
canary 7a4c740 vs pin 64d1a4e：PASS
canary <sha> vs pin <sha>：2 件红（buffer r3_keys）    # 有红时：件数 + 名字
```

于是"要不要升级"变成一次可验证的例行操作，而不是靠感觉。

### 为什么不用上游的 `git+url <tag>` / `tinyactor.lock`

上游 `tinyactor.deps` 的第三列认分支/tag/40-hex sha，`tinyactor.lock`（#441）也会
把解析结果钉成 `<树名> <url> <ref> <sha>`，但两套都**不适用**：

1. **我们那两行来源都是本地目录**（`github.com/tiancaiamao/adme  .` 和
   `tinyactor  .build/tinyactor-view`）。lock 一行一棵 **git 树**，本地目录没有
   ref/sha 概念 —— 实测 `make vendor` 前后都不产生 `tinyactor.lock`（不是我们忘了用）。
2. **lock 覆盖的是"要被 import 的 .ta 源"，不是工具链本身**。adme 消费的是
   `tavm` 二进制 + `tinyactor` CLI + `lib/*.dylib`，这三样 lock 管不到；而工具链
   二进制才是"同一份交付跑在两套工具上"的那一层。
3. 想把工具链也变成 lock 可锁的 git 树，得先解决"从源码构建工具链"的代价问题
   （上游跟进建议未公开）。

顺带一条：`tinyactor` 那行的来源**必须**是派生树 `.build/tinyactor-view`（本仓
`lib/{text,term}.ta` 的 C 模块声明要落在工具链树名之下，否则 mangle；
直接指到工具链树会报 `module not found: tinyactor:lib/text`）。派生树指向哪棵
工具链由 `make` 的 `TA_ROOT` 决定 ⇒ 换工具链版本不需要改 `tinyactor.deps` 一个字。

### 代价（实测，M-series macOS）

状态行不是免费但很便宜（单次 `shasum`，不逐文件 fork；只哈希消费面 64 个文件、
约 1.7MB，不扫整棵树）：

| 动作 | 耗时 |
|------|------|
| `git -C <pin> rev-parse HEAD` | 2.5 ms |
| `git -C <pin> status --porcelain -uno` | 6 ms |
| 消费面哈希（64 文件 / 1.51 MB，单次 `shasum`） | 18 ms |
| `make ta-status`（整条，含 make 启动） | 50 ms |
| 一次 `make` 的总增量（相对不带状态行） | ≈50 ms（见注解） |

注解：`ta-status` 只在 `make` / `make test` 开头跑一次；`make -B app/main.tabc`
这类 `scripts/adme` 冷启动重建路径不跑它（交互启动不带额外开销）。

### 新机器/新 clone 怎么起步

`toolchain.pin` 钉的是 `3f2e450df90115d2239678f52de8a617fe5a5b3b`。这个提交在
tinyactor 的本地分支 `m35/compile-heap` 上，**不在** GitHub 的 `main` 上（`main`
已前进到 `9f9e101`，领先 71 条）。所以只 clone tinyactor 后直接 `make ta-pin`
会钉到 `main` head，不是本仓库钉的版本。随仓库带了一份只含该提交的 bundle
`toolchain/tinyactor-3f2e450.bundle`（约 1.6 KiB，基线是公开提交 `64d1a4e`），
用它把 pin 提交导入同一棵 tinyactor 主仓库即可：

```sh
# 1. 公开 tinyactor 主仓库（bundle 的基线 64d1a4e 在 main 上）
git clone https://github.com/tiancaiamao/tinyactor.git "$HOME/project/tinyactor"

# 2. 导入 adme 钉住的提交（从你 clone 的 adme 目录执行）
git -C "$HOME/project/tinyactor" fetch \
  toolchain/tinyactor-3f2e450.bundle \
  refs/heads/m35/compile-heap:refs/heads/m35/compile-heap

# 3. 用该提交建 pin worktree + 工具链（不要省略 TA_REF）
make ta-pin TA_PIN_ORIGIN="$HOME/project/tinyactor" \
            TA_REF=3f2e450df90115d2239678f52de8a617fe5a5b3b

# 4. 检查 / 构建 / 验收
make ta-check
make
make test_m1
```

若 `make ta-pin` 用了自定义 `TA_PIN_DIR`，后续命令也要带同一个值，否则会报
`PATH`：`TA_PIN_DIR=<dir> make ta-check`。`ta-pin` 会按本机重建出的 `tavm`
重写本地 `toolchain.pin`（`path` 行 + 本机 `tavm` 哈希；relink 会换 LC_UUID），
这些是本机状态，**不要提交**。上述步骤已在全新 clone 上验证：`ta-check` PASS、
`make` PASS、`test_m1` 16/16 PASS。
