# Rigel-1 microarchitecture

This document explains how the Gen 1 RTL in `rtl/` works. For the target
product numbers (clock, cache sizes, package) see [SPEC.md](SPEC.md).

![Block diagram](rigel1_block_diagram.svg)

## 1. Chip organisation

| Block | File | Count | Role |
|---|---|---|---|
| Core | `rigel_core.v` | 24 | 2 hardware threads, 5-stage pipeline, L1I, L1D, 2 store buffers, MDU |
| L2 | `rigel_l2.v` | 24 | private, unified, write-through |
| NoC | `rigel_noc.v` | 1 | crossbar: 24 L2s to the L3 slices and the IO block, invalidation broadcast |
| L3 slice | `rigel_l3_slice.v` | 4 (sim) / 8 (product) | shared, write-back, coherence point, atomics |
| Memory arbiter | `rigel_mem_arb.v` | 1 | L3 slices to the external memory port |
| IO | `rigel_io.v` | 1 | CLINT (timer + software interrupts), console, exit, chip info |
| RAM | `rigel_ram.v` | many | the storage primitive behind every cache array |

Every core is a `rigel_tile` (core + its L2). `rigel_soc` instantiates the
tiles, the NoC, the L3 slices, the memory arbiter and the IO block. Every
size is a parameter, so the same RTL builds the small simulation chip and
the full product configuration.

### Memory map

| Address | Size | What |
|---|---|---|
| `0x0200_0000` | 64 KiB | CLINT: `msip[h]` at +4h, `mtimecmp[h]` at +0x4000+8h, `mtime` at +0xBFF8 |
| `0x1000_0000` | 4 KiB | SYSCTRL: EXIT +0x00, CONSOLE +0x08, NUM_HARTS +0x10, NUM_CORES +0x18, SIGNATURE +0x20, cache sizes +0x28..+0x48, turbo MHz +0x50 |
| `0x8000_0000` | DRAM_SIZE | DRAM (cacheable). All harts reset to `0x8000_0000` |

Anything else raises an access fault.

## 2. The core: 2 threads, one pipeline

```
          +-----+    +-----+    +-----+    +-----+    +-----+
 thread ->|  F  | -> |  D  | -> |  X  | -> |  M  | -> |  W  |
 select   +-----+    +-----+    +-----+    +-----+    +-----+
          I-cache    decode     ALU,       D-cache,    register
          (sync      register   branches,  store buf,  write
           SRAM)     read       CSRs, AGU  atomics, IO
```

* **Fine-grained multithreading.** Each cycle the fetch stage picks one of
  the two threads (round robin among the threads that are runnable). Each
  thread has its own PC, 32 registers and CSRs; the pipeline, caches and
  multiply/divide unit are shared. To software each thread is a normal RISC-V
  hart with its own `mhartid` (core * 2 + thread).
* **The pipeline never stalls.** If an instruction cannot continue (a cache
  miss, a full store buffer, a load that needs a result one cycle too
  early...), that instruction and the younger instructions *of the same
  thread* are squashed and the thread's PC is rewound ("replay"). If it has
  to wait for something, the thread goes to sleep. The other thread keeps
  using the pipeline, which is how latency is hidden.
* **Sleep + late writeback.** Cache-miss loads, atomics, IO reads and
  multiply/divide put the thread to sleep and write the result through a
  separate register-file port when it arrives. The thread then resumes at the
  next instruction. Because a sleeping thread has nothing in the pipeline,
  this needs no extra hazard logic.
* **Wait reasons** (`dbg_wait`): I-cache miss, memory response, store buffer
  full, store buffer drain (FENCE, atomics, IO), MDU busy, WFI.
* **Forwarding** from M and W into X; a load followed immediately by a user
  of its result replays the user once (load-use).
* **Branches.** JAL and backward branches are predicted taken in D
  (backward-taken / forward-not-taken). All branches and jumps are resolved
  in X; a misprediction squashes only the thread that branched.
* **Traps** are taken precisely in X: interrupts first, then instruction
  access fault, illegal instruction, ECALL/EBREAK, misaligned jump targets,
  misaligned or out-of-range loads/stores/AMOs. Machine mode only; `mtvec`
  direct mode; MRET; WFI.
* **CSRs:** mstatus (MIE/MPIE, MPP fixed to M), misa (RV64IMA), mie, mip,
  mtvec, mscratch, mepc, mcause, mtval, mcycle/minstret (+ cycle/time/instret),
  mvendorid, marchid, mimpid = 1 (generation 1), mhartid, mconfigptr.

### Multiply / divide unit

One shared unit per core (`rigel_mdu.v`): 3-cycle multiplier (all MUL*
variants), radix-2 restoring divider (32 or 64 iterations) with the RISC-V
rules for division by zero and overflow. A thread that finds the unit busy
sleeps until it is free.

## 3. Caches and coherence

| Level | Sim config | Product config | Policy |
|---|---|---|---|
| L1I (per core) | 4 KiB, 2-way | 64 KiB, 4-way | read-only, flushed by FENCE.I |
| L1D (per core) | 4 KiB, 2-way | 64 KiB, 4-way | write-through, write-update on store ack |
| L2 (per core) | 16 KiB, 4-way | 2 MiB, 8-way | write-through, unified |
| L3 (shared) | 4 x 32 KiB | 8 x 96 MiB, 12-way | write-back, write-allocate, coherence point |

All lines are 64 bytes. Replacement uses one round-robin pointer per cache
(any way count works, which the 12-way L3 needs). After reset every cache
clears itself with a sweep of one set per cycle (131,072 cycles for a
96 MiB product L3 slice); cores start fetching once their L1s are ready,
and the L2/L3 accept requests once their sweep is done.

### Storage (Rigel-1.1)

All arrays are built from two primitives:

* `rigel_ram.v`: one write port with byte enables and one **synchronous**
  read port. FPGA tools turn it into block RAM; ASIC flows into an SRAM macro.
* `rigel_lutram.v`: one write port with byte enables and several
  **same-cycle** read ports. FPGA tools build it from distributed LUT RAM (one
  copy per read port); ASIC flows use a register-file macro.

| Block | Data | Tags | Valid bits |
|---|---|---|---|
| L1I | per way, 16 `rigel_ram` banks of one 32-bit word | per way, `rigel_lutram` (lookup + fill ports) | flip-flops |
| L1D | per way, 8 `rigel_ram` banks of one 64-bit dword, byte enables | per way, `rigel_lutram` (lookup, fill, store-ack and one port per invalidation) | flip-flops |
| L2 | per way, one 512-bit `rigel_ram` line, 64 byte enables | per way, `rigel_lutram` (lookup, response and invalidation ports) | flip-flops |
| L3 slice | per way, one 512-bit `rigel_ram` line | per way, `rigel_ram` of {valid, dirty, tag} | (in the tag RAM) |
| Store buffer | `rigel_lutram`, 4 line entries, byte enables (merge = masked write) | line address and byte mask in flip-flops | |

Banking keeps every fill and every store-ack update a single-cycle write,
so the pipeline timing is the same as in Rigel-1. Valid bits stay in
flip-flops because several events clear them in the same cycle (sweep,
invalidations, poisoned acks).

### Store path

1. A store retires into its thread's **write-combining store buffer**
   (`rigel_sb.v`, 4 entries of one 64-byte line each, with a byte mask) in
   the M stage. A store to the same line as the youngest entry is merged
   into it, so a run of sequential stores (memset, string building, a
   function prologue saving registers) leaves the core as one line write.
2. The buffer drains in order through the L2 to the L3 slice that owns the
   line. The L3 commits the store: from that moment it is globally visible.
3. The L3 sends an **ack** back to the writer (its L2 and L1D update their
   copy) and broadcasts an **invalidation** to every other core.
4. Loads of the storing thread check its store buffer first (forwarding when
   the youngest overlapping entry covers the load).

### Why this is coherent

* All writes are serialised at the L3, which owns the line.
* Invalidations go to all cores in the same cycle, so a store becomes
  visible to every other hart at once (multi-copy atomic, as RVWMO needs).
* A private cache that has a fill or store ack in flight for a line and sees
  an invalidation for that line marks the request **poisoned**: the response
  is still returned to the thread, but it is not installed. Stale data
  therefore never enters a cache, whatever the relative latencies.
* Each L2 has one transaction in flight, so responses reach a core in order;
  a fill can never overwrite a newer store ack.
* FENCE waits for the thread's store buffer to drain; atomics and IO loads
  do too, so they are fully ordered.

### Atomics

AMO*, LR and SC run at the L3 slice ("far atomics"), next to the data. The
L3 keeps one reservation per hart; any write to the reserved line clears it.
The core also remembers the address of the hart's last LR, so an SC to any
other address fails locally, as the specification requires.

## 4. Interconnect

`rigel_noc.v` is a crossbar with one round-robin arbiter per target (each L3
slice, plus the IO block). Lines are interleaved across slices by line
address. Responses and invalidations are registered once. Each L3 slice
processes one request at a time; slices work in parallel, and a blocking
slice keeps ordering simple.

## 5. Known limits of Gen 1

These are deliberate simplifications that the next generation addresses:

* Scalar, in-order cores (IPC at most 1 per core; 2 threads hide latency).
* Write-through private caches: every store line travels to the L3, and
  each thread drains about one store-buffer line per L3 round trip.
  Scattered stores (one per line) are therefore slow. Gen 2 moves to
  write-back L1/L2 with a directory (MESI).
* Invalidations are broadcast to every core. That scales to the 8-slice
  product configuration, but Gen 2 adds a snoop filter / directory.
* No MMU, no S/U modes, no floating point, no compressed instructions, so
  Linux cannot boot yet (Gen 2 goal: RV64GC + Sv39).
* One request in flight per L2 and per L3 slice.
