# adme

## 管道命令 `|`

选区上按 `V` 后 `|<cmd><Enter>`：命令在独立进程组里运行，stdout 替换选区。

- **10s 上限**：命令及**全部后代进程**（含 `sh -c` 孙进程、`make`/`git | pager`
  等嵌套子进程）超过 10s 未结束即被整树终止，状态行报 `exec: timeout`。
- **超时不写回**：被 watchdog 终止（退出码 143）时 buffer 与选区**原样不动**，
  只报 `exec: timeout`；命令自身正常退出（含非零码）仍照常替换 stdout。
- stderr 始终追加到 `+output` 缓冲。