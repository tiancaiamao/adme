/*
 * src/term.c — adme 终端 C 模块（docs/c-module.md 契约，模板 lib/demo.c）。
 *
 * 契约（design D3 + §4.9 + task P1-T2）：
 *   init / enter / leave / write / read / wait_resize / size / isatty /
 *   stamp_t0 / stamp_t1
 *   - 任何退出路径都还原终端：leave 显式还原；atexit 兜底（design §5
 *     场景 2；panic 路径的最终闭环由 T9 term_restore.sh 验收）。
 *   - SIGWINCH → self-pipe → VM poller（design D3 主路线）：handler 内
 *     write(selfpipe_w)，读端经 vm_watch_fd+vm_yield 注册进 VM poller；
 *     TA 侧由独立 actor 调 term.wait_resize() 阻塞等待。
 *   - 模式清单（design §4.9）：alt-screen ?1049、光标隐藏 ?25、bracketed
 *     paste ?2004、光标形状 DECSCUSR（帧内按模式发形状，A1-R1'）；明确不启用
 *     kitty CSI-u / modifyOtherKeys。启用序列与还原序列一一对应，leave/atexit
 *     的还原必须完整（还原序列在 ?25h 之后追加 DECSCUSR 复位 `\x1b[0 q`）。
 *   - 错误约定（c-module.md §4 词汇表）：硬错误 → int -1；read 的 nil
 *     只出现在「已挂起等待 fd」路径（宿主协议：pc 回退重执行本条 CALL，
 *     nil 永不返回给 TA；见 tavm.c OP_CCALL 与 vm.c OP_CCALL_NAME）；
 *     'eof 是 read 的流结束信号。
 *   - 帧写入完整性（B1）：write 收到的一帧渲染结果必须**完整**送达终端，
 *     一片字节都不许丢。tty 上 fd0/1/2 共享一个 open file description，
 *     enter() 给 fd0 置的 O_NONBLOCK 连带把 stdout 也变成非阻塞，而 pty
 *     输出队列只有 ~1KB（满屏一帧 ≈ 2.0KB）⇒ 一次 write 收不下、返回
 *     EAGAIN。此时 write 把没写完的尾巴挂进 poller(POLLOUT) 并在唤醒后续
 *     写（见 g_pend 与 term_write）——绝不静默丢尾：丢了帧尾（caret CUP +
 *     收尾 ?25h）光标就一直隐藏、未重绘的行留旧内容（B1 的用户现象）。
 *     由此可断言的不变量（test/tty_frame_full.sh + frame_bytes_oracle.sh）：
 *     每帧 hide 一次 show 一次（整个会话 ?25l 计数 == ?25h 计数）、帧尾是
 *     「caret CUP 紧跟 ?25h」、画出的行数 == 终端高度，且同一屏在
 *     --virtual(collect) 与真 tty 下的帧字节逐字节相同。
 *
 * poller 外部 fd 核实（task 第一步，结论已记 .pge/progress.md）：
 *   ta.h 公开 vm_watch_fd(vm, p, fd, events) + vm_yield(vm, p)；C 函数返回时宿主
 *   检查 yield_requested，把 pc 撤回 CALL 指令起点、proc 进 PROC_WAIT_IO，
 *   fd 就绪后整条 C 调用重执行（net.c EAGAIN 路径同款）。term.c 的 stdin
 *   与 self-pipe 读端均走此协议 → design D3 主路线成立，无需 winsz 轮询退路。
 *
 * 模块级状态说明（对 spec「无模块级可变全局」的例外，共两处）：终端是进程级
 * 单例，且 design D3 要求的 atexit 与 SIGWINCH handler 必须能从任意时刻
 * 到达保存的 termios/self-pipe——句柄化不可行。状态面含终端单例本身
 * （saved termios / self-pipe / 打点时钟）与输出侧半帧续写缓冲 g_pend
 * （term.write 的 EAGAIN 挂起态，见其定义处），均不含任何编辑器状态。
 */
#include "ta.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

/* 等 pty 输出队列可写的上限（毫秒）与重试次数。只给 enter/leave/restore 的
 * 定长模式序列用（见 write_all）：序列 <64B、队列 ~1KB，正常一次就够；真的
 * 塞不进（终端挂了不排空）就重试到上限后报硬错误 —— 有界等待，不忙等、不吊死
 * 在 atexit 里。整帧走 term_write 的 poller 挂起，不在这里等。 */
#define WRITE_POLL_MS 1000
#define WRITE_POLL_RETRIES 3

/* 终端单例状态（见文件头说明）。 */
static struct termios g_saved_tios;
static int g_have_tios;   /* tcgetattr 成功（stdin 是 tty）且已存原始属性 */
static int g_saved_flags; /* fd0 进 raw 前的 fcntl flags */
static int g_have_flags;
static int g_entered;     /* enter 成功、leave 尚未还原 */
static int g_inited;      /* init 成功（self-pipe + SIGWINCH + atexit 就位） */
static int g_nontty;      /* nontty() 已调用：term.read 遇 EAGAIN 返回 nil 不挂起 */
static int g_sp[2] = {-1, -1}; /* SIGWINCH self-pipe：[0] 读端 [1] 写端 */
static struct sigaction g_prev_winch;

/* 输出侧「半帧续写」态（term.write 的 EAGAIN 路径专用，见文件头「帧写入
 * 完整性」）。tty 上 fd0/1/2 共享同一个 open file description，enter() 给
 * fd0 置的 O_NONBLOCK 连带把 stdout 也置成非阻塞；pty 输出队列只有 ~1KB，
 * 一帧（24×80 满屏 ≈ 2.1KB）一次写不完，非阻塞 write 返回 EAGAIN —— 旧
 * write_all 只重试 EINTR、遇 EAGAIN 直接 -1，已送出的前缀不回滚 ⇒ 整帧
 * 尾部（剩余行 + caret CUP + 收尾 ?25h）静默蒸发。
 *
 * 处置：尾巴拷进 C 堆，stdout 注册进 VM poller(POLLOUT) 后 vm_yield，可写时
 * 宿主重执行本条 CALL，按「源串逐字节相同」认出同一帧并接着写（绝不从头重
 * 写：已送达的前缀不能重复送进终端）。不忙等、不阻塞调度器。buf == NULL
 * 即「无挂起帧」；整帧送达后清态，只有硬错误才会丢帧。同一时刻只有一个帧
 * 写者（vterm 的 sink actor），故单缓冲足够；proc 在挂起中夭折时这块 C 堆
 * 会留到进程退出（帧级小泄漏，可接受，不影响正确性）。 */
static struct {
    char *buf;  /* 整帧副本（挂起时拷一份）：续写源 + 身份校验基准 */
    size_t len; /* 整帧字节数 */
    size_t off; /* 已送达字节数 */
} g_pend;

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* SIGWINCH handler：只写 self-pipe（async-signal-safe）。EAGAIN = 管道已满
 * = resize 已合并，丢字节无害。 */
static void winch_handler(int sig) {
    (void)sig;
    ssize_t r = write(g_sp[1], "w", 1);
    (void)r;
}

/* 终端还原：enter 的逆序，启用/还原序列一一对应。write 失败（stdout 已
 * 断）绝不阻断 termios 还原。leave 与 atexit 共用，幂等。
 * 末项 `\x1b[0 q` = DECSCUSR 复位：帧内按模式设的光标形状（NORMAL 块 /
 * INSERT·CMD 竖杠，design §4.4）必须还给终端，否则 shell 光标一直是块或杠。 */
static void restore_terminal(void) {
    if (!g_entered)
        return;
    g_entered = 0;
    static const char unseq[] = "\x1b[?2004l\x1b[?25h\x1b[?1049l\x1b[0 q";
    ssize_t r = write(STDOUT_FILENO, unseq, sizeof unseq - 1);
    (void)r;
    if (g_have_tios)
        tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_tios);
    if (g_have_flags)
        fcntl(STDIN_FILENO, F_SETFL, g_saved_flags);
}

static void atexit_restore(void) { restore_terminal(); }

static ssize_t write_all(int fd, const char *s, size_t n) {
    size_t off = 0;
    int polls = 0;
    while (off < n) {
        ssize_t w = write(fd, s + off, n - off);
        if (w > 0) {
            off += (size_t)w;
            continue;
        }
        if (w < 0 && errno == EINTR)
            continue;
        /* 非阻塞 fd（tty 上 fd1 与 fd0 共享 open file description，见 g_pend
         * 注释）：EAGAIN = 输出队列满。poll(POLLOUT) 有界等待后重试 ——
         * 不忙等、不丢字节、也不无限吊死。调用点只有 enter 的模式序列与
         * leave/restore 的还原序列（都是 <64B 常量；restore 还可能跑在
         * atexit 里、没有 VM 可挂起，所以这里用 poll 而不是
         * vm_watch_fd/vm_yield）。整帧一律走 term_write 的 poller 续写路径。 */
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd;
            if (polls++ >= WRITE_POLL_RETRIES)
                return -1; /* 有界：队列长时间不排空 = 硬错误 */
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            if (poll(&pfd, 1, WRITE_POLL_MS) >= 0)
                continue; /* 可写（或超时后再试一次 write 判定真伪）*/
        }
        return -1;
    }
    return (ssize_t)off;
}

/* ---------- 三个返回 string/pair 的辅助 ---------- */

static Val sym_eof(VM *vm) {
    int idx = vm_intern_symbol(vm, "eof");
    return val_symbol(idx);
}

/* ---------- 导出函数 ---------- */

/* init：self-pipe + SIGWINCH handler + atexit 兜底。幂等，成功返回 1。 */
static Val term_init(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    if (g_inited)
        return val_int(1);
    if (pipe(g_sp) != 0)
        return val_int(-1);
    /* 读端非阻塞：wait_resize 先读后挂起，避免 EAGAIN 误判；两端 CLOEXEC。 */
    fcntl(g_sp[0], F_SETFL, fcntl(g_sp[0], F_GETFL) | O_NONBLOCK);
    fcntl(g_sp[0], F_SETFD, FD_CLOEXEC);
    fcntl(g_sp[1], F_SETFD, FD_CLOEXEC);
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = winch_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0; /* 不设 SA_RESTART：让阻塞读可被 WINCH 打断（EINTR 重试）*/
    if (sigaction(SIGWINCH, &sa, &g_prev_winch) != 0) {
        close(g_sp[0]);
        close(g_sp[1]);
        g_sp[0] = g_sp[1] = -1;
        return val_int(-1);
    }
    atexit(atexit_restore);
    g_inited = 1;
    return val_int(1);
}

/* enter：raw mode（stdin 是 tty 时）+ 模式启用序列。序列无条件发出——
 * 与 termios 解耦，管道环境下测试仍可收集断言；T8 --virtual 不调用 enter。
 * 未 init 或重复 enter → -1（防双重启用/序列重复）。 */
static Val term_enter(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    if (!g_inited || g_entered)
        return val_int(-1);
    if (isatty(STDIN_FILENO)) {
        if (tcgetattr(STDIN_FILENO, &g_saved_tios) != 0)
            return val_int(-1);
        struct termios raw = g_saved_tios;
        /* cfmakeraw 等价手工位（不用 cfmakeraw：非 POSIX，保可移植） */
        raw.c_iflag &= ~(unsigned)(BRKINT | ICRNL | INPCK | ISTRIP | IXON);
        raw.c_oflag &= ~(unsigned)OPOST;
        raw.c_cflag |= (unsigned)CS8;
        raw.c_lflag &= ~(unsigned)(ECHO | ICANON | IEXTEN | ISIG);
        raw.c_cc[VMIN] = 1;
        raw.c_cc[VTIME] = 0;
        if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) != 0)
            return val_int(-1);
        g_have_tios = 1;
    }
    /* fd0 → O_NONBLOCK（无条件，不依赖 isatty）：term.read 的
     * EAGAIN→poller 挂起路径依赖它——tavm 调度器是单线程协程式，
     * 阻塞的 read 会卡死整个 VM（管道/无 TTY 环境同样适用，如
     * probe 子进程读自己的 stdin pipe）。leave 还原。 */
    int fl = fcntl(STDIN_FILENO, F_GETFL);
    if (fl >= 0 && fcntl(STDIN_FILENO, F_SETFL, fl | O_NONBLOCK) == 0) {
        g_saved_flags = fl;
        g_have_flags = 1;
    }
    static const char seq[] = "\x1b[?1049h\x1b[?25l\x1b[?2004h";
    if (write_all(STDOUT_FILENO, seq, sizeof seq - 1) < 0) {
        /* stdout 断了也视为进入失败：先还原 termios 再报错 */
        if (g_have_tios)
            tcsetattr(STDIN_FILENO, TCSANOW, &g_saved_tios);
        if (g_have_flags)
            fcntl(STDIN_FILENO, F_SETFL, g_saved_flags);
        g_have_tios = g_have_flags = 0;
        return val_int(-1);
    }
    g_entered = 1;
    return val_int(1);
}

/* nontty：仅把 fd0 置 O_NONBLOCK 并置 g_nontty 标志（term.read 遇 EAGAIN
 * 改为返回 nil 不 park 进 WAIT_IO —— 见 term_read 头注释与 ENV DRIFT #4），
 * 不发任何模式序列、不碰 termios、不动 g_entered/leave 状态。供 --virtual/
 * --headless 用：虚拟模式不进 alt-screen、不隐藏光标（headless 帧收集不应
 * 混入终端控制序列）；调用方以 nil → recv_after 短轮询实现无输入等待。
 * 已 init 且 fd0 已非阻塞 → 幂等返回 1；未 init → -1。 */
static Val term_nontty(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    if (!g_inited)
        return val_int(-1);
    int fl = fcntl(STDIN_FILENO, F_GETFL);
    if (fl < 0)
        return val_int(-1);
        if (fcntl(STDIN_FILENO, F_SETFL, fl | O_NONBLOCK) != 0)
        return val_int(-1);
    g_nontty = 1;
    if (!g_have_flags) {
        g_saved_flags = fl;
        g_have_flags = 1;
    }
    return val_int(1);
}

/* leave：完整还原（序列逆序 + termios + fd flags）。1 = 还原了，
 * 0 = 本就没进入（幂等）。 */
static Val term_leave(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    if (!g_entered)
        return val_int(0);
    restore_terminal();
    return val_int(1);
}

/* write：整体写 stdout（一帧渲染结果），返回写入字节数；硬错误 -1。
 * 帧必须完整送达：fd1 在 tty 上是非阻塞的（与 fd0 共享 description，见
 * g_pend 注释），一次 write 只能收下 pty 队列能吞的部分 —— 写不完就把尾巴
 * 挂进 g_pend、注册 POLLOUT、vm_yield，唤醒后宿主重执行本条 CALL 续写
 * （返回值 nil，协议同 read）。若把返回值当"已写全"丢弃、或遇 EAGAIN 直接
 * 失败，帧尾（caret CUP + ?25h）就消失：光标一直隐藏、已画的行留旧内容。 */
static Val term_write(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)nargs;
    if (!val_is_string(args[0]))
        return val_int(-1);
    HeapString *hs = val_get_string(args[0]);

    const char *src;
    if (g_pend.buf) {
        /* 宿主重执行本条 CALL：核对确实是挂起的那一帧（内容逐字节相同）。
         * 不是同一帧（并发写者会把 CUP 寻址的帧互相咬坏）→ 响亮报错，
         * 绝不静默错帧。 */
        if ((size_t)hs->len != g_pend.len ||
            memcmp(hs->data, g_pend.buf, g_pend.len) != 0) {
            free(g_pend.buf);
            g_pend.buf = NULL;
            g_pend.len = g_pend.off = 0;
            return val_int(-1);
        }
        src = g_pend.buf;
    } else {
        src = hs->data;
        g_pend.len = (size_t)hs->len;
        g_pend.off = 0;
    }
    if (g_pend.len == 0)
        return val_int(0);

    while (g_pend.off < g_pend.len) {
        ssize_t w = write(STDOUT_FILENO, src + g_pend.off, g_pend.len - g_pend.off);
        if (w > 0) {
            g_pend.off += (size_t)w;
            continue;
        }
        if (w < 0 && errno == EINTR)
            continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (!g_pend.buf) { /* 首次挂起：把整帧拷进 C 堆当续写基准 */
                g_pend.buf = malloc(g_pend.len);
                if (!g_pend.buf) {
                    g_pend.len = g_pend.off = 0;
                    return val_int(-1);
                }
                memcpy(g_pend.buf, src, g_pend.len);
            }
            vm_watch_fd(vm, p, STDOUT_FILENO, POLLOUT);
            vm_yield(vm, p);
            return val_nil(); /* 唤醒后重执行本条 CALL，从 off 续写 */
        }
        /* 硬错误（stdout 断了 / write 返回 0）：丢态报错，帧确实送不出去 */
        free(g_pend.buf);
        g_pend.buf = NULL;
        g_pend.len = g_pend.off = 0;
        return val_int(-1);
    }
    size_t done = g_pend.len;
    free(g_pend.buf);
    g_pend.buf = NULL;
    g_pend.len = g_pend.off = 0;
    return val_int((int)done);
}

/* read：读 stdin 一批字节。EAGAIN/EWOULDBLOCK → 挂起（vm_watch_fd +
 * vm_yield，宿主会重执行本条 CALL）；'eof = 流结束；-1 = 硬错误。
 * EINTR（如 WINCH handler 打断）→ 重试。fd0 的 O_NONBLOCK 由 enter 设置。
 * nontty 模式（term.nontty() 已调用，见 ENV DRIFT #4）：EAGAIN 改为直接
 * 返回 nil 不挂起 —— 把 fd0 park 进 WAIT_IO 会压住调度器的 recv_after
 * 截止期扫描，editor 的 40ms ESC 消歧定时器无法触发；调用方用
 * nil → recv_after 短轮询自挂（该路径落在 WAIT_RECV，定时器可正常触发）。 */
static Val term_read(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)args;
    (void)nargs;
    char buf[4096];
    for (;;) {
        ssize_t n = read(STDIN_FILENO, buf, sizeof buf);
                if (n > 0) {
            return val_string(p, buf, (int)n);
        }
        if (n == 0)
            return sym_eof(vm);
        if (errno == EINTR)
            continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (g_nontty)
                return val_nil();
            vm_watch_fd(vm, p, STDIN_FILENO, POLLIN);
            vm_yield(vm, p);
            return val_nil();
        }
        return val_int(-1);
    }
}

/* wait_resize：阻塞等一个 SIGWINCH（self-pipe 读端进 poller，协议同
 * read）。1 = 消费了一个 resize 通知；-1 = 未 init，或 TIOCGWINSZ 失败
 *（无 TTY）。拿到 1 后 TA 用 term.size() 取新尺寸、发 Resize 事件。 */
static Val term_wait_resize(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)args;
    (void)nargs;
    if (!g_inited)
        return val_int(-1);
    char c;
    ssize_t n = read(g_sp[0], &c, 1);
    if (n == 1) {
        struct winsize ws;
        if (ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) != 0)
            return val_int(-1);
        return val_int(1);
    }
    if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
        vm_watch_fd(vm, p, g_sp[0], POLLIN);
        vm_yield(vm, p);
        return val_nil();
    }
    return val_int(-1);
}

/* size：TIOCGWINSZ → (rows . cols) pair；无 TTY/失败 → -1。 */
static Val term_size(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    struct winsize ws;
    if (ioctl(STDIN_FILENO, TIOCGWINSZ, &ws) != 0)
        return val_int(-1);
    return val_pair(p, val_int(ws.ws_row), val_int(ws.ws_col));
}

/* isatty：stdin 是否为终端（T8 选择 virtual/真实路径、测试分支用）。 */
static Val term_isatty(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    return val_int(isatty(STDIN_FILENO) ? 1 : 0);
}

/* stamp_t0 / stamp_t1：CLOCK_MONOTONIC 毫秒打点（design §P0-7 按键延迟
 * 测量：t0 = term.read 返回后打点，t1 = term.write 前打点；--virtual 下
 * replay 驱动同样用这两个函数）。返回打点时刻（ms），延迟 = t1 - t0。 */
static Val term_stamp_t0(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    return val_int(now_ms());
}

static Val term_stamp_t1(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    return val_int(now_ms());
}

static TaFunc term_funcs[] = {
    {"init", term_init, 0},
    {"enter", term_enter, 0},
    {"leave", term_leave, 0},
    {"write", term_write, 1},
    {"read", term_read, 0},
    {"wait_resize", term_wait_resize, 0},
        {"size", term_size, 0},
    {"isatty", term_isatty, 0},
    {"nontty", term_nontty, 0},
    {"stamp_t0", term_stamp_t0, 0},
    {"stamp_t1", term_stamp_t1, 0},
    {NULL, NULL, 0},
};

void vm_load_self(VM *vm) { vm_register_module(vm, "term", term_funcs, 11); }