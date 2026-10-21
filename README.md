# adme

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
  位于文本窗下方，并获得焦点）；退出码显示在状态行（`exec: exit N`）。
- 裸光标（无选区）按 `@` = no-op + 状态提示，不隐式扩行。
- 执行不阻塞编辑：输出流式上屏期间按键照常响应。
- `+output` 是 per-dir 缓冲：追加、不计 dirty、`:w` 拒绝写它。

**`@` 没有截止**：不设 10s 上限，长命令会一直占着后端直到自己结束
（期间 `|`/`@` 排队等待）。只有 `|` 承诺 10s 截止与 `exec: timeout` 语义。

## 多 buffer

- 窗口模型 = 窗口列表 + 唯一焦点；`+output` 出现后布局 A 为上下两窗。
- `SPC w w`/`SPC w k`/`SPC w j` 切换焦点；按键作用于焦点窗。
- `+output` 与文件 buffer 并存互不串扰；`u`（undo）只影响文本 buffer。

## 测试

- `make test`：全套（单元 + golden + 真 pty + replay + bench）。
- `make test_m1`：M1 竖切一条命令 = 6 个 `test/m1_*_test.ta` +
  6 条真 pty 脚本（含 `tty_m1_e2e.sh` 端到端闭环）+ 2 条 M1 replay fixture。
- `make test_ta` / `test_golden` / `test_tty` / `test_replay` / `test_bench`：单组。