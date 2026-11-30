/* atomics: every hart hammers shared counters with AMOs, LR/SC loops and a
   spinlock at the same time; hart 0 checks that no update was lost. */
#include "rigel.h"

#define ITERS 16

static volatile uint64_t amo_counter;
static volatile uint32_t amo_counter32;
static volatile uint64_t lrsc_counter;
static volatile uint64_t locked_counter;
static volatile uint64_t or_mask;
static volatile int64_t  max_seen = -1;
static volatile int64_t  min_seen = 1 << 30;
static volatile uint64_t xor_acc;
static rg_lock_t lock;

static inline uint64_t lrsc_add(volatile uint64_t *p, uint64_t v)
{
    uint64_t old, fail;
    __asm__ volatile(
        "1: lr.d.aq %0, (%2)\n"
        "   add     t0, %0, %3\n"
        "   sc.d.rl %1, t0, (%2)\n"
        "   bnez    %1, 1b\n"
        : "=&r"(old), "=&r"(fail)
        : "r"(p), "r"(v)
        : "t0", "memory");
    return old;
}

int main(void)
{
    unsigned h = rg_hartid();
    unsigned n = rg_nharts();

    for (int i = 0; i < ITERS; i++) {
        __atomic_fetch_add(&amo_counter, 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&amo_counter32, 3, __ATOMIC_RELAXED);
        lrsc_add(&lrsc_counter, 2);
        rg_lock(&lock);
        locked_counter = locked_counter + 5;           /* plain load + store */
        rg_unlock(&lock);
    }
    __atomic_fetch_or(&or_mask, 1ull << h, __ATOMIC_RELAXED);
    __atomic_fetch_xor(&xor_acc, (uint64_t)h * 0x9E3779B97F4A7C15ull, __ATOMIC_RELAXED);
    int64_t mine = (int64_t)h;
    int64_t cur = max_seen;
    while (mine > cur && !__atomic_compare_exchange_n(&max_seen, &cur, mine, 0,
                                                      __ATOMIC_RELAXED, __ATOMIC_RELAXED))
        ;
    __asm__ volatile("amomin.d zero, %1, (%0)" :: "r"(&min_seen), "r"(mine) : "memory");

    rg_barrier();
    if (h != 0)
        return 0;

    uint64_t want_xor = 0;
    for (unsigned i = 0; i < n; i++) want_xor ^= (uint64_t)i * 0x9E3779B97F4A7C15ull;
    uint64_t want_mask = (n == 64) ? ~0ull : ((1ull << n) - 1);
    int ok = 1;
    ok &= amo_counter    == (uint64_t)n * ITERS;
    ok &= amo_counter32  == (uint32_t)(n * ITERS * 3);
    ok &= lrsc_counter   == (uint64_t)n * ITERS * 2;
    ok &= locked_counter == (uint64_t)n * ITERS * 5;
    ok &= or_mask        == want_mask;
    ok &= max_seen       == (int64_t)(n - 1);
    ok &= min_seen       == 0;
    ok &= xor_acc        == want_xor;
    rg_printf("atomics: %u harts x %d iterations\n", n, ITERS);
    rg_printf("  amoadd.d  %lu (want %lu)\n", amo_counter, (uint64_t)n * ITERS);
    rg_printf("  amoadd.w  %u (want %u)\n", amo_counter32, n * ITERS * 3);
    rg_printf("  lr/sc     %lu (want %lu)\n", lrsc_counter, (uint64_t)n * ITERS * 2);
    rg_printf("  spinlock  %lu (want %lu)\n", locked_counter, (uint64_t)n * ITERS * 5);
    rg_printf("  amoor     %lx, amomax %ld, amomin %ld, amoxor %lx\n",
              or_mask, max_seen, min_seen, xor_acc);
    rg_printf("atomics: %s\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
