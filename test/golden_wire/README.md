# test/golden_wire — M3-T2 裸帧 golden

每个 case 两个**裸帧**文件：`<id>.req.bin`（fake client 发出的请求）和
`<id>.rsp.bin`（协议层必须逐字节吐出的响应）。测试用 `file.read` 读全文后
`str.eq` 比较；可用 `xxd -g1 test/golden_wire/<id>.req.bin` 手工核对下面的 hex。

## 固定口径（手工核对用）

- 头：`size[4 LE] | type[1] | tag[2]`；`string = u16 len + bytes`；小端。
- 9P2000 类型号：Tversion=100/Rversion=101，Tauth=102，Tattach=104/Rattach=105，
  Rerror=107，Tflush=108/Rflush=109，Twalk=110/Rwalk=111，Topen=112/Ropen=113，
  Tcreate=114，Tread=116/Rread=117，Twrite=118/Rwrite=119，Tclunk=120/Rclunk=121，
  Tremove=122，Tstat=124/Rstat=125，Twstat=126。
- Tattach 的 `afid[4]` 必填；本实现不做 Tauth（A2），只接受 `afid=NOFID(ffffffff)`。
  其他值（例如 `7`）回 `Rerror "9p: unsupported: auth"`，且 fid 不被占用。
- qid = `type[1] | version[4]=0 | path[8]`；QTDIR=0x80，普通文件=0x00。
  根 path=0；ctl/log/index=1/2/3；窗口 0 的目录 path=100、body path=1000。
- 9P2000 stat: `size[2] | type[2]=0 | dev[4]=0 | qid[13] | mode[4] | atime[4]=0 |
  mtime[4]=0 | length[8] | name[s] | uid[s]="" | gid[s]="" | muid[s]=""`；
  `size = 47 + len(name)`（不含自身 2 字节）；**Rstat 外面还有 `stat[n]` 的 `n[2]`**，
  线上必须是 `n[2] | size[2] | ...`，且 `n = size + 2`（stat_root: n=49, size=47）。
  目录 mode=0555=365，文件=0444=292。
- 根 stat 的 `name=""` 是对 acme `"/"` 的已知偏离：本卡只钉住 9P2000 双 u16 布局，
  不借 golden 改树节点命名口径；需要改名时只改树节点 naming，不改 wire。
- 打开位：OREAD=0、OWRITE=1、OTRUNC=16；只读面见这两个写位即 `readonly`。

## Tflush 语义（用户裁决）

一个连接单 actor、没有并发在飞的请求，所以这里**没有可取消的请求**：`Tflush`
必须立刻回同 tag 的 `Rflush`，`oldtag` 未知也一样；不碰 fid/树/日志，也没有
pending 表。golden `flush` 用 oldtag=77 钉住这一条。

## /log 64KiB 环形（T5 只调用 append）

`fs9p.log_append(state, line)` 是纯结构：line 不以 `\n` 结尾就补一个；加入后
超过 65536 字节时**从最旧的一行整行丢弃**，绝不把一行劈成两半；单行本身超过
64KiB 则整行不收。`fs9p.log_read(state, off, n)` 从环形当前内容取字节，off 超
末尾返回空串。丢弃不向客户端报错；T5 只决定何时 append，不再改这个结构。

## 统计（oracle 对照）

- cases=25，bin=50：每个 case 一请求一响应，逐字节裸帧。
- Tattach 请求固定 20 B：`fid[4]=1 | afid[4]=ffffffff(NOFID) | uname["u"] | aname[""]`；
  `afid != NOFID` 走 `err_attach_auth`，明确拒绝且不占 fid。
- Rstat 响应固定双 u16：外层 `n=49`，内层 `size=47`，`n = size + 2`。
- Rwalk clone case 钉住 `nwqid=0`；/ctl /log /index 各有 offset=0 的确定内容 case。

## cases

### `v_max`

- `v_max.req.bin` (19 B): `13 00 00 00 64 01 00 00 40 00 00 06 00 39 50 32 30 30 30`
- `v_max.rsp.bin` (19 B): `13 00 00 00 65 01 00 00 20 00 00 06 00 39 50 32 30 30 30`
- 断言：client msize=16384 -> server cap 8192; version string exact

### `attach`

- `attach.req.bin` (20 B): `14 00 00 00 68 02 00 01 00 00 00 ff ff ff ff 01 00 75 00 00`
- `attach.rsp.bin` (20 B): `14 00 00 00 69 02 00 80 00 00 00 00 00 00 00 00 00 00 00 00`
- 断言：fid 1 becomes a second root handle; afid=NOFID is mandatory in 9P2000

### `walk_body`

- `walk_body.req.bin` (26 B): `1a 00 00 00 6e 03 00 01 00 00 00 02 00 00 00 02 00 01 00 30 04 00 62 6f 64 79`
- `walk_body.rsp.bin` (35 B): `23 00 00 00 6f 03 00 02 00 80 00 00 00 00 64 00 00 00 00 00 00 00 00 00 00 00 00 e8 03 00 00 00 00 00 00`
- 断言：multi-name walk /0/body; two qids in order, win path=100, body path=1000

### `open_body`

- `open_body.req.bin` (12 B): `0c 00 00 00 70 04 00 02 00 00 00 00`
- `open_body.rsp.bin` (24 B): `18 00 00 00 71 04 00 00 00 00 00 00 e8 03 00 00 00 00 00 00 f5 1f 00 00`
- 断言：OREAD opens the stub shape; iounit = msize-11 = 8181 (not a successful read)

### `read_ctl_far`

- `read_ctl_far.req.bin` (23 B): `17 00 00 00 74 05 00 03 00 00 00 3f 42 0f 00 00 00 00 00 08 00 00 00`
- `read_ctl_far.rsp.bin` (11 B): `0b 00 00 00 75 05 00 00 00 00 00`
- 断言：offset past EOF -> empty Rread, never Rerror

### `write_ctl`

- `write_ctl.req.bin` (24 B): `18 00 00 00 76 06 00 03 00 00 00 00 00 00 00 00 00 00 00 01 00 00 00 78`
- `write_ctl.rsp.bin` (26 B): `1a 00 00 00 6b 06 00 11 00 39 70 3a 20 72 65 61 64 6f 6e 6c 79 3a 20 63 74 6c`
- 断言：Twrite on read-only /ctl -> exact 9p: readonly: ctl

### `stat_root`

- `stat_root.req.bin` (11 B): `0b 00 00 00 7c 07 00 01 00 00 00`
- `stat_root.rsp.bin` (58 B): `3a 00 00 00 7d 07 00 31 00 2f 00 00 00 00 00 00 00 80 00 00 00 00 00 00 00 00 00 00 00 00 6d 01 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00`
- 断言：Rstat stat[n]: n=size+2; size=47+len(name); qid.type=0x80 marks a directory

### `clunk`

- `clunk.req.bin` (11 B): `0b 00 00 00 78 08 00 02 00 00 00`
- `clunk.rsp.bin` (7 B): `07 00 00 00 79 08 00`
- 断言：clunk frees fid 2 so the same number can be reused

### `flush`

- `flush.req.bin` (9 B): `09 00 00 00 6c 09 00 4d 00`
- `flush.rsp.bin` (7 B): `07 00 00 00 6d 09 00`
- 断言：oldtag=77 unknown: one connection has no in-flight requests, reply Rflush now; no pending table

### `err_short`

- `err_short.req.bin` (7 B): `06 00 00 00 74 0a 00`
- `err_short.rsp.bin` (24 B): `18 00 00 00 6b 0a 00 0f 00 39 70 3a 20 73 68 6f 72 74 20 66 72 61 6d 65`
- 断言：declared size 6 < 7: short frame, no header/string read

### `err_truncated`

- `err_truncated.req.bin` (11 B): `14 00 00 00 74 0b 00 03 00 00 00`
- `err_truncated.rsp.bin` (28 B): `1c 00 00 00 6b 0b 00 13 00 39 70 3a 20 74 72 75 6e 63 61 74 65 64 20 66 72 61 6d 65`
- 断言：declared size 20 > 11 actual bytes: truncated frame

### `err_oversized`

- `err_oversized.req.bin` (11 B): `01 20 00 00 74 0c 00 03 00 00 00`
- `err_oversized.rsp.bin` (27 B): `1b 00 00 00 6b 0c 00 12 00 39 70 3a 20 6d 73 69 7a 65 20 65 78 63 65 65 64 65 64`
- 断言：declared size 8193 > msize 8192: frame itself too large (not a Tread count)

### `err_unknown_type`

- `err_unknown_type.req.bin` (11 B): `0b 00 00 00 c7 0d 00 00 00 00 00`
- `err_unknown_type.rsp.bin` (25 B): `19 00 00 00 6b 0d 00 10 00 39 70 3a 20 75 6e 6b 6e 6f 77 6e 20 74 79 70 65`
- 断言：type 199 is not in the 9P2000 subset

### `err_notag`

- `err_notag.req.bin` (11 B): `0b 00 00 00 78 ff ff 01 00 00 00`
- `err_notag.rsp.bin` (20 B): `14 00 00 00 6b ff ff 0b 00 39 70 3a 20 62 61 64 20 74 61 67`
- 断言：tag NOTAG (0xffff) rejected; response echoes the same tag

### `err_attach_auth`

- `err_attach_auth.req.bin` (20 B): `14 00 00 00 68 19 00 01 00 00 00 07 00 00 00 01 00 75 00 00`
- `err_attach_auth.rsp.bin` (30 B): `1e 00 00 00 6b 19 00 15 00 39 70 3a 20 75 6e 73 75 70 70 6f 72 74 65 64 3a 20 61 75 74 68`
- 断言：Tattach afid=7 (not NOFID) rejected; fid 1 stays unallocated

### `err_bad_name_slash`

- `err_bad_name_slash.req.bin` (22 B): `16 00 00 00 6e 0f 00 01 00 00 00 09 00 00 00 01 00 03 00 61 2f 62`
- `err_bad_name_slash.rsp.bin` (21 B): `15 00 00 00 6b 0f 00 0c 00 39 70 3a 20 62 61 64 20 6e 61 6d 65`
- 断言：walk component containing / rejected before tree lookup

### `err_bad_name_dotdot`

- `err_bad_name_dotdot.req.bin` (21 B): `15 00 00 00 6e 10 00 01 00 00 00 09 00 00 00 01 00 02 00 2e 2e`
- `err_bad_name_dotdot.rsp.bin` (21 B): `15 00 00 00 6b 10 00 0c 00 39 70 3a 20 62 61 64 20 6e 61 6d 65`
- 断言：walk component .. rejected; traversal never goes upward

### `err_unsupported_auth`

- `err_unsupported_auth.req.bin` (15 B): `0f 00 00 00 66 11 00 00 00 00 00 00 00 00 00`
- `err_unsupported_auth.rsp.bin` (30 B): `1e 00 00 00 6b 11 00 15 00 39 70 3a 20 75 6e 73 75 70 70 6f 72 74 65 64 3a 20 61 75 74 68`
- 断言：Tauth rejected by type alone; no fid/state change

### `err_unsupported_create`

- `err_unsupported_create.req.bin` (19 B): `13 00 00 00 72 12 00 01 00 00 00 01 00 78 00 00 00 00 00`
- `err_unsupported_create.rsp.bin` (32 B): `20 00 00 00 6b 12 00 17 00 39 70 3a 20 75 6e 73 75 70 70 6f 72 74 65 64 3a 20 63 72 65 61 74 65`
- 断言：Tcreate rejected by type alone

### `err_unsupported_remove`

- `err_unsupported_remove.req.bin` (11 B): `0b 00 00 00 7a 13 00 01 00 00 00`
- `err_unsupported_remove.rsp.bin` (32 B): `20 00 00 00 6b 13 00 17 00 39 70 3a 20 75 6e 73 75 70 70 6f 72 74 65 64 3a 20 72 65 6d 6f 76 65`
- 断言：Tremove rejected by type alone

### `err_unsupported_wstat`

- `err_unsupported_wstat.req.bin` (13 B): `0d 00 00 00 7e 14 00 01 00 00 00 00 00`
- `err_unsupported_wstat.rsp.bin` (31 B): `1f 00 00 00 6b 14 00 16 00 39 70 3a 20 75 6e 73 75 70 70 6f 72 74 65 64 3a 20 77 73 74 61 74`
- 断言：Twstat rejected by type alone; design A5 pins this wording

### `read_ctl`

- `read_ctl.req.bin` (23 B): `17 00 00 00 74 15 00 03 00 00 00 00 00 00 00 00 00 00 00 64 00 00 00`
- `read_ctl.rsp.bin` (36 B): `24 00 00 00 75 15 00 19 00 00 00 64 6f 74 20 31 20 31 0a 61 64 64 72 20 31 20 24 0a 66 6f 63 75 73 20 30 0a`
- 断言：Tread /ctl at offset 0 -> exact snapshot bytes

### `read_log`

- `read_log.req.bin` (23 B): `17 00 00 00 74 16 00 04 00 00 00 00 00 00 00 00 00 00 00 64 00 00 00`
- `read_log.rsp.bin` (11 B): `0b 00 00 00 75 16 00 00 00 00 00`
- 断言：Tread /log at offset 0 -> empty deterministic content

### `read_index`

- `read_index.req.bin` (23 B): `17 00 00 00 74 17 00 05 00 00 00 00 00 00 00 00 00 00 00 64 00 00 00`
- `read_index.rsp.bin` (27 B): `1b 00 00 00 75 17 00 10 00 00 00 30 20 2d 20 30 20 30 0a 31 20 2d 20 30 20 30 0a`
- 断言：Tread /index at offset 0 -> one line per window

### `walk_clone`

- `walk_clone.req.bin` (17 B): `11 00 00 00 6e 18 00 01 00 00 00 06 00 00 00 00 00`
- `walk_clone.rsp.bin` (9 B): `09 00 00 00 6f 18 00 00 00`
- 断言：Twalk with 0 names clones fid 1 to fid 6: Rwalk nwqid=0
