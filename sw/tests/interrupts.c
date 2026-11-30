/* interrupts: hart 0 wakes every other hart from WFI with a software
   interrupt (CLINT msip), then takes a timer interrupt (mtimecmp). */
#include "rigel.h"

#define MSI ((1ull << 63) | 3)
#define MTI ((1ull << 63) | 7)

static volatile uint32_t got_ipi[64];
static volatile uint32_t ipi_count;
static volatile uint32_t timer_fired;

uint64_t rg_trap_handler(uint64_t cause, uint64_t epc, uint64_t tval, uint64_t *frame)
{
    (void)tval; (void)frame;
    unsigned h = rg_hartid();
    if (cause == MSI) {
        RG_REG32(RG_CLINT_MSIP(h)) = 0;
        rg_fence();                                /* clear before returning */
        got_ipi[h]++;
        __atomic_fetch_add(&ipi_count, 1u, __ATOMIC_RELAXED);
        return epc;
    }
    if (cause == MTI) {
        RG_REG64(RG_CLINT_MTCMP(h)) = ~0ull;
        rg_fence();
        timer_fired++;
        return epc;
    }
    rg_printf("[hart %u] unexpected trap mcause=%lx mepc=%lx\n", h, cause, epc);
    rg_exit(0xDEAD);
}

int main(void)
{
    unsigned h = rg_hartid();
    unsigned n = rg_nharts();

    rg_csr_set(mie, 1u << 3);                       /* MSIE */
    rg_barrier();
    if (h != 0) {
        rg_csr_set(mstatus, 1u << 3);               /* MIE */
        while (!got_ipi[h])
            rg_wfi();
        rg_csr_clear(mstatus, 1u << 3);
        rg_barrier();
        return 0;
    }

    uint64_t t0 = rg_time();
    for (unsigned i = 1; i < n; i++)
        RG_REG32(RG_CLINT_MSIP(i)) = 1;
    while (__atomic_load_n(&ipi_count, __ATOMIC_ACQUIRE) != n - 1)
        ;
    uint64_t t_ipi = rg_time() - t0;

    rg_csr_set(mie, 1u << 7);                       /* MTIE */
    uint64_t start = rg_time();
    RG_REG64(RG_CLINT_MTCMP(0)) = start + 300;
    rg_csr_set(mstatus, 1u << 3);
    while (!timer_fired)
        rg_wfi();
    rg_csr_clear(mstatus, 1u << 3);
    uint64_t waited = rg_time() - start;
    rg_barrier();

    int ok = (timer_fired == 1) && (waited >= 300);
    for (unsigned i = 1; i < n; i++)
        if (got_ipi[i] != 1) ok = 0;
    rg_printf("interrupts: %u IPIs delivered in %lu cycles, timer fired after %lu cycles: %s\n",
              n - 1, t_ipi, waited, ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
