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

常用命令：`make test`（全套测试）、`make ta-status`（工具链状态）、
`make toolchain`（建安装根）。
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
- **`+output` 可编辑（2026-11-24 裁定，原只读已拆）**：`i`/`a`/`o`/`c`/`d`/`x`/`p`
  与 INSERT 打字在 `+output` 上照常工作，方便对结果再修再 `@`；`u`/`ctrl+r`
  仍然可用——它们走的是每次执行留下的输出片段（见下）。账目边界不变：
  仍不计 dirty、退出不被它阻塞，`:w`（无路径）仍拒绝，`:w <path>` 导出仍是唯一落盘路径。
  用 `:` 动词也不再拦：`d`/`a`/`i`/`s`/`<` 照文件窗一样可用，`p`/`!` 照旧（见「地址 + 动词」）。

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
- 焦点在 `+output` 窗上时，`:addr` 的 `d` / `a` / `i` / `s` / `<` 照文件窗一样执行
  （2026-11-24 起 `+output` 可编辑）；`p` / `!` 照常可用（它们不碰文件缓冲）。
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
- `make test_par`：本地并行全套 —— 同 `make test` 的全量分组切成
  `ta@1/6..6/6` + `tty@1/4..4/4` + `golden contrib replay bench` 并发跑
  （`TEST_PAR_GROUPS=` 可调；日志 `.build/test-par/`）。串行 `make test` 本地约
  45 分钟，并行后 ≈ 最慢一片（~10 分钟）。
- `make test_m1`：M1 竖切一条命令 = 7 个 `test/m1_*_test.ta` +
  7 条真 pty 脚本（含 `tty_m1_e2e.sh` 端到端闭环）+ 2 条 M1 replay fixture。
- `make test_ta` / `test_golden` / `test_tty` / `test_replay` / `test_bench`：单组。
- `make coverage-ta`：TA 程序覆盖率（**不属于** `make test`）：现编插桩镜像 → 并发跑
  `ta`(6 shard) + `tty`(4 shard) + `golden` + `replay` → 还原明文镜像；结果落
  `coverage/ta/report.txt`、未覆盖位置清单 `coverage/ta/misses.txt`。
  `COV_TA_GROUPS=` 换分组，`COV_TA_MIN=<n>` 卡 `app/` 函数覆盖率下限。
- `make test SHARD='ta@1/4'`（或 `tty@1/4`）：组切片（CI 矩阵按它拆 job；
  各片合起来 = 全量，不跳过任何案例）。
- `TA_MERGE=0 make test SHARD='ta@1/5'`：ta 组退回**逐案编译**（默认 1 = 合并编译）。
  每个 `test/*_test.ta` 都是一次 `tinyactor run`，而每次都要把 adme 模块 typecheck
  一遍（固定 ~21s，与测试文件大小无关）；测试文件只有 `fn/type/const`、没有顶层
  语句 ⇒ 把整片合成一个 runner（import 各测试模块、argv 选案例）编译**一次**，
  再用参数逐个跑 —— 每案仍是独立进程，隔离与判据都不变（片内 12 案：编译 12 遍
  → 1 遍，实测 240s → 95s）。
- `TA_PAR=4 make test SHARD='ta@1/5'`：片内并发度（默认 1）。run 段几乎不吃 CPU
  （b4 墙钟 74s 对 user 1.07s，全是 `quiesce()` 的等待），并发让等待互相重叠；
  合并编译后它只在 `TA_MERGE=0` 的回退路径里起作用。
- `GROUP_PAR=0 make test SHARD='ta@1/5 tty@1/4'`：组间串行（默认 1 = 每组一个子
    进程并行）。切片后一个 job 通常同时带几个组，它们互不共享状态，串行只是历史
  写法；`replay`/`bench` 不进并发批（`GR_DEFER_GROUPS`，帧数契约怕 CPU 抢满）；
  `tty` 要等 `ta` 片的**编译段**结束才起（`GR_GATE_WAIT`，默认 `tty`）—— 那
  ~120s 吃满 1 核，而 pty 会话是时序敏感的（ready 握手命中就发键），3 核被抢
  满时实测会卡到 session-timeout 判死；编译之后的执行段基本不占核，照旧重叠。

## 工具链钉版本（上游标准钉法）

2026-12 起迁移到上游标准机制：`tinyactor.deps` 写 `git+<url>` + 40 位全 sha ⇒
`tinyactor vendor` 浅取锁定并写 `tinyactor.lock`；工具链二进制用上游
`tinyactor/scripts/install.sh <sha>` 装成**版本私有安装根**（多版本并存）：

```
$HOME/tools/ta-<sha7>/     # tavm + tinyactor CLI + lib/（含 stdlib 源与 bootstrap）
```

旧机制（`toolchain.pin` + `~/project/tinyactor-pin` pin worktree +
`make ta-pin/ta-check/ta-canary` + `.build/tinyactor-view` 派生树）已退役。

### 三层各钉各的

| 层 | 钉什么 | 真相在哪 |
|---|---|---|
| import 的 .ta 源 | `git+<url>` + 40-hex sha，vendor 浅取 | `tinyactor.deps` → `tinyactor.lock` |
| 工具链二进制 | 安装根 `~/tools/ta-<sha7>`（stamp = 同一 sha） | lock + 安装根自检 |
| 门禁 | `tinyactor --version` 必须含 lock 的 sha 前缀 | `make ta-gate` |

C 模块编译头文件来自 `vendor/tinyactor`（lock 锁定的源码树）——头文件与运行期
tavm 永远同版本；本仓 C 模块声明（lib/{text,term,unixsock,ts,outq}.ta）以自树名
`adme:lib/*` 落在 vendor/adme（= 仓根软链）之下，#433 修复后不再需要派生树。

### 门禁与降级

`make` / `make test*` 默认 **fail-closed**：工具链与 lock 不一致（DRIFT）或缺
（MISSING）即非零退出。`TA_LOOSE=1` 显式降级放行（只提示不拦）。临时对照别的
版本：`TINYACTOR=<安装根|root/tinyactor> TA_LOOSE=1 make ...`。

### 升级工具链

```sh
# 1. 改 tinyactor.deps 里 tinyactor 行的 sha（必须 40 位全 sha；短 sha 会被当
#    分支名 —— 上游 issue #592）
# 2. 装新安装根 + 重建
sha=$(awk -F'\t' '$1=="tinyactor" {print $4; exit}' tinyactor.lock)
~/project/tinyactor/scripts/install.sh "$sha"   # 或 make toolchain（吃 vendor/）
make vendor && make && make test_m1
```

### 新机器/新 clone 怎么起步

adme 只认 lock 钉住的那版工具链（`ta-gate` fail-closed），默认安装根 =
`$HOME/tools/ta-<lock sha7>`。bootstrap 只需要**任意一版** tinyactor CLI 来跑
`tinyactor vendor`（按 deps/lock 取源码）；`make toolchain` 随后从这份源码现建
lock 那版并装进默认根。所以机器上装的是 HEAD（比如 ta-19d8609）也能起步，
不会因此拿 HEAD 编 adme。

```sh
# 1. 装一个 tinyactor CLI（任意版本；机器上已经有就能跳过）
git clone https://github.com/tiancaiamao/tinyactor.git ~/project/tinyactor
cd ~/project/tinyactor && scripts/install.sh   # 默认 HEAD；装到 ~/tools/ta-<sha7>

# 2. adme：bootstrap CLI 生成 vendor/ → 建并装 lock 那版 → 门禁/构建/验收
cd ~/project/adme && make toolchain
make && make test_m1
```

`make toolchain` 自动找可用 CLI（只认能跑 `--version` 的），优先级：
`TA_BOOTSTRAP` > lock 根 > 传入的 `TINYACTOR` > `~/project/tinyactor/tinyactor`
> `PATH` > `~/tools/ta-*/tinyactor`。CLI 在别处就显式传：

```sh
make toolchain TA_BOOTSTRAP=/home/genius/tools/ta-19d8609/tinyactor
```

装好之后这台机器就自足了：`make` / `scripts/adme` / `make test` 都走 lock 根，
不再依赖 bootstrap CLI。若想跳过 bootstrap、直接用上游装好的 lock 版：

```sh
sha=$(awk -F'\t' '$1=="tinyactor" {print $4; exit}' tinyactor.lock)
~/project/tinyactor/scripts/install.sh "$sha"   # 装到 ~/tools/ta-<sha7>
cd ~/project/adme && make && make test_m1       # 不必跑 make toolchain
```


历史版本（9f9e101 旧工具链 + pin 记录）见 git 历史：本节旧文与 `toolchain.pin`
样例都在迁移提交之前的 `README.md` 里。
