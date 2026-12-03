/*
 * src/unixsock.c — 项目侧最小 AF_UNIX 监听原语（M3-T1；design §4.7.9 A1）。
 *
 * 只做 socket(AF_UNIX)+bind+listen+O_NONBLOCK + chmod 0600；I/O 交给固定
 * 工具链的 net.accept/read/write/close（lib/net.c:695-713 对 fd 协议族无假设，
 * 不复制其 poller）。工具链零改动、ta-pin 不受影响。
 *
 * 返回码（与 lib/unixsock.ta 的常量一一对应，必须互不相同）：
 *   -1 一般错误（socket/bind/listen/chmod/fcntl 失败，errno 见 errno()）
 *   -2 路径被 live server 占用（connect 探测成功；绝不 unlink）
 *   -3 路径过长（sun_path 放不下）
 *   -4 权限/目录问题（ENOENT/ENOTDIR/EACCES/EPERM）
 *   -5 不可用路径（内嵌 \0 ⇒ EINVAL；与 -1/-2 互不相同）
 *   >0 监听 fd（O_NONBLOCK）；若接管了残留 socket，takeovers() +1。
 *
 * 模块级可变全局只有 last_errno 与 takeover_count：单进程内 dylib 只 dlopen
 * 一次，二者是给 TA 侧报告/断言用的观测口，不参与 VM 状态所有权。
 *
 * M3-T5 加法：pid()/uid() 只回读自身进程信息（A7 默认路径需要），无状态、
 * 不改上面四个导出的语义与错误码；atexit 清理只按监听成功时记下的 inode
 * 删除自己的 socket，不碰后继者。
 */
#include "ta.h"

#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#define UNIXSOCK_ERR_GENERIC (-1)
#define UNIXSOCK_ERR_BUSY    (-2)
#define UNIXSOCK_ERR_PATH    (-3)
#define UNIXSOCK_ERR_DIR     (-4)
#define UNIXSOCK_ERR_BADPATH (-5)

static int last_errno = 0;
static int takeover_count = 0;

/* M3-T5: the socket this process actually bound. Only this (dev,ino) pair is
 * ours to unlink at process exit — a successor may already own the path. */
static char bound_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
static dev_t bound_dev;
static ino_t bound_ino;
static int bound_registered = 0;

static void cleanup_bound_socket(void) {
    struct stat st;
    if (bound_path[0] == '\0' || lstat(bound_path, &st) < 0)
        return;
    if (S_ISSOCK(st.st_mode) && st.st_dev == bound_dev && st.st_ino == bound_ino)
        unlink(bound_path);
    bound_path[0] = '\0';
}

static int is_dir_errno(int e) {
    return e == ENOENT || e == ENOTDIR || e == EACCES || e == EPERM;
}

static int classify(int e) {
    return is_dir_errno(e) ? UNIXSOCK_ERR_DIR : UNIXSOCK_ERR_GENERIC;
}

/* 返回：1=live（connect 成功），2=refused（可能是残留 socket，也可能是别的
 *      占位物；调用方必须 lstat+S_ISSOCK 才允许 unlink），0=路径不存在，
 *      -errno=其它错误。无论哪条路都关掉探测 fd，不写对方 socket。 */
static int probe_path(const char *path) {
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0)
        return -errno;
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        close(fd);
        return 1;
    }
    int e = errno;
    close(fd);
    if (e == ECONNREFUSED)
        return 2;
    if (e == ENOENT)
        return 0;
    return -e;
}

/* 把 TA 字符串原样复制进 sun_path 缓冲区。内嵌 NUL 会让 strlen/bind 落到
 * 调用方本意之外的路径，必须拒绝；返回 1=成功，0=内嵌 NUL，
 * -ENAMETOOLONG=空或超长。 */
static int copy_path(HeapString *sp, char *out, size_t cap) {
    if (memchr(sp->data, '\0', (size_t)sp->len) != NULL)
        return 0;
    if (sp->len <= 0 || (size_t)sp->len >= cap)
        return -ENAMETOOLONG;
    memcpy(out, sp->data, (size_t)sp->len);
    out[sp->len] = '\0';
    return 1;
}

static Val unixsock_listen(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    last_errno = 0;
    if (nargs != 1 || !val_is_string(args[0]) || !p) {
        last_errno = EINVAL;
        return val_int(UNIXSOCK_ERR_GENERIC);
    }

    HeapString *sp = val_get_string(args[0]);
    size_t cap = sizeof(((struct sockaddr_un *)0)->sun_path);
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    int copied = copy_path(sp, path, cap);
    if (copied == 0) {
        last_errno = EINVAL;
        return val_int(UNIXSOCK_ERR_BADPATH);
    }
    if (copied < 0) {
        last_errno = -copied; /* ENAMETOOLONG，空路径沿用旧类 */
        return val_int(UNIXSOCK_ERR_PATH);
    }

    int probed = probe_path(path);
    if (probed < 0) {
        last_errno = -probed;
        return val_int(classify(last_errno));
    }
    if (probed == 1) {
        last_errno = EADDRINUSE;
        return val_int(UNIXSOCK_ERR_BUSY); /* live 占用：绝不 unlink */
    }
    int took_stale = 0;
    if (probed == 2) {
        /* ECONNREFUSED 不是文件类型判据（Linux 对普通文件也这么回）：
         * 只有 lstat 确认是 socket 才允许接管，其它占位物一律不动。 */
        struct stat st;
        if (lstat(path, &st) < 0) {
            last_errno = errno;
            return val_int(classify(last_errno));
        }
        if (!S_ISSOCK(st.st_mode)) {
            last_errno = ENOTSOCK;
            return val_int(UNIXSOCK_ERR_GENERIC); /* 保留 -1 语义，绝不 unlink */
        }
        if (unlink(path) < 0) {
            last_errno = errno;
            return val_int(classify(last_errno));
        }
        took_stale = 1;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        last_errno = errno;
        return val_int(classify(last_errno));
    }
    if (fd == 0) { /* 契约要求成功 fd > 0 */
        close(fd);
        last_errno = EBADF;
        return val_int(UNIXSOCK_ERR_GENERIC);
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 ||
        listen(fd, 16) < 0) {
        last_errno = errno;
        close(fd);
        if (took_stale)
            unlink(path); /* 绑定失败不留半截 socket */
        return val_int(classify(last_errno));
    }

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 ||
        chmod(path, (mode_t)0600) < 0) {
        last_errno = errno;
        close(fd);
        unlink(path);
        return val_int(classify(last_errno));
    }

    if (took_stale)
        takeover_count++;

    /* Record the bound inode only after the socket is fully installed. The
     * atexit handler covers normal return, os.exit and the VM's existing
     * SIGINT/SIGTERM stop path; no new signal handler is installed. */
    struct stat bst;
    if (lstat(path, &bst) == 0 && S_ISSOCK(bst.st_mode)) {
        memcpy(bound_path, path, strlen(path) + 1);
        bound_dev = bst.st_dev;
        bound_ino = bst.st_ino;
        if (!bound_registered && atexit(cleanup_bound_socket) == 0)
            bound_registered = 1;
    }
    return val_int(fd);
}

/* B3-1 client primitive: a BLOCKING AF_UNIX stream fd. The CLI is a single
 * short-lived actor and wants net.read/net.write to park in the scheduler's
 * poller only when the peer is slow; O_NONBLOCK is reserved for the listener
 * and accepted server sockets. Errors reuse listen's classification. */
static Val unixsock_connect(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    last_errno = 0;
    if (nargs != 1 || !val_is_string(args[0])) {
        last_errno = EINVAL;
        return val_int(UNIXSOCK_ERR_GENERIC);
    }
    HeapString *sp = val_get_string(args[0]);
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    int copied = copy_path(sp, path, sizeof(path));
    if (copied == 0) {
        last_errno = EINVAL;
        return val_int(UNIXSOCK_ERR_BADPATH);
    }
    if (copied < 0) {
        last_errno = -copied;
        return val_int(UNIXSOCK_ERR_PATH);
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        last_errno = errno;
        return val_int(classify(last_errno));
    }
    if (fd == 0) { /* contract: usable descriptors are > 0 */
        close(fd);
        last_errno = EBADF;
        return val_int(UNIXSOCK_ERR_GENERIC);
    }
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        last_errno = errno;
        close(fd);
        return val_int(classify(last_errno));
    }
    return val_int(fd);
}

static Val unixsock_unlink(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    last_errno = 0;
    if (nargs != 1 || !val_is_string(args[0])) {
        last_errno = EINVAL;
        return val_int(-1);
    }
    HeapString *sp = val_get_string(args[0]);
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    int copied = copy_path(sp, path, sizeof(path));
    if (copied == 0) {
        last_errno = EINVAL;
        return val_int(UNIXSOCK_ERR_BADPATH);
    }
    if (copied < 0) {
        last_errno = -copied;
        return val_int(-1); /* 旧语义：清理失败一律 -1 */
    }
    if (unlink(path) < 0) {
        last_errno = errno;
        return val_int(-1);
    }
    return val_int(1);
}

static Val unixsock_errno(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    return val_int(last_errno);
}

static Val unixsock_takeovers(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    return val_int(takeover_count);
}

/* Read-only process facts for A7's default socket path. No state, no errors,
 * no interaction with the four original exports. */
static Val unixsock_pid(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    return val_int((long)getpid());
}

static Val unixsock_uid(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    return val_int((long)getuid());
}

TaFunc unixsock_funcs[] = {
    {"listen", unixsock_listen, 1},
    {"connect", unixsock_connect, 1},
    {"unlink", unixsock_unlink, 1},
    {"errno", unixsock_errno, 0},
    {"takeovers", unixsock_takeovers, 0},
    {"pid", unixsock_pid, 0},
    {"uid", unixsock_uid, 0},
    {NULL, NULL, 0},
};

void vm_load_self(VM *vm) {
    vm_register_module(vm, "unixsock", unixsock_funcs, 7);
}