#!/usr/bin/env python3
"""Random RV64IMA program generator for differential testing (RTL vs ISS).

Hart 0 initialises all registers with random values and runs a random mix of
ALU, M-extension, load/store, AMO, LR/SC, branch, loop, jump, CSR and fence
instructions over a 4 KiB data buffer. It finally writes every register and
the whole buffer to the SIGNATURE port and exits with code 0. All other harts
park in WFI.
"""
import random

R_OPS = ["add", "sub", "sll", "slt", "sltu", "xor", "srl", "sra", "or", "and",
         "addw", "subw", "sllw", "srlw", "sraw"]
I_OPS = ["addi", "slti", "sltiu", "xori", "ori", "andi", "addiw"]
SH_OPS = [("slli", 63), ("srli", 63), ("srai", 63), ("slliw", 31), ("srliw", 31), ("sraiw", 31)]
M_OPS = ["mul", "mulh", "mulhsu", "mulhu", "div", "divu", "rem", "remu",
         "mulw", "divw", "divuw", "remw", "remuw"]
LOADS = [("lb", 1), ("lh", 2), ("lw", 4), ("ld", 8), ("lbu", 1), ("lhu", 2), ("lwu", 4)]
STORES = [("sb", 1), ("sh", 2), ("sw", 4), ("sd", 8)]
AMOS = ["amoadd", "amoswap", "amoxor", "amoand", "amoor", "amomin", "amomax", "amominu", "amomaxu"]
BRANCHES = ["beq", "bne", "blt", "bge", "bltu", "bgeu"]
BASE = "x27"                       # data buffer pointer, never overwritten
POOL = [f"x{i}" for i in range(1, 32) if i != 27]
SPECIAL = [0, 1, 2, 3, 0xFFFFFFFFFFFFFFFF, 0x8000000000000000, 0x7FFFFFFFFFFFFFFF,
           0xFFFFFFFF, 0x80000000, 0x7FFFFFFF, 0xFFFFFFFF80000000, 0x100000000, 0x5555555555555555]


class Gen:
    def __init__(self, seed, n):
        self.r = random.Random(seed)
        self.n = n
        self.lines = []
        self.recent = []
        self.label = 0

    def val(self):
        r = self.r.random()
        if r < 0.3:
            return self.r.choice(SPECIAL)
        if r < 0.5:
            return self.r.randrange(-2048, 2048) & ((1 << 64) - 1)
        return self.r.getrandbits(64)

    def src(self):
        if self.recent and self.r.random() < 0.5:
            return self.r.choice(self.recent[-4:])
        return self.r.choice(POOL + ["x0"])

    def dst(self):
        d = self.r.choice(POOL)
        self.recent.append(d)
        return d

    def dst_not(self, keep):
        d = self.r.choice([p for p in POOL if p != keep])
        self.recent.append(d)
        return d

    def emit(self, s):
        self.lines.append("    " + s)

    def one(self, depth=0):
        r = self.r.random()
        if r < 0.22:
            self.emit(f"{self.r.choice(R_OPS)} {self.dst()}, {self.src()}, {self.src()}")
        elif r < 0.34:
            self.emit(f"{self.r.choice(I_OPS)} {self.dst()}, {self.src()}, {self.r.randrange(-2048, 2048)}")
        elif r < 0.40:
            op, mx = self.r.choice(SH_OPS)
            self.emit(f"{op} {self.dst()}, {self.src()}, {self.r.randrange(0, mx + 1)}")
        elif r < 0.42:
            self.emit(f"lui {self.dst()}, {self.r.randrange(0, 1 << 20)}")
        elif r < 0.43:
            self.emit(f"auipc {self.dst()}, {self.r.randrange(0, 1 << 20)}")
        elif r < 0.54:
            self.emit(f"{self.r.choice(M_OPS)} {self.dst()}, {self.src()}, {self.src()}")
        elif r < 0.66:
            op, sz = self.r.choice(LOADS)
            self.emit(f"{op} {self.dst()}, {self.r.randrange(0, 2048 // sz) * sz}({BASE})")
        elif r < 0.77:
            op, sz = self.r.choice(STORES)
            self.emit(f"{op} {self.src()}, {self.r.randrange(0, 2048 // sz) * sz}({BASE})")
        elif r < 0.81:
            sz = self.r.choice([4, 8])
            t = self.dst()
            self.emit(f"addi {t}, {BASE}, {self.r.randrange(0, 2048 // sz) * sz}")
            self.emit(f"{self.r.choice(AMOS)}.{'w' if sz == 4 else 'd'} {self.dst()}, {self.src()}, ({t})")
        elif r < 0.83:
            sz = self.r.choice([4, 8])
            sfx = "w" if sz == 4 else "d"
            t = self.dst()
            self.emit(f"addi {t}, {BASE}, {self.r.randrange(0, 2048 // sz) * sz}")
            self.emit(f"lr.{sfx} {self.dst_not(t)}, ({t})")
            if self.r.random() < 0.5:
                self.emit(f"add {self.dst_not(t)}, {self.src()}, {self.src()}")
            if self.r.random() < 0.15:          # occasionally break the reservation
                self.emit(f"s{sfx} {self.src()}, 0({t})")
            self.emit(f"sc.{sfx} {self.dst()}, {self.src()}, ({t})")
        elif r < 0.90 and depth == 0:
            lab = self.newlabel()
            self.emit(f"{self.r.choice(BRANCHES)} {self.src()}, {self.src()}, {lab}")
            for _ in range(self.r.randrange(1, 5)):
                self.one(depth + 1)
            self.lines.append(f"{lab}:")
        elif r < 0.93 and depth == 0:
            cnt = "x26"
            if cnt in self.recent:
                self.recent = [x for x in self.recent if x != cnt]
            lab = self.newlabel()
            self.emit(f"li {cnt}, {self.r.randrange(1, 6)}")
            self.lines.append(f"{lab}:")
            saved = POOL[:]
            POOL.remove(cnt)
            for _ in range(self.r.randrange(1, 6)):
                self.one(depth + 1)
            POOL[:] = saved
            self.emit(f"addi {cnt}, {cnt}, -1")
            self.emit(f"bnez {cnt}, {lab}")
        elif r < 0.95 and depth == 0:
            lab = self.newlabel()
            self.emit(f"jal {self.dst()}, {lab}")
            for _ in range(self.r.randrange(1, 3)):
                self.one(depth + 1)
            self.lines.append(f"{lab}:")
        elif r < 0.97:
            c = self.r.random()
            if c < 0.4:
                self.emit(f"csrrw {self.dst()}, mscratch, {self.src()}")
            elif c < 0.6:
                self.emit(f"csrrs {self.dst()}, mscratch, {self.src()}")
            elif c < 0.7:
                self.emit(f"csrrc {self.dst()}, mscratch, {self.src()}")
            elif c < 0.8:
                self.emit(f"csrrwi {self.dst()}, mscratch, {self.r.randrange(0, 32)}")
            else:
                self.emit(f"csrr {self.dst()}, {self.r.choice(['mhartid', 'misa', 'mimpid', 'mvendorid'])}")
        else:
            self.emit(self.r.choice(["fence", "fence rw, rw", "fence.i"]))

    def newlabel(self):
        self.label += 1
        return f".Lr{self.label}"

    def program(self):
        out = ["    .section .text.init, \"ax\"",
               "    .globl _start",
               "_start:",
               "    csrr t0, mhartid",
               "    bnez t0, park",
               "    la t0, trap",
               "    csrw mtvec, t0",
               f"    la {BASE}, buffer"]
        for reg in POOL:
            out.append(f"    li {reg}, {self.val():#x}")
        self.lines = []
        for _ in range(self.n):
            self.one()
        out += self.lines
        out += ["    # ---- signature: registers, then the buffer ----",
                "    lui t6, 0x10000"]
        for i in range(1, 32):
            if i not in (27, 31):
                out.append(f"    sd x{i}, 32(t6)")
        out += [f"    mv t5, {BASE}",
                "    li t4, 512",
                "1:  ld t3, 0(t5)",
                "    sd t3, 32(t6)",
                "    addi t5, t5, 8",
                "    addi t4, t4, -1",
                "    bnez t4, 1b",
                "    sd zero, 0(t6)",
                "park:",
                "    wfi",
                "    j park",
                "trap:",
                "    lui t6, 0x10000",
                "    li t5, 0xBAD",
                "    sd t5, 0(t6)",
                "    j park",
                "    .section .data",
                "    .align 6",
                "buffer:"]
        for _ in range(512):
            out.append(f"    .dword {self.val():#x}")
        return "\n".join(out) + "\n"


def generate(path, seed, n=400):
    with open(path, "w") as f:
        f.write(Gen(seed, n).program())


if __name__ == "__main__":
    import sys
    generate(sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 1,
             int(sys.argv[3]) if len(sys.argv) > 3 else 400)
