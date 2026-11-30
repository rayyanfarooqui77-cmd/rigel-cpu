/* bench: throughput scaling of Rigel-1.
   Phase 1: hart 0 alone runs the kernel (all other harts sleep in WFI).
   Phase 2: harts 0 and 1 (both threads of core 0) run it together.
   Phase 3: all harts run it together.
   The kernel mixes ALU work, multiplies, branches and L1-resident loads. */
#include "rigel.h"

#define ITERS 300
#define MSI ((1ull << 63) | 3)

static volatile uint32_t phase;
static volatile uint32_t done_count;
static volatile uint64_t sink[64];
static uint32_t table[256];

uint64_t rg_trap_handler(uint64_t cause, uint64_t epc, uint64_t tval, uint64_t *frame)
{
    (void)tval; (void)frame;
    if (cause == MSI) {
        RG_REG32(RG_CLINT_MSIP(rg_hartid())) = 0;
        rg_fence();
        return epc;
    }
    rg_printf("bench: unexpected trap %lx at %lx\n", cause, epc);
    rg_exit(0xDEAD);
}

static uint64_t kernel(uint64_t seed)
{
    uint64_t x = seed | 1, acc = 0;
    for (int i = 0; i < ITERS; i++) {
        x ^= x << 13; x ^= x >> 7; x ^= x << 17;          /* xorshift64 */
        acc += table[x & 255] * (x >> 59);
        if (acc & 1) acc ^= x; else acc += i;
    }
    return acc;
}

static void sleep_until(uint32_t p)
{
    rg_csr_set(mstatus, 1u << 3);
    while (__atomic_load_n(&phase, __ATOMIC_ACQUIRE) < p)
        rg_wfi();
    rg_csr_clear(mstatus, 1u << 3);
}

static void wake(unsigned from, unsigned to)
{
    for (unsigned i = from; i < to; i++) RG_REG32(RG_CLINT_MSIP(i)) = 1;
}

int main(void)
{
    unsigned h = rg_hartid();
    unsigned n = rg_nharts();
    rg_csr_set(mie, 1u << 3);

    if (h == 0) {
        for (int i = 0; i < 256; i++) table[i] = (uint32_t)(i * 2654435761u);
        rg_fence();
    }
    rg_barrier();

    if (h != 0) {
        sleep_until(h == 1 ? 2 : 3);
        sink[h] = kernel(h);
        __atomic_fetch_add(&done_count, 1u, __ATOMIC_ACQ_REL);
        return 0;
    }

    /* phase 1: one thread */
    uint64_t t0 = rg_cycles();
    sink[0] = kernel(0);
    uint64_t c1 = rg_cycles() - t0;

    /* phase 2: both threads of core 0 */
    __atomic_store_n(&phase, 2u, __ATOMIC_RELEASE);
    wake(1, 2);
    t0 = rg_cycles();
    sink[0] = kernel(100);
    while (__atomic_load_n(&done_count, __ATOMIC_ACQUIRE) < 1)
        ;
    uint64_t c2 = rg_cycles() - t0;

    /* phase 3: every thread on every core */
    __atomic_store_n(&phase, 3u, __ATOMIC_RELEASE);
    wake(2, n);
    t0 = rg_cycles();
    sink[0] = kernel(200);
    while (__atomic_load_n(&done_count, __ATOMIC_ACQUIRE) < n - 1)
        ;
    uint64_t c3 = rg_cycles() - t0;

    /* throughput relative to one thread, in hundredths */
    uint64_t s2 = (2 * c1 * 100) / c2;
    uint64_t s3 = ((uint64_t)n * c1 * 100) / c3;
    rg_printf("bench: kernel of %d iterations\n", ITERS);
    rg_printf("  1 thread            : %6lu cycles\n", c1);
    rg_printf("  2 threads, 1 core   : %6lu cycles  -> %lu.%02lux throughput (SMT)\n", c2, s2 / 100, s2 % 100);
    rg_printf("  %2u threads, %2u cores: %6lu cycles  -> %lu.%02lux throughput\n",
              n, n / 2, c3, s3 / 100, s3 % 100);
    return 0;
}
