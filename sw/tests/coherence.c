/* coherence: stresses the cache-coherence protocol across all cores.
   1. false sharing  - many harts update their own bytes inside shared lines
   2. message passing - a token travels around a ring of all harts, with
                        data published before a release flag
   3. store buffering - Dekker-style litmus test with fences: two harts must
                        never both miss each other's store */
#include "rigel.h"

#define MAXH   64
#define ROUNDS 4
#define SB_ITERS 6

static volatile uint8_t  bytes[MAXH];                 /* 64 harts per line */
static volatile uint16_t halves[MAXH];
static volatile uint64_t ring_data[MAXH];
static volatile uint32_t ring_flag[MAXH];
static volatile uint32_t sb_x[MAXH / 2][16], sb_y[MAXH / 2][16];
static volatile uint32_t sb_bad;

int main(void)
{
    unsigned h = rg_hartid();
    unsigned n = rg_nharts();
    int ok = 1;

    /* 1. false sharing */
    for (int r = 0; r < 20; r++) {
        bytes[h] = (uint8_t)(bytes[h] + 1);
        halves[h] = (uint16_t)(halves[h] + 3);
    }
    rg_barrier();
    if (h == 0)
        for (unsigned i = 0; i < n; i++)
            if (bytes[i] != 20 || halves[i] != 60) {
                rg_printf("false sharing: hart %u has %u/%u\n", i, bytes[i], halves[i]);
                ok = 0;
            }

    /* 2. ring message passing */
    for (int r = 1; r <= ROUNDS; r++) {
        if (h == 0 && r > 0) {
            ring_data[0] = 1000u * r;
            __atomic_store_n(&ring_flag[0], (uint32_t)r, __ATOMIC_RELEASE);
        }
        if (h != 0) {
            unsigned prev = h - 1;
            while (__atomic_load_n(&ring_flag[prev], __ATOMIC_ACQUIRE) != (uint32_t)r)
                ;
            uint64_t d = ring_data[prev];
            if (d != 1000u * r + prev) { rg_printf("ring: hart %u got %lu\n", h, d); ok = 0; }
            ring_data[h] = d + 1;
            __atomic_store_n(&ring_flag[h], (uint32_t)r, __ATOMIC_RELEASE);
        } else {
            while (__atomic_load_n(&ring_flag[n - 1], __ATOMIC_ACQUIRE) != (uint32_t)r)
                ;
            if (ring_data[n - 1] != 1000u * r + n - 1) { rg_printf("ring wrap failed\n"); ok = 0; }
        }
    }
    rg_barrier();

    /* 3. store buffering with fences: pair (2k, 2k+1) */
    unsigned pair = h / 2;
    if (pair < n / 2) {
        for (int it = 0; it < SB_ITERS; it++) {
            volatile uint32_t *mine = (h & 1) ? &sb_y[pair][it] : &sb_x[pair][it];
            volatile uint32_t *other = (h & 1) ? &sb_x[pair][it] : &sb_y[pair][it];
            *mine = 1;
            rg_fence();
            uint32_t seen = *other;
            if (h & 1) sb_y[pair][it + 8] = seen; else sb_x[pair][it + 8] = seen;
        }
    }
    rg_barrier();
    if (h == 0) {
        for (unsigned p = 0; p < n / 2; p++)
            for (int it = 0; it < SB_ITERS; it++)
                if (sb_x[p][it + 8] == 0 && sb_y[p][it + 8] == 0) sb_bad++;
        if (sb_bad) { rg_printf("store buffering: %u forbidden outcomes\n", sb_bad); ok = 0; }
        rg_printf("coherence: false sharing, %d-round ring over %u harts, %u SB litmus pairs: %s\n",
                  ROUNDS, n, n / 2, ok ? "PASS" : "FAIL");
    }
    rg_barrier();
    return ok ? 0 : 1;
}
