/* Rigel-1 bare-metal runtime: console, printf, locks, barrier, traps. */
#include "rigel.h"

static rg_lock_t rg_con_lock;

void rg_lock(rg_lock_t *l)
{
    while (__atomic_exchange_n(&l->v, 1u, __ATOMIC_ACQUIRE) != 0u) {
        while (__atomic_load_n(&l->v, __ATOMIC_RELAXED) != 0u)
            ;
    }
}

void rg_unlock(rg_lock_t *l)
{
    __atomic_store_n(&l->v, 0u, __ATOMIC_RELEASE);
}

static void con_raw(const char *s, size_t n)
{
    volatile uint64_t *con = (volatile uint64_t *)RG_SYS_CONSOLE;
    for (size_t i = 0; i < n; i++)
        *con = (uint8_t)s[i];
}

void rg_putc(char c)
{
    rg_lock(&rg_con_lock);
    con_raw(&c, 1);
    rg_unlock(&rg_con_lock);
}

void rg_puts(const char *s)
{
    size_t n = 0;
    while (s[n]) n++;
    rg_lock(&rg_con_lock);
    con_raw(s, n);
    rg_unlock(&rg_con_lock);
}

/* ---------------------------------------------------------------- printf */
typedef struct { char *buf; size_t n, pos; } outbuf_t;

static void ob_put(outbuf_t *o, char c)
{
    if (o->pos + 1 < o->n) o->buf[o->pos] = c;
    o->pos++;
}

static void ob_num(outbuf_t *o, uint64_t v, unsigned base, int neg, int width, int zero, int upper)
{
    char tmp[24];
    int len = 0;
    const char *digits = upper ? "0123456789ABCDEF" : "0123456789abcdef";
    do { tmp[len++] = digits[v % base]; v /= base; } while (v);
    int total = len + (neg ? 1 : 0);
    if (!zero) while (total < width) { ob_put(o, ' '); total++; }
    if (neg) ob_put(o, '-');
    if (zero) while (total < width) { ob_put(o, '0'); total++; }
    while (len) ob_put(o, tmp[--len]);
}

int rg_vsnprintf(char *buf, size_t n, const char *fmt, va_list ap)
{
    outbuf_t o = { buf, n, 0 };
    for (; *fmt; fmt++) {
        if (*fmt != '%') { ob_put(&o, *fmt); continue; }
        fmt++;
        int zero = 0, width = 0, lng = 0, left = 0;
        if (*fmt == '-') { left = 1; fmt++; }
        if (*fmt == '0') { zero = 1; fmt++; }
        while (*fmt >= '0' && *fmt <= '9') width = width * 10 + (*fmt++ - '0');
        while (*fmt == 'l') { lng++; fmt++; }
        if (*fmt == 'z') { lng = 1; fmt++; }
        switch (*fmt) {
        case 'd': case 'i': {
            int64_t v = lng ? va_arg(ap, int64_t) : va_arg(ap, int);
            ob_num(&o, v < 0 ? (uint64_t)(-v) : (uint64_t)v, 10, v < 0, width, zero, 0);
            break;
        }
        case 'u': {
            uint64_t v = lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned);
            ob_num(&o, v, 10, 0, width, zero, 0);
            break;
        }
        case 'x': case 'X': {
            uint64_t v = lng ? va_arg(ap, uint64_t) : va_arg(ap, unsigned);
            ob_num(&o, v, 16, 0, width, zero, *fmt == 'X');
            break;
        }
        case 'p': {
            uint64_t v = (uint64_t)(uintptr_t)va_arg(ap, void *);
            ob_put(&o, '0'); ob_put(&o, 'x');
            ob_num(&o, v, 16, 0, 16, 1, 0);
            break;
        }
        case 'c': ob_put(&o, (char)va_arg(ap, int)); break;
        case 's': {
            const char *s = va_arg(ap, const char *);
            if (!s) s = "(null)";
            int len = 0;
            while (s[len]) len++;
            if (!left) while (len < width) { ob_put(&o, ' '); width--; }
            for (int i = 0; s[i]; i++) ob_put(&o, s[i]);
            if (left) while (len < width) { ob_put(&o, ' '); width--; }
            break;
        }
        case '%': ob_put(&o, '%'); break;
        case 0: fmt--; break;
        default: ob_put(&o, '%'); ob_put(&o, *fmt); break;
        }
    }
    if (n) buf[o.pos < n ? o.pos : n - 1] = 0;
    return (int)o.pos;
}

int rg_snprintf(char *buf, size_t n, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    int r = rg_vsnprintf(buf, n, fmt, ap);
    va_end(ap);
    return r;
}

int rg_printf(const char *fmt, ...)
{
    char buf[256];
    va_list ap;
    va_start(ap, fmt);
    int r = rg_vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    rg_puts(buf);
    return r;
}

void rg_exit(uint64_t code)
{
    rg_fence();
    RG_REG64(RG_SYS_EXIT) = code;
    for (;;) rg_wfi();
}

/* ---------------------------------------------------------------- barrier */
static volatile uint32_t rg_bar_count;
static volatile uint32_t rg_bar_gen;

void rg_barrier(void)
{
    uint32_t gen = __atomic_load_n(&rg_bar_gen, __ATOMIC_ACQUIRE);
    if (__atomic_add_fetch(&rg_bar_count, 1u, __ATOMIC_ACQ_REL) == rg_nharts()) {
        __atomic_store_n(&rg_bar_count, 0u, __ATOMIC_RELAXED);
        __atomic_store_n(&rg_bar_gen, gen + 1u, __ATOMIC_RELEASE);
    } else {
        while (__atomic_load_n(&rg_bar_gen, __ATOMIC_ACQUIRE) == gen)
            ;
    }
}

/* ---------------------------------------------------------------- traps */
__attribute__((weak))
uint64_t rg_trap_handler(uint64_t cause, uint64_t epc, uint64_t tval, uint64_t *frame)
{
    (void)frame;
    rg_printf("[hart %u] unexpected trap: mcause=%lx mepc=%lx mtval=%lx\n",
              rg_hartid(), cause, epc, tval);
    rg_exit(0xDEAD);
}
