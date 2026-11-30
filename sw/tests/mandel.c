/* mandel: renders the Mandelbrot set as ASCII art in 16.16 fixed point.
   Rows are handed out to all harts with an atomic ticket; hart 0 prints the
   picture and a checksum when everyone is done. */
#include "rigel.h"

#define W     48
#define H     20
#define ITER  32

static char img[H][W + 1];
static volatile uint32_t next_row;

static char pixel(int px, int py)
{
    const int64_t one = 1 << 16;
    int64_t cr = -2 * one + (px * 3 * one) / W;        /* -2.0 .. 1.0  */
    int64_t ci = -one + (py * 2 * one) / H;            /* -1.0 .. 1.0  */
    int64_t zr = 0, zi = 0;
    int i;
    for (i = 0; i < ITER; i++) {
        int64_t zr2 = (zr * zr) >> 16, zi2 = (zi * zi) >> 16;
        if (zr2 + zi2 > 4 * one) break;
        zi = ((2 * zr * zi) >> 16) + ci;
        zr = zr2 - zi2 + cr;
    }
    static const char shades[] = " .:-=+*#%@";
    return i >= ITER ? '@' : shades[(i * 9) / ITER];
}

int main(void)
{
    unsigned h = rg_hartid();
    for (;;) {
        unsigned y = __atomic_fetch_add(&next_row, 1u, __ATOMIC_RELAXED);
        if (y >= H) break;
        for (int x = 0; x < W; x++) img[y][x] = pixel(x, (int)y);
        img[y][W] = 0;
    }
    rg_barrier();
    if (h == 0) {
        uint64_t sum = 0;
        for (int y = 0; y < H; y++) {
            rg_printf("%s\n", img[y]);
            for (int x = 0; x < W; x++) sum = sum * 131 + (uint8_t)img[y][x];
        }
        rg_printf("mandel: %dx%d rendered by %u harts, checksum %lx\n", W, H, rg_nharts(), sum);
    }
    return 0;
}
