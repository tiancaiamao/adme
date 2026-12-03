/*
 * src/text.c — adme 文本存储 C 模块（docs/c-module.md 契约，模板 lib/demo.c）。
 *
 * 契约（design §4.3）：
 *   new / insert / delete / slice / length / line_of / pos_of_line /
 *   char_width / dirty / set_clean / free
 *   - 无模块级可变全局：全部状态在 handle 内；char_width 只读全局区间表
 *     （design §6 宽度查询进 C 的理由：unicode 逐字符查宽是解释器热点）。
 *   - 字节语义：pos/len 全是字节偏移（TA 字符串即字节串），存储路径不做
 *     UTF-8 解码；char_width 的 rune 是 TA 侧解码好的码点。
 *   - 行索引惰性：insert/delete 标脏（lstale），line_of/pos_of_line 时重建，
 *     不做增量维护（design §4.3 允许）。
 *   - 错误约定（c-module.md §4 词汇表）：参数非法/越界 → int -1（硬错误）；
 *     不返回 nil（nil 已被「挂起重试」占用）。string 返回值函数出错时同样
 *     返回 int -1，TA 包装层负责 lift（见 c-module.md §5 句柄约定）。
 *   - handle = malloc 指针转 int48（TA 侧唯一可见值）；防伪造交给 TA 层
 *     单构造 ADT（c-module.md §5）。actor 死亡泄漏按 design §4.3 已接受，
 *     M1 在 supervisor 层补 free 路径。
 *
 * 行号语义（0 起）：line_of(h, pos) 收 pos ∈ [0, length]，'\n' 归属其所在
 * 行；pos == length 视作末行之后的哨兵（若文本以 '\n' 结尾即多出的空末行）。
 * pos_of_line(h, n) 收 n ∈ [0, 行数-1]，返回该行首字节偏移；n 越界 → -1。
 */
#include "ta.h"

#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct Text {
    char *data;
    long len;
    long cap;
    long *lstart; /* 行首偏移表；lstale 清零前有效 */
    long nlines;  /* lstart 元素个数；空文本也是 1 行 */
    int lstale;   /* 行索引需重建 */
    int dirty;    /* 自 set_clean 以来被修改 */
} Text;

/* handle → Text*。TA int 是 int48（正区间上界 2^47-1），macOS 用户态指针
 * 远小于该值；越界/非 int 一律判非法（-1 硬错误路径）。 */
static Text *text_of(Val v) {
    if (!val_is_int(v))
        return NULL;
    int64_t h = val_get_int(v);
    if (h <= 0 || h > ((int64_t)1 << 47) - 1)
        return NULL;
    return (Text *)(uintptr_t)h;
}

/* 重建惰性行索引：一次扫描数 '\n'，再一次扫描填行首偏移。 */
static int index_lines(Text *t) {
    if (!t->lstale)
        return 0;
    long n = 1;
    for (long i = 0; i < t->len; i++)
        if (t->data[i] == '\n')
            n++;
    long *ns = realloc(t->lstart, (size_t)n * sizeof(long));
    if (!ns)
        return -1;
    t->lstart = ns;
    t->lstart[0] = 0;
    long k = 1;
    for (long i = 0; i < t->len; i++)
        if (t->data[i] == '\n')
            t->lstart[k++] = i + 1;
    t->nlines = n;
    t->lstale = 0;
    return 0;
}

/* ---------- 可变操作 ---------- */

static Val text_new(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)args;
    (void)nargs;
    Text *t = calloc(1, sizeof(Text));
    if (!t)
        return val_int(-1);
    t->lstale = 1;
    return val_int((int64_t)(uintptr_t)t);
}

static Val text_free(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t)
        return val_int(-1);
    free(t->data);
    free(t->lstart);
    free(t);
    return val_int(1);
}

/* insert(h, pos, bytes) -> new_len。pos ∈ [0, length]，空插入是 no-op。 */
static Val text_insert(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t || !val_is_int(args[1]) || !val_is_string(args[2]))
        return val_int(-1);
    long pos = (long)val_get_int(args[1]);
    HeapString *s = val_get_string(args[2]);
    long n = s->len;
    if (pos < 0 || pos > t->len)
        return val_int(-1);
    if (n == 0)
        return val_int(t->len);
    if (t->len > LONG_MAX - n)
        return val_int(-1);
    if (t->len + n > t->cap) {
        long ncap = t->cap > 0 ? t->cap : 64;
        while (ncap < t->len + n) {
            if (ncap > LONG_MAX / 2)
                return val_int(-1);
            ncap *= 2;
        }
        char *nd = realloc(t->data, (size_t)ncap);
        if (!nd)
            return val_int(-1);
        t->data = nd;
        t->cap = ncap;
    }
    memmove(t->data + pos + n, t->data + pos, (size_t)(t->len - pos));
    memcpy(t->data + pos, s->data, (size_t)n);
    t->len += n;
    t->lstale = 1;
    t->dirty = 1;
    return val_int(t->len);
}

/* delete(h, pos, len) -> 被删文本 string（design §4.3：TA 侧 undo 记录取用）。
 * pos/len 越界 → int -1 硬错误；len==0 返回空串。 */
static Val text_delete(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t || !val_is_int(args[1]) || !val_is_int(args[2]))
        return val_int(-1);
    long pos = (long)val_get_int(args[1]);
    long n = (long)val_get_int(args[2]);
    if (pos < 0 || n < 0 || pos > t->len || n > t->len - pos)
        return val_int(-1);
    Val removed = val_string(p, n > 0 ? t->data + pos : "", (int)n);
    if (n > 0) {
        memmove(t->data + pos, t->data + pos + n, (size_t)(t->len - pos - n));
        t->len -= n;
        t->lstale = 1;
        t->dirty = 1;
    }
    return removed;
}

/* ---------- 只读查询 ---------- */

static Val text_length(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t)
        return val_int(-1);
    return val_int(t->len);
}

/* slice(h, pos, len) -> string。 */
static Val text_slice(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t || !val_is_int(args[1]) || !val_is_int(args[2]))
        return val_int(-1);
    long pos = (long)val_get_int(args[1]);
    long n = (long)val_get_int(args[2]);
    if (pos < 0 || n < 0 || pos > t->len || n > t->len - pos)
        return val_int(-1);
    return val_string(p, n > 0 ? t->data + pos : "", (int)n);
}

/* line_of(h, pos) -> 行号。行索引重建后二分查「最后一个行首 <= pos」。 */
static Val text_line_of(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t || !val_is_int(args[1]))
        return val_int(-1);
    long pos = (long)val_get_int(args[1]);
    if (pos < 0 || pos > t->len || index_lines(t) < 0)
        return val_int(-1);
    long lo = 0, hi = t->nlines - 1;
    while (lo < hi) {
        long mid = (lo + hi + 1) / 2;
        if (t->lstart[mid] <= pos)
            lo = mid;
        else
            hi = mid - 1;
    }
    return val_int(lo);
}

/* pos_of_line(h, n) -> 行首字节偏移；n 越界 → -1。 */
static Val text_pos_of_line(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t || !val_is_int(args[1]))
        return val_int(-1);
    long n = (long)val_get_int(args[1]);
    if (n < 0 || index_lines(t) < 0 || n >= t->nlines)
        return val_int(-1);
    return val_int(t->lstart[n]);
}

/* ---------- 脏标记 ---------- */

static Val text_dirty(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t)
        return val_int(-1);
    return val_int(t->dirty);
}

static Val text_set_clean(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    Text *t = text_of(args[0]);
    if (!t)
        return val_int(-1);
    t->dirty = 0;
    return val_int(0);
}

/* ---------- char_width：wcwidth 区间表查询 ----------
 *
 * rune = TA 侧解码好的 Unicode 码点（design §6：char_width(rune)）。
 * 覆盖（task 约束）：ASCII=1、CJK/全角=2、组合字符=0、其余按常用区间表；
 * 不追求完美，区间表可扩展（按 lo 升序，线性扫）。
 */
typedef struct {
    long lo, hi;
    int w;
} WidthRange;

static const WidthRange width_table[] = {
    /* 组合记号 / 零宽格式字符（常用区间） */
    {0x0300, 0x036F, 0}, /* Combining Diacritical Marks */
    {0x0483, 0x0489, 0},
    {0x0591, 0x05BD, 0}, /* Hebrew marks */
    {0x05BF, 0x05C7, 0},
    {0x0610, 0x061A, 0}, /* Arabic marks */
    {0x064B, 0x065F, 0},
    {0x0670, 0x0670, 0},
    {0x06D6, 0x06ED, 0},
    {0x0730, 0x074A, 0}, /* Syriac marks */
    {0x07A6, 0x07B0, 0}, /* Thaana marks */
    {0x0816, 0x082D, 0},
    {0x0900, 0x0902, 0}, /* Devanagari signs（近似） */
    {0x093A, 0x093A, 0},
    {0x093C, 0x093C, 0},
    {0x0941, 0x0948, 0},
    {0x094D, 0x094D, 0},
    {0x0951, 0x0957, 0},
    {0x0E31, 0x0E31, 0}, /* Thai marks */
    {0x0E34, 0x0E3A, 0},
    {0x0E47, 0x0E4E, 0},
    {0x1AB0, 0x1AFF, 0}, /* Combining Diacriticals Extended */
    {0x1DC0, 0x1DFF, 0}, /* Combining Diacriticals Supplement */
    {0x200B, 0x200F, 0}, /* ZW space..RLM */
    {0x202A, 0x202E, 0}, /* bidi controls */
    {0x2060, 0x2064, 0}, /* word joiner etc. */
    {0x20D0, 0x20F0, 0}, /* Combining marks for symbols */
    {0xFE00, 0xFE0F, 0}, /* Variation Selectors */
    {0xFE20, 0xFE2F, 0}, /* Combining Half Marks */
    {0xFEFF, 0xFEFF, 0}, /* BOM / ZWNBSP */
    {0xE0100, 0xE01EF, 0}, /* Variation Selectors Supplement */
    /* 宽字符（CJK/全角等） */
    {0x1100, 0x115F, 2},  /* Hangul Jamo */
    /* BMP emoji / symbols with East Asian Width W: terminals draw them in
       two cells. Missing these made every later column (caret + selection)
       drift by one cell after a ✅ / ❌ in the same line. */
    {0x231A, 0x231B, 2},
    {0x2329, 0x232A, 2},
    {0x23E9, 0x23EC, 2},
    {0x23F0, 0x23F0, 2},
    {0x23F3, 0x23F3, 2},
    {0x25FD, 0x25FE, 2},
    {0x2614, 0x2615, 2},
    {0x2630, 0x2637, 2},
    {0x2648, 0x2653, 2},
    {0x267F, 0x267F, 2},
    {0x268A, 0x268F, 2},
    {0x2693, 0x2693, 2},
    {0x26A1, 0x26A1, 2},
    {0x26AA, 0x26AB, 2},
    {0x26BD, 0x26BE, 2},
    {0x26C4, 0x26C5, 2},
    {0x26CE, 0x26CE, 2},
    {0x26D4, 0x26D4, 2},
    {0x26EA, 0x26EA, 2},
    {0x26F2, 0x26F3, 2},
    {0x26F5, 0x26F5, 2},
    {0x26FA, 0x26FA, 2},
    {0x26FD, 0x26FD, 2},
    {0x2705, 0x2705, 2},
    {0x270A, 0x270B, 2},
    {0x2728, 0x2728, 2},
    {0x274C, 0x274C, 2},
    {0x274E, 0x274E, 2},
    {0x2753, 0x2755, 2},
    {0x2757, 0x2757, 2},
    {0x2795, 0x2797, 2},
    {0x27B0, 0x27B0, 2},
    {0x27BF, 0x27BF, 2},
    {0x2B1B, 0x2B1C, 2},
    {0x2B50, 0x2B50, 2},
    {0x2B55, 0x2B55, 2},
    {0x2E80, 0x303E, 2},  /* CJK Radicals..CJK Symbols（含 U+3000 全角空格） */
    {0x3041, 0x33FF, 2},  /* Kana..CJK Compatibility */
    {0x3400, 0x4DBF, 2},  /* CJK Ext A */
    {0x4E00, 0x9FFF, 2},  /* CJK Unified */
    {0xA000, 0xA4CF, 2},  /* Yi */
    {0xA960, 0xA97F, 2},  /* Hangul Jamo Extended-A */
    {0xAC00, 0xD7A3, 2},  /* Hangul Syllables */
    {0xF900, 0xFAFF, 2},  /* CJK Compatibility Ideographs */
    {0xFE10, 0xFE19, 2},  /* Vertical Forms */
    {0xFE30, 0xFE6F, 2},  /* CJK Compatibility Forms..Fullwidth Signs */
    {0xFF00, 0xFF60, 2},  /* Fullwidth Forms */
    {0xFFE0, 0xFFE6, 2},  /* Fullwidth Signs */
        {0x1F300, 0x1F64F, 2}, /* Emoji（常用区，长尾 M4 收） */
    {0x1F900, 0x1F9FF, 2},
    {0x20000, 0x2FFFD, 2}, /* CJK Ext B..F */
    {0x30000, 0x3FFFD, 2}, /* CJK Ext G..H */
};

static int rune_width(long cp) {
    if (cp < 0)
        return -1;
    if (cp < 0x80)
        return 1; /* ASCII=1（含控制字节，显示策略归 view 层） */
    for (size_t i = 0; i < sizeof(width_table) / sizeof(width_table[0]); i++)
        if (cp >= width_table[i].lo && cp <= width_table[i].hi)
            return width_table[i].w;
    return 1;
}

static Val text_char_width(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    (void)nargs;
    if (!val_is_int(args[0]))
        return val_int(-1);
    return val_int(rune_width((long)val_get_int(args[0])));
}

/* ---------- 导出表 + 动态模块入口 ---------- */

TaFunc text_funcs[] = {
    {"new", text_new, 0},
    {"free", text_free, 1},
    {"insert", text_insert, 3},
    {"delete", text_delete, 3},
    {"length", text_length, 1},
    {"slice", text_slice, 3},
    {"line_of", text_line_of, 2},
    {"pos_of_line", text_pos_of_line, 2},
    {"char_width", text_char_width, 1},
    {"dirty", text_dirty, 1},
    {"set_clean", text_set_clean, 1},
    {NULL, NULL, 0},
};

void vm_load_self(VM *vm) { vm_register_module(vm, "text", text_funcs, 11); }