# Rigel-1 product specification and roadmap

> **Read this first.** Rigel-1 exists as a verified, synthesizable RTL
> design (this repository). It has not been manufactured. Everything in the
> "product target" column is a design target or an engineering estimate for
> a future fabricated version, not a measurement.

## 1. Specification

| | Gen 1 RTL (this repo) | Rigel-1 product target |
|---|---|---|
| Instruction set | RV64IMA + Zicsr + Zifencei, machine mode | same |
| Cores / threads | 24 / 48 (parameter `NCORE`) | 24 / 48 |
| Core | 5-stage in-order, 2-way fine-grained multithreading | same core, deeper pipeline for the clock target (see 3.) |
| L1 instruction cache | parameter (sim: 4 KiB) | 64 KiB per core, 4-way |
| L1 data cache | parameter (sim: 4 KiB) | 64 KiB per core, 4-way |
| L2 cache | parameter (sim: 16 KiB) | 2 MiB per core, 8-way, private |
| L3 cache | parameter (sim: 4 x 32 KiB) | 768 MiB shared: 8 slices x 96 MiB, 12-way |
| **Total on-chip cache** | | **819 MiB (859 MB)** |
| Clock | design is clock-agnostic | 4.2 GHz base, 5.0 GHz all-core, **7.0 GHz turbo** on 1-2 cores |
| Memory | one line-wide memory port | 4 x DDR5-6400 (205 GB/s) |
| IO | CLINT, console, chip-info registers | + PCIe 5.0 x32, USB4, on an IO die |
| Package | n/a | 58 x 58 mm LGA, ~3,600 contacts, silicon interposer |
| Process | n/a | 2 nm-class compute die, SRAM-optimised cache dies |
| Power | n/a | TDP 170 W, peak 230 W (estimate) |

The product configuration is selected with RTL parameters
(`L1I_SETS=256 L1I_WAYS=4 L1D_SETS=256 L1D_WAYS=4 L2_SETS=4096 L2_WAYS=8
NSLICE=8 L3_SETS=131072 L3_WAYS=12`). `synth/product_check.ys` elaborates
the whole chip at that size.

### Where the 819 MiB comes from

| Level | Per core | x 24 cores | |
|---|---|---|---|
| L1I | 64 KiB | 1.5 MiB | |
| L1D | 64 KiB | 1.5 MiB | |
| L2 | 2 MiB | 48 MiB | |
| L3 | (shared) | 768 MiB | 8 slices x 96 MiB |
| **Total** | | **819 MiB** | = 858,783,744 bytes |

For scale: AMD's largest 3D V-Cache server chips carry about 1.1 GB of L3
across 96 cores. Rigel-1 puts 768 MiB behind only 24 cores, so each core
sees 32 MiB of L3, about 2.7 times more per core.

## 2. Package and shape

![Package concept](rigel1_package.svg)

Since the motherboard will be custom, the package shape is free. The choice
is a **square 58 x 58 mm package** with chiplets on a silicon interposer:

* **Compute die** (15 x 11 mm, 2 nm-class): 24 cores, 48 MiB of L2, the NoC.
* **8 L3 cache dies** (7.5 x 6.5 mm each, 96 MiB each): 4 above and 4 below
  the compute die, so every L3 slice is one short hop from the NoC.
* **2 IO dies**: DDR5 memory controllers on one side; PCIe and USB on the
  other.

Why not a round or star-shaped chip? Silicon dies are always rectangles,
because wafers are cut with straight saw lines. A square package spreads heat
and pins evenly and fits a standard cooler. The motherboard around the socket
can be any outline you like.

## 3. The 7 GHz target, honestly

Clock speed is not written in the RTL. It is decided by how much logic sits
between two flip-flops (the critical path), the manufacturing process, the
voltage and the cooling.

* Gen 1's 5-stage pipeline does a lot in each stage: the X stage does
  forwarding, a 64-bit ALU or branch compare and redirect; the M stage does
  tag compare, way select, load alignment and the store-buffer check. On a
  2 nm-class process that is roughly a **2.5 to 3.5 GHz** design.
* Reaching **7 GHz** (143 ps per cycle) needs about 18 gate delays per
  stage. That means a pipeline of roughly 13 to 15 stages, with 2-3 cycles
  for each L1 access. This is Rigel-2's main job.
* Desktop CPUs today boost to around 6 GHz out of the box; 7 GHz and beyond
  has been reached by overclockers using liquid nitrogen. 7 GHz is therefore
  a very aggressive target, reached only on 1-2 cores at high voltage, with
  strong liquid cooling.

## 4. Performance expectations

Gen 1 cores are simple in-order cores, so a single thread is much slower than
a modern desktop core at the same clock. Rigel-1's strength is throughput:
48 hardware threads, each hiding the others' memory latency, with a very
large cache. Measured numbers from simulation are in the main
[README](../README.md#results); multiply chip IPC by the clock to get
instructions per second (for example, a chip IPC of 12 at 5 GHz is 60
billion instructions per second).

## 5. Power estimate (rough)

| Part | Estimate at 5.0 GHz all-core |
|---|---|
| 24 in-order cores | 55 - 75 W |
| 48 MiB L2 + 768 MiB L3 (leakage + access) | 25 - 40 W |
| NoC | 10 - 15 W |
| IO dies (DDR5, PCIe, USB) | 30 - 40 W |
| **Total** | **~120 - 170 W** |

Turbo to 7 GHz on 1-2 cores raises their voltage (power grows with
voltage squared times frequency), which is why turbo is limited to a couple of
cores inside a 230 W peak budget.

## 6. Generations (roadmap)

| | Rigel-1 (Gen 1, this repo) | Rigel-2 (Gen 2) | Rigel-3 (Gen 3) |
|---|---|---|---|
| ISA | RV64IMA, M-mode | RV64GC (+ floating point, compressed), S/U modes, Sv39 MMU: boots Linux | + RVV 1.0 vector, hypervisor |
| Core | 5-stage in-order, 2 threads | 12-14 stage dual-issue in-order, 2 threads, branch predictor (gshare + BTB + RAS) | 4-wide out-of-order, 2 threads |
| Caches | write-through L1/L2, broadcast invalidation, line write-combining store buffer | write-back L1/L2, directory MESI, non-blocking caches | larger L1, prefetchers |
| Clock | 2.5-3.5 GHz class | 5-6 GHz class | 7 GHz turbo target |
| Prototype | simulation + synthesis; **Rigel-1.1: FPGA board build** | FPGA board (4+ cores, DDR) | chiplet ASIC |

## 7. How a Rigel could become real hardware

1. **Simulation and synthesis** (done for Gen 1): the logic is proven
   against a golden model and maps to gates.
2. **FPGA prototype** (Rigel-1.1): the caches are now built from FPGA-ready
   memories, and `fpga/` contains a board build with block-RAM main memory, a
   UART console and status LEDs, simulated end to end. One core (2 threads)
   synthesizes to about 65% of a Lattice ECP5-85F (the ULX3S board). See
   [FPGA.md](FPGA.md).
3. **Small ASIC test chip**: community shuttle programs make small chips on
   older processes (130 nm) for a few hundred dollars; one Rigel core would
   run at roughly 50-100 MHz.
4. **A full 24-core, 7 GHz product** needs a leading-edge foundry, a large
   team and well over 100 million dollars. That is how every commercial CPU
   is made.
