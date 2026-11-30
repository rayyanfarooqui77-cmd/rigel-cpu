/* isa: ALU and M-extension edge cases. Operands go through volatile
   variables so the CPU computes them, while the expected values are folded
   by the compiler at build time. Runs on hart 0 only. */
#include "rigel.h"

static int fails, checks;

#define CHECK(expr, want) do {                                             \
        uint64_t _g = (uint64_t)(expr), _w = (uint64_t)(want);            \
        checks++;                                                          \
        if (_g != _w) {                                                    \
            fails++;                                                       \
            rg_printf("  FAIL line %d: got %lx want %lx\n", __LINE__, _g, _w); \
        }                                                                  \
    } while (0)

int main(void)
{
    if (rg_hartid() != 0)
        return 0;
    volatile int64_t  sa = -7, sb = 2, smin = INT64_MIN, sm1 = -1, s0 = 0;
    volatile uint64_t ua = 0xF000000000000001ull, ub = 3, u0 = 0, uall = ~0ull;
    volatile int32_t  wa = -7, wb = 2, wmin = INT32_MIN, wm1 = -1, w0 = 0;
    volatile uint32_t uwa = 0xF0000001u, uwb = 3;
    volatile uint64_t sh = 63, sh5 = 31;

    CHECK(sa + sb, -5);
    CHECK(sa - sb, -9);
    CHECK(ua << sh, 0x8000000000000000ull);
    CHECK(ua >> sh, 1);
    CHECK((int64_t)ua >> sh, -1);
    CHECK(sa < sb, 1);
    CHECK(ua < ub, 0);
    CHECK((uint32_t)uwa << sh5, 0x80000000u);
    CHECK((int64_t)(int32_t)((uint32_t)uwa >> 4), 0x0F000000);
    CHECK((int64_t)(wa >> 1), -4);
    CHECK((int64_t)(int32_t)(uwa + uwb), (int32_t)0xF0000004u);

    CHECK(sa * sb, -14);
    CHECK((uint64_t)(((__int128)smin * sm1) >> 64), 0);
    CHECK((uint64_t)(((unsigned __int128)ua * ub) >> 64), 2);
    CHECK((uint64_t)(((__int128)sa * (__int128)(uint64_t)ub) >> 64), ~0ull);
    CHECK((int64_t)(wa * wb), -14);

    CHECK(sa / sb, -3);
    CHECK(sa % sb, -1);
    CHECK(ua / ub, 0xF000000000000001ull / 3);
    CHECK(ua % ub, 0xF000000000000001ull % 3);
    CHECK(wa / wb, -3);
    CHECK(wa % wb, -1);
    CHECK((int64_t)(int32_t)(uwa / uwb), (int32_t)(0xF0000001u / 3));
    CHECK((int64_t)(int32_t)(uwa % uwb), (int32_t)(0xF0000001u % 3));

    /* division corner cases defined by RISC-V (no traps) */
    int64_t q, r;
    __asm__ volatile("div %0, %1, %2" : "=r"(q) : "r"(sa), "r"(s0));
    CHECK(q, -1);
    __asm__ volatile("rem %0, %1, %2" : "=r"(r) : "r"(sa), "r"(s0));
    CHECK(r, -7);
    __asm__ volatile("divu %0, %1, %2" : "=r"(q) : "r"(ua), "r"(u0));
    CHECK(q, ~0ull);
    __asm__ volatile("remu %0, %1, %2" : "=r"(r) : "r"(ua), "r"(u0));
    CHECK(r, 0xF000000000000001ull);
    __asm__ volatile("div %0, %1, %2" : "=r"(q) : "r"(smin), "r"(sm1));
    CHECK(q, INT64_MIN);
    __asm__ volatile("rem %0, %1, %2" : "=r"(r) : "r"(smin), "r"(sm1));
    CHECK(r, 0);
    __asm__ volatile("divw %0, %1, %2" : "=r"(q) : "r"(wmin), "r"(wm1));
    CHECK(q, (int64_t)INT32_MIN);
    __asm__ volatile("remw %0, %1, %2" : "=r"(r) : "r"(wmin), "r"(wm1));
    CHECK(r, 0);
    __asm__ volatile("divuw %0, %1, %2" : "=r"(q) : "r"(uwa), "r"(w0));
    CHECK(q, ~0ull);
    __asm__ volatile("remuw %0, %1, %2" : "=r"(r) : "r"(uwa), "r"(w0));
    CHECK(r, (int64_t)(int32_t)0xF0000001u);
    __asm__ volatile("mulhu %0, %1, %2" : "=r"(q) : "r"(uall), "r"(uall));
    CHECK(q, ~0ull - 1);
    __asm__ volatile("mulhsu %0, %1, %2" : "=r"(q) : "r"(sm1), "r"(uall));
    CHECK(q, ~0ull);

    rg_printf("isa: %d checks, %d failures: %s\n", checks, fails, fails ? "FAIL" : "PASS");
    return fails ? 1 : 0;
}
