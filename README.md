# Rigel-1: a 24-core / 48-thread open-source RISC-V processor (Gen 1)

Rigel-1 is the first generation of the **Rigel** CPU family: a complete,
synthesizable processor design written in Verilog, with 24 cores, 2 hardware
threads per core (48 threads), a 3-level cache hierarchy and an on-chip
network. The product configuration carries **819 MiB of on-chip cache** and
targets a **7.0 GHz turbo** clock.

![Rigel-1 block diagram](docs/rigel1_block_diagram.svg)

> **What this is, and what it is not.** This repository is the *design* of
> the chip: the RTL that real processors start from, plus a test bench, a
> golden reference model, test programs and synthesis scripts. It runs in
> simulation and synthesizes to logic gates. It has **not** been
> manufactured: building the physical chip needs a semiconductor foundry.
> The clock speed and power numbers are design targets, not measurements.
> Rigel uses the open RISC-V instruction set, so it runs RISC-V programs; it
> cannot run Windows or x86 software. See [docs/SPEC.md](docs/SPEC.md).

## At a glance

| | Rigel-1 |
|---|---|
| Instruction set | RISC-V **RV64IMA** + Zicsr + Zifencei (64-bit integer, multiply/divide, atomics), machine mode |
| Cores / threads | **24 cores / 48 hardware threads** (2 per core, fine-grained multithreading) |
| Pipeline | 5-stage in-order (fetch, decode, execute, memory, writeback), branch prediction in decode |
| L1 caches | 64 KiB instruction + 64 KiB data per core |
| L2 cache | 2 MiB per core (48 MiB total) |
| L3 cache | **768 MiB** shared, 8 slices x 96 MiB, cache-coherent |
| Total cache | **819 MiB** (product configuration) |
| Clock target | 7.0 GHz turbo (1-2 cores), 5.0 GHz all-core: see [the honest clock notes](docs/SPEC.md#3-the-7-ghz-target-honestly) |
| Interrupts | per-thread timer and software interrupts (CLINT) |
| Package concept | 58 x 58 mm, compute die + 8 cache chiplets + 2 IO dies ([drawing](docs/rigel1_package.svg)) |

Every size is a parameter. The simulations below use the same RTL with small
caches (4 KiB L1s, 16 KiB L2, 4 x 32 KiB L3) so that they run quickly.

## Results

**Correctness**

* **Golden-model checking.** 170 randomly generated programs (about 580,000
  instructions in total) were run on the RTL and on an independent
  instruction-set simulator ([tools/rigel_iss.py](tools/rigel_iss.py)).
  Every retired instruction, its result register and value, and the final
  memory signature match.
* **Directed tests** (`python tools/rigel.py test`):

| Test | What it checks | 2 cores / 4 threads | 24 cores / 48 threads |
|---|---|---|---|
| `isa` | 36 ALU / multiply / divide edge cases (overflow, divide by zero) | PASS | |
| `traps` | all 14 exception types: cause, faulting address, return path, CSRs | PASS | |
| `hello` | every thread prints, then all meet at a barrier | PASS | PASS |
| `atomics` | AMO add/or/xor/min/max, LR/SC loops and a spinlock, all threads at once | PASS | PASS (no lost updates) |
| `coherence` | false sharing, a message ring through every thread, store-buffering litmus test | PASS | PASS |
| `interrupts` | software interrupts wake sleeping threads; timer interrupt | PASS | PASS (47 IPIs in 7,563 cycles) |
| `primes` | parallel sieve: pi(30000) = 3245 | PASS | |
| `matmul` | 32x32 matrix multiply; checksum equals the golden model's | PASS | |
| `mandel` | Mandelbrot render; image checksum equals the golden model's | PASS | PASS (same image) |
| `bench` | throughput: 1 thread, 2 threads on one core, all threads | PASS | PASS (21x throughput) |

On the full chip the whole machine reaches up to **9.1 instructions per
cycle** (`coherence`), 7.7 on `mandel` and 5.1 on `hello`.

Here is the Mandelbrot set drawn by all 48 threads of the simulated chip
(`python tools/rigel.py sim mandel`); its checksum is identical to the
golden model's:

```
                      .......:-+@....
                   .........::%*:.....
                  .........:-@@@+.......
                .......:::::-@@@-::......
              ........:%@=@@@@@@@@@=-%+..
           ..........:-+@@@@@@@@@@@@@@:...
       .....-.......:-@@@@@@@@@@@@@@@@-:..
   .........:@=-@%::-@@@@@@@@@@@@@@@@@*:...
  .........:-*@@@@@*=@@@@@@@@@@@@@@@@@@@...
 ........:==*@@@@@@@@@@@@@@@@@@@@@@@@@*....
@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@-.....
 ........:==*@@@@@@@@@@@@@@@@@@@@@@@@@*....
  .........:-*@@@@@*=@@@@@@@@@@@@@@@@@@@...
   .........:@=-@%::-@@@@@@@@@@@@@@@@@*:...
       .....-.......:-@@@@@@@@@@@@@@@@-:..
           ..........:-+@@@@@@@@@@@@@@:...
              ........:%@=@@@@@@@@@=-%+..
                .......:::::-@@@-::......
                  .........:-@@@+.......
                   .........::%*:.....
```

**Performance** (`bench`: every thread runs the same kernel; cycles until
all of them are done):

| Chip | 1 thread | 2 threads on 1 core | all threads |
|---|---|---|---|
| **24 cores** | 9,709 cycles | 13,598 cycles, **1.42x** | **48 threads: 22,199 cycles, 20.99x** |
| 2 cores | 8,577 cycles | 13,606 cycles, 1.26x | 4 threads: 13,666 cycles, 2.51x |

On the full chip, 48 threads do 21 times the work of one thread in 2.3 times
the time (chip IPC 4.75 for the whole run). A single thread reaches about
0.5-0.6 instructions per cycle on this kernel. The second thread on a core
helps less here than on memory-bound code because both threads share one
multiply/divide unit and this kernel multiplies every iteration.

**Synthesis** (Yosys, [synth/](synth/)):

* One core tile (core + 2 threads + L1I + L1D + store buffers + MUL/DIV + L2)
  synthesizes to **79,838 generic logic gates and about 3,600 flip-flops**,
  plus 79 RAM blocks (cache banks, tags, register file, store buffers)
  ([result](synth/results/tile_generic_stat.txt)). The 64x64-bit multiplier
  is a large share of the gates.
* The **full product configuration** (24 cores, 64 KiB + 64 KiB L1, 2 MiB L2
  per core, 8 x 96 MiB L3) elaborates in Yosys. The generated memories are
  exactly 96.00 MiB of data per L3 slice, 2.00 MiB per L2 and 64 KiB per L1,
  which is 819 MiB of cache.

**FPGA (Rigel-1.1)** ([docs/FPGA.md](docs/FPGA.md)):

* Every cache array is now built from RAM primitives that FPGA tools map to
  block RAM and LUT RAM (and ASIC flows to SRAM macros), with identical
  behaviour: the full test suite and the 24-core run still pass.
* The board build (`fpga/`, 1 core / 2 threads, 128 KiB of block-RAM memory,
  UART console, LEDs) runs `hello`, `atomics` and `mandel` in simulation over
  its UART.
* Yosys maps it onto a Lattice ECP5 in **54,449 LUTs, 135 block RAMs and 16
  multipliers: about 65% of an ECP5-85F** (the ULX3S board). Place-and-route
  and real hardware are not tested yet.

## Repository layout

```
rtl/          the processor (Verilog)
  rigel_core.v      2-thread 5-stage pipeline, CSRs, traps, interrupts
  rigel_l1i.v       L1 instruction cache
  rigel_l1d.v       L1 data cache (write-through, coherent)
  rigel_sb.v        write-combining store buffer (one per thread)
  rigel_mdu.v       multiply / divide unit
  rigel_l2.v        private L2 cache
  rigel_tile.v      core + L2
  rigel_noc.v       on-chip network + coherence broadcast
  rigel_l3_slice.v  shared L3 slice, atomics, LR/SC reservations
  rigel_mem_arb.v   L3 -> memory arbiter
  rigel_io.v        CLINT timer/IPIs, console, chip info
  rigel_ram.v       RAM primitive behind cache data (block RAM / SRAM)
  rigel_lutram.v    multi-read-port RAM for tags and store buffers (LUT RAM)
  rigel_soc.v       the whole chip
fpga/              Rigel-1.1 FPGA build: board top level, UART, ULX3S pins
tb/tb_rigel.v      test bench (DRAM model, console, exit codes, stats)
tb/tb_fpga.v       test bench for the FPGA build (UART receiver, LEDs)
sw/common/         startup code, linker scripts, runtime (printf, locks, barrier)
sw/tests/          test and demo programs in C
tools/rigel.py     build / simulate / test driver
tools/rigel_iss.py golden reference model (instruction-set simulator)
tools/gen_random.py random program generator for differential testing
synth/             Yosys synthesis scripts and results
docs/              architecture, product spec, diagrams
```

## Quick start

You need Python 3.10+, [Icarus Verilog](https://steveicarus.github.io/iverilog/)
and a RISC-V C compiler. The easiest compiler is Zig's bundled Clang from
PyPI (a normal `riscv64-unknown-elf-gcc` works too):

```
pip install ziglang yowasp-yosys
```

Then:

```
python tools/rigel.py sim hello --cores 4        # 8 threads say hello
python tools/rigel.py sim mandel --cores 8       # 16 threads render a Mandelbrot set
python tools/rigel.py sim hello                  # the full chip: 24 cores, 48 threads
python tools/rigel.py test --cores 2             # directed test suite
python tools/rigel.py random 20                  # RTL vs golden model, 20 random programs
python tools/rigel.py fpga-sim hello             # the FPGA board build, console over UART
python tools/rigel.py fpga-synth hello           # map the FPGA build onto a Lattice ECP5
yowasp-yosys synth/tile_generic.ys               # synthesize one core tile
yowasp-yosys synth/product_check.ys              # elaborate the 819 MiB product chip
```

`sim` options: `--cores N` (default 24), `--slices N`, `--trace` (print
every retired instruction), `--stats`, `--max-cycles N`, `--mem-lat N`.
Icarus Verilog simulates the full 24-core chip at roughly 150-200 cycles per
second, so full-chip runs take minutes to hours; use fewer cores to iterate.

### Writing your own program

Programs are plain C. Every hart runs `main()`; `rg_hartid()` tells you which
one you are. When hart 0 returns, its return value is the exit code.

```c
#include "rigel.h"

int main(void)
{
    unsigned h = rg_hartid();               /* 0 .. 47 */
    rg_printf("hello from hart %u\n", h);
    rg_barrier();                           /* wait for all 48 */
    return 0;
}
```

Save it as `sw/tests/mine.c` and run `python tools/rigel.py sim mine`.
The runtime gives you `rg_printf`, `rg_lock`/`rg_unlock`, `rg_barrier`,
GCC atomics (`__atomic_*`), cycle counters and the CLINT for interrupts.

## How it works (short version)

* Each core runs **two threads**. Every cycle it fetches from whichever
  thread is ready, so when one thread waits for memory, the other one keeps
  the pipeline busy.
* The pipeline **never stalls**: an instruction that cannot proceed is
  replayed, and its thread sleeps until the reason goes away. Cache misses,
  atomics and multiply/divide finish later through a separate register-file
  write port.
* Stores go to a per-thread **write-combining store buffer** and drain to the
  shared **L3**, which is the coherence point. Each committed store sends an
  invalidation to every other core in the same cycle, so all 48 threads see
  memory consistently.
* Atomics (`amoadd`, `amoswap`, `lr/sc`, ...) run inside the L3.

Full details: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Generations

| Generation | Status | Highlights |
|---|---|---|
| **Rigel-1** | this repository | 24C/48T, RV64IMA, in-order, 819 MiB cache configuration |
| **Rigel-1.1** | this repository | FPGA-ready caches; board build with UART console, 1 core / 2 threads fits a Lattice ECP5-85F (ULX3S) ([FPGA.md](docs/FPGA.md)) |
| Rigel-2 | planned | RV64GC + MMU (boots Linux), write-back MESI caches, dual-issue, deeper pipeline toward 5-6 GHz, FPGA build |
| Rigel-3 | planned | out-of-order cores, vector unit, chiplet package, 7 GHz turbo target |

See the [roadmap](docs/SPEC.md#6-generations-roadmap) and
[how a Rigel could become real hardware](docs/SPEC.md#7-how-a-rigel-could-become-real-hardware).

## License

MIT, see [LICENSE](LICENSE). Use it, change it, build on it.
