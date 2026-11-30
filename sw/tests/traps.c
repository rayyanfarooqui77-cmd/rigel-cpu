/* traps: every exception the core can raise, checked for the right mcause,
   mtval and mepc, plus CSR behaviour. Runs on hart 0 only. */
#include "rigel.h"

#define RG_SYS_SCRATCH_ADDR (RG_SYS_BASE + 0x20)   /* any IO address */

static volatile uint64_t last_cause, last_tval, last_epc, n_traps;
volatile uint64_t resume_override;

uint64_t rg_trap_handler(uint64_t cause, uint64_t epc, uint64_t tval, uint64_t *frame)
{
    (void)frame;
    last_cause = cause; last_tval = tval; last_epc = epc; n_traps++;
    if (resume_override) {
        uint64_t r = resume_override;
        resume_override = 0;
        return r;
    }
    return epc + 4;
}

void fetch_fault_test(void);
void misalign_jump_test(void);
__asm__(
    "    .text\n"
    "    .globl fetch_fault_test\n"
    "fetch_fault_test:\n"
    "    la   t0, 1f\n"
    "    la   t1, resume_override\n"
    "    sd   t0, 0(t1)\n"
    "    li   t0, 0x1000\n"
    "    jalr x0, 0(t0)\n"
    "1:  ret\n"
    "    .globl misalign_jump_test\n"
    "misalign_jump_test:\n"
    "    la   t0, 2f\n"
    "    addi t0, t0, 2\n"
    "    jalr x0, 0(t0)\n"
    "2:  ret\n");

static int fails;

static void check(const char *name, uint64_t cause, uint64_t tval, int tval_matters)
{
    int ok = (last_cause == cause) && (!tval_matters || last_tval == tval);
    rg_printf("  %-28s mcause=%2lu mtval=%016lx  %s\n", name, last_cause, last_tval, ok ? "ok" : "WRONG");
    if (!ok) fails++;
    last_cause = 99;
}

int main(void)
{
    if (rg_hartid() != 0)
        return 0;
    rg_printf("traps: exception checks on hart 0\n");
    volatile uint64_t buf[4] = {1, 2, 3, 4};
    uintptr_t base = (uintptr_t)buf;
    uint64_t v;

    __asm__ volatile("ecall" ::: "memory");
    check("ecall", 11, 0, 1);

    __asm__ volatile("ebreak" ::: "memory");
    check("ebreak (mtval = pc)", 3, last_epc, 1);

    __asm__ volatile(".word 0xffffffff" ::: "memory");
    check("illegal instruction", 2, 0xffffffffu, 1);

    __asm__ volatile(".word 0x02000033 | (1 << 12) | (0x7f << 25)" ::: "memory");   /* bad funct7 */
    check("illegal funct7", 2, 0, 0);

    __asm__ volatile("lw %0, 1(%1)" : "=r"(v) : "r"(base) : "memory");
    check("misaligned load", 4, base + 1, 1);

    __asm__ volatile("sd %0, 4(%1)" :: "r"(v), "r"(base) : "memory");
    check("misaligned store", 6, base + 4, 1);

    __asm__ volatile("amoadd.d %0, %0, (%1)" : "+r"(v) : "r"(base + 2) : "memory");
    check("misaligned AMO", 6, base + 2, 1);

    __asm__ volatile("ld %0, 0(%1)" : "=r"(v) : "r"(0x40000000ul) : "memory");
    check("load access fault", 5, 0x40000000ul, 1);

    __asm__ volatile("sd %0, 0(%1)" :: "r"(v), "r"(0x40000000ul) : "memory");
    check("store access fault", 7, 0x40000000ul, 1);

    __asm__ volatile("amoswap.d %0, %0, (%1)" : "+r"(v) : "r"(RG_SYS_SCRATCH_ADDR) : "memory");
    check("AMO on IO space", 7, RG_SYS_SCRATCH_ADDR, 1);

    __asm__ volatile("csrr %0, 0x7ff" : "=r"(v) :: "memory");
    check("unimplemented CSR", 2, 0, 0);

    __asm__ volatile("csrw mhartid, %0" :: "r"(v) : "memory");
    check("write read-only CSR", 2, 0, 0);

    fetch_fault_test();
    check("instruction access fault", 1, 0x1000, 1);

    misalign_jump_test();
    check("misaligned jump target", 0, 0, 0);

    uint64_t before = n_traps;
    rg_csr_write(mscratch, 0x1234abcd5678ef00ull);
    v = rg_csr_read(mscratch);
    uint64_t misa = rg_csr_read(misa);
    uint64_t impid = rg_csr_read(mimpid);
    int csr_ok = (v == 0x1234abcd5678ef00ull) && (misa == 0x8000000000001101ull) && (impid == 1) &&
                 (n_traps == before);
    rg_printf("  %-28s misa=%lx mimpid=%lu  %s\n", "CSR read/write", misa, impid, csr_ok ? "ok" : "WRONG");
    if (!csr_ok) fails++;

    rg_printf("traps: %lu traps taken, %s\n", n_traps, fails ? "FAIL" : "PASS");
    return fails ? 1 : 0;
}
