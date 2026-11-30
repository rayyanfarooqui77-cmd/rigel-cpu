# Rigel-1.1 on an FPGA

Rigel-1.1 makes the design FPGA-ready and adds a board build in `fpga/`.
An FPGA is a chip whose logic can be rewired by loading a file into it, so
it lets you run the real Rigel logic on your desk without a chip factory.

## What changed in 1.1

All big arrays (cache data, L3 tags) are now built from one RAM primitive,
`rtl/rigel_ram.v` (one write port with byte enables, one clocked read port).
FPGA tools map that to block RAM, and ASIC tools map it to SRAM macros. The
caches are split into banks so that a line fill or a store update is still
a single write, which keeps the pipeline timing identical to Rigel-1. See
[ARCHITECTURE.md](ARCHITECTURE.md#storage-rigel-11).

## The board build

`fpga/rigel_fpga_top.v` wraps the chip for a board:

| | FPGA build |
|---|---|
| Cores / threads | 1 / 2 by default (fits an ECP5-85F); `NCORE=2` (4 threads) for a larger FPGA |
| Caches | L1I 4 KiB + L1D 4 KiB + L2 16 KiB per core, L3 32 KiB |
| Main memory | 128 KiB of block RAM, preloaded with the program |
| Console | UART, 115200 baud, 8N1, 256-byte buffer (back-pressures the chip) |
| LEDs | 0 heartbeat, 1 running, 2 pass, 3 fail, 7-4 exit code |
| Clock / reset | `clk` (25 MHz on a ULX3S), active-low reset button |

Programs are ordinary Rigel C programs linked with
`sw/common/link_fpga.ld` (128 KiB, 16 KiB of stack per hart).

## Simulate the board

```
python tools/rigel.py fpga-sim hello             # 1 core, 2 threads (board default)
python tools/rigel.py fpga-sim mandel --cores 2  # 2 cores, 4 threads
```

`tb/tb_fpga.v` drives the clock and reset button, decodes the UART line like
a USB-serial adapter and reports pass/fail from the LEDs. `hello`, `atomics`
and `mandel` pass on both the 1-core and 2-core builds (the Mandelbrot
checksum matches the golden model).

## Synthesize

```
python tools/rigel.py fpga-synth hello                       # Lattice ECP5 -> build/fpga/rigel_fpga.json
python tools/rigel.py fpga-synth hello --cores 2 --target xc7  # Xilinx 7-series estimate
```

Yosys results (logic synthesis, before place-and-route):

| Lattice ECP5 | 1 core / 2 threads | 2 cores / 4 threads | ECP5-85F has |
|---|---|---|---|
| Logic (LUT4) | **54,449** (65%) | 102,386 (122%) | 83,640 |
| Flip-flops | 15,644 | 28,010 | 83,640 |
| Block RAM (DP16KD, 18 Kbit) | 135 | 173 | 208 |
| Distributed RAM (DPR16X4) | 1,728 | 3,456 | built from logic slices |
| Multipliers (18x18) | 16 | 32 | 156 |
| Fits a ULX3S-85F? | **yes** | no | |

| Xilinx 7-series | 1 core / 2 threads | 2 cores / 4 threads | Artix-7 100T / 200T have |
|---|---|---|---|
| LUTs (logic + LUT RAM) | ~33,900 | ~64,900 | 63,400 / 134,600 |
| Flip-flops | 15,935 | 28,388 | 126,800 / 269,200 |
| Block RAM (RAMB36 equivalents) | 64 | 80 | 135 / 365 |
| DSP48 | 16 | 32 | 240 / 740 |
| Fits | **Artix-7 100T** (e.g. Arty A7-100T), ~53% | **Artix-7 200T**, ~48% (just over a 100T) | |

(LUT RAM counts 4 LUTs per RAM32M/RAM64M. Xilinx boards are built with
Vivado, which reads the same Verilog; you need a pin file (.xdc) for your
board and, if its oscillator is 100 MHz, a clock wizard to run the core at
25-50 MHz.)

The two biggest savings in 1.1 came from putting the store-buffer lines and
all cache tags into `rigel_lutram` instead of flip-flops (the 1-core build
went from 73,230 to 54,449 LUTs, and from 22,579 to 15,644 flip-flops).

## Build a bitstream and program a ULX3S

The ULX3S board (Lattice ECP5, get the **85F** version) works with a fully
open-source toolchain. After `fpga-synth`:

```
pip install yowasp-nextpnr-ecp5
yowasp-nextpnr-ecp5 --85k --package CABGA381 --freq 25 --json build/fpga/rigel_fpga.json --lpf fpga/ulx3s.lpf --textcfg build/fpga/rigel.config
yowasp-ecppack build/fpga/rigel.config build/fpga/rigel.bit
openFPGALoader -b ulx3s build/fpga/rigel.bit
```

Then open the board's USB serial port at 115200 baud (for example with
PuTTY) and press the reset button to see the threads say hello.

## Status and limits

* Verified in simulation end to end (board top level, memory, UART).
  Place-and-route, timing and real hardware are **not tested yet**.
* If nextpnr reports that 25 MHz cannot be met, run the core slower: add an
  ECP5 PLL (`EHXPLLL`) in front of `clk`, or lower `--freq` and divide the
  clock.
* `fpga/ulx3s.lpf` follows the ULX3S reference pinout; check it against the
  constraint file for your board revision.
* Other boards (Xilinx Artix-7, Intel Cyclone, Gowin) need their own pin
  file and a vendor toolchain; the RTL itself is vendor-neutral. Boards that
  should fit the 1-core build: ULX3S-85F (ECP5) and Arty A7-100T /
  Nexys A7-100T (Artix-7). For 2 cores use an Artix-7 200T board.
