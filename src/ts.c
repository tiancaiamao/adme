/*
 * src/ts.c — C3b tree-sitter bridge (three Ta functions, no editor coupling).
 *
 * libtree-sitter is linked STATICALLY into this dylib: `otool -L lib/ts.dylib`
 * must not list any libtree-sitter*.dylib. Grammar `.so` files and query files
 * are caller-owned paths: the module never invents a default location.
 *
 * Every failure is returned as an "err|<code>|<detail>" string, never as a
 * process exit or a nil. Handles are integer tokens into a process-lifetime
 * registry (same (so, lang, query) triple => same token, never dlclose'd).
 * Each handle caches the last parsed text/tree so several byte-range queries
 * over one snapshot do not re-parse. No Val is ever cached across calls.
 *
 * GC: do_ccall keeps the whole callback inside gc_gate, so no root/pin is
 * needed; external char* data is copied with val_string before returning.
 */
#include "ta.h"

#include <dlfcn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <tree_sitter/api.h>

typedef struct {
    char *so_path;
    char *lang;
    char *query_path;
    void *grammar;          /* dlopen handle; kept open for process lifetime */
    TSParser *parser;
    TSQuery *query;
    TSTree *tree;           /* cache for the most recent text */
    char *text;
    uint32_t text_len;
} TsHandle;

static TsHandle **g_handles;
static size_t g_count;
static size_t g_cap;

/* ---- small string helpers ------------------------------------------------ */

static char *dup_cstr(const HeapString *s) {
    char *r = (char *)malloc((size_t)s->len + 1);
    if (!r)
        return NULL;
    memcpy(r, s->data, (size_t)s->len);
    r[s->len] = '\0';
    return r;
}

/* Build "ok|<handle>" for both the reuse and fresh-open paths. */
static Val ok_handle(Proc *p, size_t id) {
    char buf[40];
    int n = snprintf(buf, sizeof(buf), "ok|%zu", id);
    return val_string(p, buf, n > 0 ? n : 0);
}

/* Build "err|<code>|<detail>" directly into the proc heap. */

static Val errf(Proc *p, const char *code, const char *fmt, ...) {
    char buf[512];
    va_list ap;
    int n = snprintf(buf, sizeof(buf), "err|%s|", code);
    if (n > 0 && (size_t)n < sizeof(buf)) {
        va_start(ap, fmt);
        vsnprintf(buf + n, sizeof(buf) - (size_t)n, fmt, ap);
        va_end(ap);
    }
    return val_string(p, buf, (int)strlen(buf));
}

typedef struct {
    char *data;
    size_t len;
    size_t cap;
    int failed;
} Buf;

static void buf_add(Buf *b, const char *s, size_t n) {
    if (b->failed || n == 0)
        return;
    if (b->len + n + 1 > b->cap) {
        size_t cap = b->cap ? b->cap : 256;
        while (cap < b->len + n + 1) {
            if (cap > (size_t)-1 / 2) {
                b->failed = 1;
                return;
            }
            cap *= 2;
        }
        char *p = (char *)realloc(b->data, cap);
        if (!p) {
            b->failed = 1;
            return;
        }
        b->data = p;
        b->cap = cap;
    }
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void buf_puts(Buf *b, const char *s) { buf_add(b, s, strlen(s)); }

static void buf_num(Buf *b, uint32_t n) {
    char tmp[32];
    int k = snprintf(tmp, sizeof(tmp), "%u", n);
    if (k > 0)
        buf_add(b, tmp, (size_t)k);
}

/* ---- handle registry ----------------------------------------------------- */

static void handle_free(TsHandle *h) {
    if (!h)
        return;
    if (h->tree)
        ts_tree_delete(h->tree);
    if (h->query)
        ts_query_delete(h->query);
    if (h->parser)
        ts_parser_delete(h->parser);
    if (h->grammar)
        dlclose(h->grammar);
    free(h->text);
    free(h->so_path);
    free(h->lang);
    free(h->query_path);
    free(h);
}



static int lang_name_ok(const char *s) {
    size_t i;
    if (!s || !*s)
        return 0;
    for (i = 0; s[i]; i++) {
        if (!((s[i] >= 'a' && s[i] <= 'z') || (s[i] >= 'A' && s[i] <= 'Z') ||
              (s[i] >= '0' && s[i] <= '9') || s[i] == '_'))
            return 0;
    }
    return i < 64;
}

static char *read_query(const char *path, uint32_t *len) {
    FILE *f = fopen(path, "rb");
    long n;
    char *buf;
    if (!f)
        return NULL;
    if (fseek(f, 0, SEEK_END) != 0 || (n = ftell(f)) < 0 || fseek(f, 0, SEEK_SET) != 0) {
        fclose(f);
        return NULL;
    }
    if ((uint64_t)n > UINT32_MAX) {
        fclose(f);
        return NULL;
    }
    buf = (char *)malloc((size_t)n + 1);
    if (!buf) {
        fclose(f);
        return NULL;
    }
    if (n && fread(buf, 1, (size_t)n, f) != (size_t)n) {
        free(buf);
        fclose(f);
        return NULL;
    }
    fclose(f);
    buf[n] = '\0';
    *len = (uint32_t)n;
    return buf;
}

/* ---- Ta entry points ----------------------------------------------------- */

static Val ts_open(VM *vm, Val *args, int nargs) {
    (void)vm;
    (void)nargs;
    Proc *p = tls_current_proc;
    char *so_path, *lang, *query_path, *qsrc = NULL;
    char sym[96];
    void *grammar = NULL;
    const TSLanguage *(*entry)(void) = NULL;
    const TSLanguage *lp;
    TSParser *parser = NULL;
    TSQuery *query = NULL;
    uint32_t abi, qlen = 0, off = 0;
    TSQueryError qerr = 0;
    size_t i;

    if (!val_is_string(args[0]) || !val_is_string(args[1]) || !val_is_string(args[2]))
        return errf(p, "bad_args", "open expects three strings");
    so_path = dup_cstr(val_get_string(args[0]));
    lang = dup_cstr(val_get_string(args[1]));
    query_path = dup_cstr(val_get_string(args[2]));
    if (!so_path || !lang || !query_path) {
        free(so_path);
        free(lang);
        free(query_path);
        return errf(p, "oom", "open");
    }
    if (!lang_name_ok(lang)) {
        free(so_path);
        free(lang);
        free(query_path);
        return errf(p, "bad_lang", "%s", lang);
    }

    /* One dlopen per distinct triple. The registry owns these strings from
     * here on; on every failure path below they are freed by handle_free. */
    for (i = 0; i < g_count; i++) {
        TsHandle *old = g_handles[i];
        if (strcmp(old->so_path, so_path) == 0 && strcmp(old->lang, lang) == 0 &&
            strcmp(old->query_path, query_path) == 0) {
            free(so_path);
            free(lang);
            free(query_path);
            return ok_handle(p, i + 1);
        }

    }

    TsHandle *h = (TsHandle *)calloc(1, sizeof(*h));
    if (!h) {
        free(so_path);
        free(lang);
        free(query_path);
        return errf(p, "oom", "open");
    }
    h->so_path = so_path;
    h->lang = lang;
    h->query_path = query_path;

    snprintf(sym, sizeof(sym), "tree_sitter_%s", lang);
    grammar = dlopen(so_path, RTLD_NOW | RTLD_LOCAL);
    if (!grammar) {
        Val out = errf(p, "no_so", "%s", dlerror());
        handle_free(h);
        return out;
    }
    h->grammar = grammar;
    *(void **)(&entry) = dlsym(grammar, sym);
    if (!entry) {
        Val out = errf(p, "no_symbol", "%s", sym);
        handle_free(h);
        return out;
    }
    lp = entry();
    if (!lp) {
        Val out = errf(p, "no_symbol", "%s returned NULL", sym);
        handle_free(h);
        return out;
    }
    abi = ts_language_abi_version(lp);
    if (abi < TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION ||
        abi > TREE_SITTER_LANGUAGE_VERSION) {
        Val out = errf(p, "abi", "%d-%d|%u",
                       (int)TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION,
                       (int)TREE_SITTER_LANGUAGE_VERSION, (unsigned)abi);
        handle_free(h);
        return out;
    }
    h->parser = parser = ts_parser_new();
    if (!parser || !ts_parser_set_language(parser, lp)) {
        Val out = errf(p, "set_language", "%u", (unsigned)abi);
        handle_free(h);
        return out;
    }
    qsrc = read_query(query_path, &qlen);
    if (!qsrc) {
        Val out = errf(p, "query_read", "%s", query_path);
        handle_free(h);
        return out;
    }
    query = ts_query_new(lp, qsrc, qlen, &off, &qerr);
    free(qsrc);
    if (!query) {
        Val out = errf(p, "query_compile", "%d:%u", (int)qerr, (unsigned)off);
        handle_free(h);
        return out;
    }
    h->query = query;

    /* Push only when everything is ready, so the registry never holds a
     * half-built handle. Growing the registry may fail; handle_free owns h
     * until the push succeeds. */
    if (g_count == g_cap) {
        size_t cap = g_cap ? g_cap * 2 : 8;
        TsHandle **vec = (TsHandle **)realloc(g_handles, cap * sizeof(*vec));
        if (!vec) {
            Val out = errf(p, "oom", "open");
            handle_free(h);
            return out;
        }
        g_handles = vec;
        g_cap = cap;
    }
    g_handles[g_count++] = h;
    return ok_handle(p, g_count);
}

static Val ts_captures_impl(VM *vm, Val *args, int nargs, int overlap) {
    (void)vm;
    (void)nargs;
    Proc *p = tls_current_proc;
    char idbuf[32];
    char *end = NULL;
    long id;
    TsHandle *h;
    HeapString *hs;
    int64_t lo, hi, n, tmp;
    uint32_t from, to;
    TSNode root;
    TSQueryCursor *cursor;
    TSQueryMatch match;
    uint32_t idx;
    Buf out = {0};
    int has_error, first = 1;

    if (!val_is_string(args[0]) || !val_is_string(args[1]) ||
        !val_is_int(args[2]) || !val_is_int(args[3]))
        return errf(p, "bad_args", "captures expects string, string, int, int");

    hs = val_get_string(args[0]);
    if ((size_t)hs->len >= sizeof(idbuf))
        return errf(p, "bad_handle", "%s", hs->data);
    memcpy(idbuf, hs->data, (size_t)hs->len);
    idbuf[hs->len] = '\0';
    id = strtol(idbuf, &end, 10);
    if (end == idbuf || *end != '\0' || id <= 0 || (uint64_t)id > (uint64_t)g_count)
        return errf(p, "bad_handle", "%s", idbuf);
    h = g_handles[(size_t)(id - 1)];

    hs = val_get_string(args[1]);
    n = (int64_t)hs->len;
    lo = val_get_int(args[2]);
    hi = val_get_int(args[3]);
    if (lo < 0) lo = 0;
    if (hi < 0) hi = 0;
    if (lo > n) lo = n;
    if (hi > n) hi = n;
    if (lo > hi) { tmp = lo; lo = hi; hi = tmp; }
    from = (uint32_t)lo;
    to = (uint32_t)hi;

    /* Cache the tree by exact bytes. A caller querying several windows of one
     * snapshot pays for one parse; an edited snapshot gets a fresh tree. */
    if (!h->tree || (uint64_t)h->text_len != (uint64_t)hs->len ||
        (hs->len > 0 && memcmp(h->text, hs->data, (size_t)hs->len) != 0)) {
        TSTree *fresh = ts_parser_parse_string(h->parser, NULL, hs->data, (uint32_t)hs->len);
        if (!fresh) {
            free(out.data);
            return errf(p, "parse_failed", "%d", hs->len);
        }
        if (h->tree)
            ts_tree_delete(h->tree);
        h->tree = fresh;
        free(h->text);
        h->text = (char *)malloc((size_t)hs->len + 1);
        if (!h->text) {
            free(out.data);
            return errf(p, "oom", "captures text");
        }
        memcpy(h->text, hs->data, (size_t)hs->len);
        h->text[hs->len] = '\0';
        h->text_len = (uint32_t)hs->len;
    }

    root = ts_tree_root_node(h->tree);
    has_error = ts_node_has_error(root) ? 1 : 0;
    buf_puts(&out, "ok|");
    buf_num(&out, (uint32_t)has_error);
    buf_puts(&out, "|");

    cursor = ts_query_cursor_new();
    ts_query_cursor_set_byte_range(cursor, from, to);
    ts_query_cursor_exec(cursor, h->query, root);
    while (ts_query_cursor_next_capture(cursor, &match, &idx)) {
        TSNode node = match.captures[idx].node;
        uint32_t sb = ts_node_start_byte(node);
        uint32_t eb = ts_node_end_byte(node);
        uint32_t namelen = 0;
        const char *name;
        if (overlap ? (eb <= from || sb >= to) : (sb < from || sb >= to))
            continue;
        name = ts_query_capture_name_for_id(h->query, match.captures[idx].index, &namelen);
        if (!name)
            continue;
        if (!first)
            buf_puts(&out, ";");
        first = 0;
        buf_num(&out, sb);
        buf_puts(&out, ",");
        buf_num(&out, eb);
        buf_puts(&out, ",");
        buf_add(&out, name, namelen);
    }
    ts_query_cursor_delete(cursor);

    if (out.failed) {
        free(out.data);
        return errf(p, "oom", "captures result");
    }
    {
        Val result = val_string(p, out.data ? out.data : "", (int)out.len);
        free(out.data);
        return result;
    }
}

static Val ts_captures(VM *vm, Val *args, int nargs) {
    return ts_captures_impl(vm, args, nargs, 0);
}

static Val ts_captures_overlap(VM *vm, Val *args, int nargs) {
    return ts_captures_impl(vm, args, nargs, 1);
}

TaFunc ts_funcs[] = {
    {"open", ts_open, 3},
    {"captures", ts_captures, 4},
    {"captures_overlap", ts_captures_overlap, 4},
    {NULL, NULL, 0},
};

void vm_load_self(VM *vm) { vm_register_module(vm, "ts", ts_funcs, 3); }
