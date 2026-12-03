// src/outq.c — B3-4 output backpressure counter.
//
// The exec actor and the editor are two actors in the same VM. A long child
// used to fill the editor's mailbox (and then its heap) with 4 KiB ExecOut
// chunks faster than the editor's frame FSM could consume them. This module
// holds ONE VM-wide credit counter: exec increments it when it sends a chunk,
// the editor decrements it when it actually applies that chunk (in view_ok's
// feed), and exec sleeps before the next net.read while the window is full.
//
// The counter is DISABLED until app/main.ta's ExecFlowOn arrives at exec.
// Tests that wire exec to a fake caller therefore keep their old unbounded
// behaviour byte-for-byte; no protocol message is sent to the editor.
#include "ta.h"

static volatile int g_enabled = 0;
static volatile int g_outstanding = 0;

static int fetch_add(int delta) {
    return __atomic_fetch_add(&g_outstanding, delta, __ATOMIC_SEQ_CST) + delta;
}

static int ack_one(void) {
    int cur = __atomic_load_n(&g_outstanding, __ATOMIC_SEQ_CST);
    while (cur > 0) {
        if (__atomic_compare_exchange_n(&g_outstanding, &cur, cur - 1, 0,
                                        __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST))
            return cur - 1;
    }
    return 0;
}

static Val outq_enable(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm; (void)args; (void)nargs;
    __atomic_store_n(&g_outstanding, 0, __ATOMIC_SEQ_CST);
    __atomic_store_n(&g_enabled, 1, __ATOMIC_SEQ_CST);
    return val_int(0);
}

static Val outq_sent(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm; (void)args; (void)nargs;
    if (!__atomic_load_n(&g_enabled, __ATOMIC_SEQ_CST))
        return val_int(0);
    return val_int(fetch_add(1));
}

static Val outq_ack(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm; (void)args; (void)nargs;
    if (!__atomic_load_n(&g_enabled, __ATOMIC_SEQ_CST))
        return val_int(0);
    return val_int(ack_one());
}

static Val outq_space(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm;
    if (!__atomic_load_n(&g_enabled, __ATOMIC_SEQ_CST))
        return val_int(1);
    int window = nargs > 0 ? val_get_int(args[0]) : 64;
    int n = __atomic_load_n(&g_outstanding, __ATOMIC_SEQ_CST);
    return val_int(n < window ? 1 : 0);
}

static Val outq_outstanding(VM *vm, Proc *p, Val *args, int nargs) {
    (void)p;
    (void)vm; (void)args; (void)nargs;
    return val_int(__atomic_load_n(&g_outstanding, __ATOMIC_SEQ_CST));
}

static TaFunc outq_funcs[] = {
    {"enable", outq_enable, 0},
    {"sent", outq_sent, 0},
    {"ack", outq_ack, 0},
    {"space", outq_space, 1},
    {"outstanding", outq_outstanding, 0},
    {NULL, NULL, 0},
};

void vm_load_self(VM *vm) { vm_register_module(vm, "outq", outq_funcs, 5); }