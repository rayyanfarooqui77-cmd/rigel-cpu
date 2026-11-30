/* matmul: C = A x B for 32x32 64-bit integer matrices, rows distributed
   over all harts. Hart 0 re-computes a sample of elements and a checksum. */
#include "rigel.h"

#define DIM 32

static int64_t A[DIM][DIM], B[DIM][DIM], C[DIM][DIM];
static volatile uint32_t next_init;
static volatile uint32_t next_row;

static int64_t gen(unsigned i, unsigned j, unsigned salt)
{
    uint64_t x = (uint64_t)(i * 131 + j * 7 + salt) * 0x9E3779B97F4A7C15ull;
    x ^= x >> 29; x *= 0xBF58476D1CE4E5B9ull; x ^= x >> 32;
    return (int64_t)(x % 2001) - 1000;
}

static int64_t elem(unsigned i, unsigned j)
{
    int64_t s = 0;
    for (unsigned k = 0; k < DIM; k++) s += A[i][k] * B[k][j];
    return s;
}

int main(void)
{
    unsigned h = rg_hartid();
    for (;;) {                                   /* parallel initialisation */
        unsigned i = __atomic_fetch_add(&next_init, 1u, __ATOMIC_RELAXED);
        if (i >= DIM) break;
        for (unsigned j = 0; j < DIM; j++) { A[i][j] = gen(i, j, 1); B[i][j] = gen(i, j, 2); }
    }
    rg_barrier();
    for (;;) {
        unsigned i = __atomic_fetch_add(&next_row, 1u, __ATOMIC_RELAXED);
        if (i >= DIM) break;
        for (unsigned j = 0; j < DIM; j++) C[i][j] = elem(i, j);
    }
    rg_barrier();
    if (h != 0)
        return 0;

    int ok = 1;
    uint64_t sum = 0;
    for (unsigned i = 0; i < DIM; i++)
        for (unsigned j = 0; j < DIM; j++) sum = sum * 31 + (uint64_t)C[i][j];
    for (unsigned t = 0; t < 32; t++) {
        unsigned i = (t * 7) % DIM, j = (t * 13 + 5) % DIM;
        if (C[i][j] != elem(i, j)) ok = 0;
    }
    rg_printf("matmul: %ux%u on %u harts, checksum %lx, spot checks %s\n",
              DIM, DIM, rg_nharts(), sum, ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}
