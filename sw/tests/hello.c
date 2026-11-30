/* hello: every one of the 48 hardware threads says hello, then they all
   meet at a barrier and hart 0 prints the chip configuration. */
#include "rigel.h"

int main(void)
{
    unsigned hart = rg_hartid();
    rg_printf("Hello from Rigel-1 hart %2u (core %2u, thread %u)\n", hart, hart / 2, hart % 2);
    rg_barrier();
    if (hart == 0) {
        rg_printf("\nAll %u harts checked in on %u cores.\n", rg_nharts(), rg_ncores());
        rg_printf("Caches in this build: L1I %lu KiB + L1D %lu KiB + L2 %lu KiB per core, L3 %lu KiB in %lu slices\n",
                  RG_REG64(RG_SYS_L1I) >> 10, RG_REG64(RG_SYS_L1D) >> 10, RG_REG64(RG_SYS_L2) >> 10,
                  RG_REG64(RG_SYS_L3) >> 10, RG_REG64(RG_SYS_SLICES));
    }
    return 0;
}
