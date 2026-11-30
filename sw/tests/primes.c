/* primes: parallel segmented sieve of Eratosthenes. Hart 0 finds the base
   primes up to sqrt(N); every hart then grabs segments with an atomic
   ticket and sieves them. pi(30000) = 3245. */
#include "rigel.h"

#define N      30000u
#define WANT   3245u
#define SEG    512u
#define NSEG   ((N + SEG - 1) / SEG)

static uint32_t base_primes[128];
static volatile uint32_t nbase;
static volatile uint32_t next_seg;
static volatile uint32_t total;
static volatile uint32_t ready;

int main(void)
{
    unsigned h = rg_hartid();

    if (h == 0) {
        static uint8_t small[320];
        uint32_t k = 0;
        for (uint32_t i = 2; i < 320; i++)
            if (!small[i]) {
                base_primes[k++] = i;
                for (uint32_t j = i * i; j < 320; j += i) small[j] = 1;
            }
        nbase = k;
        __atomic_store_n(&ready, 1u, __ATOMIC_RELEASE);
    }
    while (!__atomic_load_n(&ready, __ATOMIC_ACQUIRE))
        ;

    uint32_t mine = 0;
    uint8_t buf[SEG];                       /* on this hart's own stack */
    for (;;) {
        uint32_t s = __atomic_fetch_add(&next_seg, 1u, __ATOMIC_RELAXED);
        if (s >= NSEG) break;
        uint32_t lo = s * SEG, hi = lo + SEG;
        if (hi > N + 1) hi = N + 1;
        for (uint32_t i = 0; i < hi - lo; i++) buf[i] = 0;
        for (uint32_t b = 0; b < nbase; b++) {
            uint32_t p = base_primes[b];
            if (p * p >= hi) break;
            uint32_t start = p * p;
            if (start < lo) start = ((lo + p - 1) / p) * p;
            for (uint32_t j = start; j < hi; j += p) buf[j - lo] = 1;
        }
        for (uint32_t i = lo; i < hi; i++)
            if (i >= 2 && !buf[i - lo]) mine++;
    }
    __atomic_fetch_add(&total, mine, __ATOMIC_RELAXED);
    rg_barrier();
    if (h == 0) {
        rg_printf("primes: pi(%u) = %u on %u harts (want %u): %s\n",
                  N, total, rg_nharts(), WANT, total == WANT ? "PASS" : "FAIL");
        return total == WANT ? 0 : 1;
    }
    return 0;
}
