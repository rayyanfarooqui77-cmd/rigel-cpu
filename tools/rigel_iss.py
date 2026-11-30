#!/usr/bin/env python3
"""Rigel-1 golden model: an instruction-set simulator for RV64IMA + Zicsr +
Zifencei (machine mode) with the same memory map, CSRs and trap behaviour as
the RTL. It is used to check the hardware instruction by instruction.

usage: rigel_iss.py <program.elf> [--cores N] [--harts H] [--trace FILE]
                    [--max-steps N] [--sig FILE]
By default only hart 0 runs (the others stay parked); --harts runs the first
H harts round-robin, one instruction each.
"""
import argparse
import sys
import os

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rigel_elf  # noqa: E402

M64 = (1 << 64) - 1
DRAM_BASE = 0x8000_0000
DRAM_SIZE = 16 << 20
CLINT = 0x0200_0000
SYS = 0x1000_0000
MISA = 0x8000_0000_0000_1101


def sx(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


def u64(v):
    return v & M64


def s64(v):
    return sx(v, 64)


class Trap(Exception):
    def __init__(self, cause, tval=0):
        super().__init__(cause)
        self.cause, self.tval = cause, tval


class Hart:
    def __init__(self, hid, pc):
        self.id = hid
        self.x = [0] * 32
        self.pc = pc
        self.mie = self.mpie = 0
        self.ie = 0                      # mie CSR (bits 3, 7, 11)
        self.mtvec = self.mscratch = self.mepc = self.mcause = self.mtval = 0
        self.mcycle = self.minstret = 0
        self.lr_valid, self.lr_line = False, 0
        self.sleeping = False


class Machine:
    def __init__(self, ncores=24, info=None):
        self.ncores = ncores
        self.nharts = 2 * ncores
        self.mem = bytearray(DRAM_SIZE)
        self.harts = [Hart(h, DRAM_BASE) for h in range(self.nharts)]
        self.msip = [0] * self.nharts
        self.mtimecmp = [M64] * self.nharts
        self.mtime = 0
        self.console = bytearray()
        self.exit_code = None
        self.sig = []
        self.resv = {}                   # hart -> reserved line (L3 view)
        self.info = info or {}

    # ------------------------------------------------------------ loading
    def load_elf(self, path):
        _entry, segs, syms = rigel_elf.load_elf(path)
        for addr, blob in segs:
            off = addr - DRAM_BASE
            self.mem[off:off + len(blob)] = blob
        return syms

    # ------------------------------------------------------------ memory
    @staticmethod
    def is_dram(a):
        return DRAM_BASE <= a < DRAM_BASE + DRAM_SIZE

    @staticmethod
    def is_io(a):
        return (a >> 16) == (CLINT >> 16) or (a >> 12) == (SYS >> 12)

    def io_read64(self, a):
        a &= ~7
        if (a >> 16) == (CLINT >> 16):
            off = a & 0xFFFF
            if off < 0x4000:
                h = (off >> 3) * 2
                lo = self.msip[h] if h < self.nharts else 0
                hi = self.msip[h + 1] if h + 1 < self.nharts else 0
                return lo | (hi << 32)
            if 0x4000 <= off < 0xBFF8:
                h = (off >> 3) - 0x800
                return self.mtimecmp[h] if h < self.nharts else 0
            if off == 0xBFF8:
                return self.mtime
            return 0
        off = a & 0xFFF
        table = {0x10: self.nharts, 0x18: self.ncores,
                 0x28: self.info.get("l1i", 4096), 0x30: self.info.get("l1d", 4096),
                 0x38: self.info.get("l2", 16384), 0x40: self.info.get("l3", 131072),
                 0x48: self.info.get("slices", 4), 0x50: 7000, 0x58: self.mtime}
        return table.get(off, 0)

    def io_write(self, a, data, mask):
        da = a & ~7
        if (da >> 16) == (CLINT >> 16):
            off = da & 0xFFFF
            if off < 0x4000:
                h = (off >> 3) * 2
                if mask & 0x01 and h < self.nharts:
                    self.msip[h] = data & 1
                if mask & 0x10 and h + 1 < self.nharts:
                    self.msip[h + 1] = (data >> 32) & 1
            elif 0x4000 <= off < 0xBFF8:
                h = (off >> 3) - 0x800
                if h < self.nharts:
                    self.mtimecmp[h] = merge(self.mtimecmp[h], data, mask)
            elif off == 0xBFF8:
                self.mtime = merge(self.mtime, data, mask)
            return
        off = da & 0xFFF
        val = merge(0, data, mask)
        if off == 0x00:
            if self.exit_code is None:
                self.exit_code = val
        elif off == 0x08 and mask & 1:
            self.console.append(data & 0xFF)
        elif off == 0x20:
            self.sig.append(val)

    def load(self, a, size, kind=5):
        if a & (size - 1):
            raise Trap(4, a)
        if self.is_dram(a):
            o = a - DRAM_BASE
            return int.from_bytes(self.mem[o:o + size], "little")
        if self.is_io(a):
            dw = self.io_read64(a)
            sh = (a & 7) * 8
            return (dw >> sh) & ((1 << (8 * size)) - 1)
        raise Trap(kind, a)

    def store(self, hart, a, size, val):
        if a & (size - 1):
            raise Trap(6, a)
        if self.is_dram(a):
            o = a - DRAM_BASE
            self.mem[o:o + size] = (val & ((1 << (8 * size)) - 1)).to_bytes(size, "little")
            self.clear_resv(a >> 6)
            return
        if self.is_io(a):
            off = a & 7
            self.io_write(a, (val << (8 * off)) & M64, ((1 << size) - 1) << off)
            return
        raise Trap(7, a)

    def clear_resv(self, line):
        for h in [h for h, ln in self.resv.items() if ln == line]:
            del self.resv[h]

    # ------------------------------------------------------------ CSRs
    def csr_read(self, h, a):
        if a == 0x300: return (3 << 11) | (h.mpie << 7) | (h.mie << 3)
        if a == 0x301: return MISA
        if a == 0x304: return h.ie
        if a == 0x305: return h.mtvec
        if a == 0x340: return h.mscratch
        if a == 0x341: return h.mepc
        if a == 0x342: return h.mcause
        if a == 0x343: return h.mtval
        if a == 0x344: return self.mip(h)
        if a in (0xB00, 0xC00): return h.mcycle
        if a in (0xB02, 0xC02): return h.minstret
        if a == 0xC01: return self.mtime
        if a in (0xF11, 0xF12, 0xF15): return 0
        if a == 0xF13: return 1
        if a == 0xF14: return h.id
        return None

    def csr_write(self, h, a, v):
        if a == 0x300: h.mie, h.mpie = (v >> 3) & 1, (v >> 7) & 1
        elif a == 0x304: h.ie = v & 0x888
        elif a == 0x305: h.mtvec = v & ~3 & M64
        elif a == 0x340: h.mscratch = v
        elif a == 0x341: h.mepc = v & ~3 & M64
        elif a == 0x342: h.mcause = v
        elif a == 0x343: h.mtval = v
        elif a == 0xB00: h.mcycle = v
        elif a == 0xB02: h.minstret = v

    def mip(self, h):
        mtip = 1 if self.mtime >= self.mtimecmp[h.id] else 0
        return (self.msip[h.id] << 3) | (mtip << 7)

    # ------------------------------------------------------------ execute
    def step(self, h):
        """Execute one instruction on hart h. Returns a retire record
        (pc, instr, rd, value) or None when the hart trapped or sleeps."""
        pend = self.mip(h) & h.ie
        if h.sleeping:
            if not pend:
                return None
            h.sleeping = False
        pc = h.pc
        try:
            if h.mie and pend:
                code = 3 if pend & 0x8 else 7
                raise Trap((1 << 63) | code, 0)
            if not self.is_dram(pc):
                raise Trap(1, pc)
            o = pc - DRAM_BASE
            ins = int.from_bytes(self.mem[o:o + 4], "little")
            rd, val = self.execute(h, pc, ins)
        except Trap as t:
            h.mepc = pc
            h.mcause = t.cause
            h.mtval = t.tval
            h.mpie, h.mie = h.mie, 0
            h.pc = h.mtvec
            h.mcycle = u64(h.mcycle + 1)
            return None
        if rd:
            h.x[rd] = u64(val)
        h.minstret = u64(h.minstret + 1)
        h.mcycle = u64(h.mcycle + 1)
        return (pc, ins, rd, u64(val) if rd else 0)

    def execute(self, h, pc, ins):
        x = h.x
        op = ins & 0x7F
        rd = (ins >> 7) & 31
        f3 = (ins >> 12) & 7
        rs1 = (ins >> 15) & 31
        rs2 = (ins >> 20) & 31
        f7 = ins >> 25
        a, b = x[rs1], x[rs2]
        imm_i = sx(ins >> 20, 12)
        npc = pc + 4
        res = 0
        ill = Trap(2, ins)

        if op == 0x37:                                       # LUI
            res = sx(ins & 0xFFFFF000, 32)
        elif op == 0x17:                                     # AUIPC
            res = pc + sx(ins & 0xFFFFF000, 32)
        elif op == 0x6F:                                     # JAL
            imm = sx(((ins >> 31) << 20) | (((ins >> 12) & 0xFF) << 12) |
                     (((ins >> 20) & 1) << 11) | (((ins >> 21) & 0x3FF) << 1), 21)
            tgt = u64(pc + imm)
            if tgt & 2:
                raise Trap(0, tgt)
            res, npc = pc + 4, tgt
        elif op == 0x67:                                     # JALR
            if f3 != 0:
                raise ill
            tgt = u64(a + imm_i) & ~1
            if tgt & 2:
                raise Trap(0, tgt)
            res, npc = pc + 4, tgt
        elif op == 0x63:                                     # BRANCH
            imm = sx(((ins >> 31) << 12) | (((ins >> 7) & 1) << 11) |
                     (((ins >> 25) & 0x3F) << 5) | (((ins >> 8) & 0xF) << 1), 13)
            if f3 == 0: t = a == b
            elif f3 == 1: t = a != b
            elif f3 == 4: t = s64(a) < s64(b)
            elif f3 == 5: t = s64(a) >= s64(b)
            elif f3 == 6: t = a < b
            elif f3 == 7: t = a >= b
            else: raise ill
            if t:
                tgt = u64(pc + imm)
                if tgt & 2:
                    raise Trap(0, tgt)
                npc = tgt
            rd = 0
        elif op == 0x03:                                     # LOAD
            if f3 == 7:
                raise ill
            ea = u64(a + imm_i)
            size = 1 << (f3 & 3)
            v = self.load(ea, size)
            res = v if f3 & 4 else sx(v, 8 * size)
        elif op == 0x23:                                     # STORE
            if f3 & 4:
                raise ill
            imm = sx(((ins >> 25) << 5) | ((ins >> 7) & 31), 12)
            self.store(h, u64(a + imm), 1 << f3, b)
            rd = 0
        elif op == 0x13:                                     # OP-IMM
            sh = (ins >> 20) & 63
            if f3 == 0: res = a + imm_i
            elif f3 == 2: res = 1 if s64(a) < imm_i else 0
            elif f3 == 3: res = 1 if a < u64(imm_i) else 0
            elif f3 == 4: res = a ^ u64(imm_i)
            elif f3 == 6: res = a | u64(imm_i)
            elif f3 == 7: res = a & u64(imm_i)
            elif f3 == 1:
                if ins >> 26: raise ill
                res = a << sh
            else:
                if (ins >> 26) == 0: res = a >> sh
                elif (ins >> 26) == 0x10: res = s64(a) >> sh
                else: raise ill
        elif op == 0x1B:                                     # OP-IMM-32
            sh = (ins >> 20) & 31
            if f3 == 0: res = sx(a + imm_i, 32)
            elif f3 == 1:
                if f7: raise ill
                res = sx(a << sh, 32)
            elif f3 == 5:
                if f7 == 0: res = sx((a & 0xFFFFFFFF) >> sh, 32)
                elif f7 == 0x20: res = sx(sx(a, 32) >> sh, 32)
                else: raise ill
            else:
                raise ill
        elif op == 0x33:                                     # OP
            if f7 == 1:
                res = self.muldiv(f3, a, b, False)
            elif f7 == 0:
                res = [a + b, a << (b & 63), 1 if s64(a) < s64(b) else 0, 1 if a < b else 0,
                       a ^ b, a >> (b & 63), a | b, a & b][f3]
            elif f7 == 0x20 and f3 == 0:
                res = a - b
            elif f7 == 0x20 and f3 == 5:
                res = s64(a) >> (b & 63)
            else:
                raise ill
        elif op == 0x3B:                                     # OP-32
            if f7 == 1:
                if f3 in (1, 2, 3):
                    raise ill
                res = self.muldiv(f3, a, b, True)
            elif f7 == 0 and f3 == 0: res = sx(a + b, 32)
            elif f7 == 0 and f3 == 1: res = sx(a << (b & 31), 32)
            elif f7 == 0 and f3 == 5: res = sx((a & 0xFFFFFFFF) >> (b & 31), 32)
            elif f7 == 0x20 and f3 == 0: res = sx(a - b, 32)
            elif f7 == 0x20 and f3 == 5: res = sx(sx(a, 32) >> (b & 31), 32)
            else: raise ill
        elif op == 0x0F:                                     # FENCE / FENCE.I
            if f3 not in (0, 1):
                raise ill
            rd = 0
        elif op == 0x73:                                     # SYSTEM
            if f3 == 0:
                if ins == 0x00000073: raise Trap(11, 0)
                if ins == 0x00100073: raise Trap(3, pc)
                if ins == 0x30200073:
                    npc = h.mepc
                    h.mie, h.mpie = h.mpie, 1
                    rd = 0
                elif ins == 0x10500073:
                    if not (self.mip(h) & h.ie):
                        h.sleeping = True
                    rd = 0
                else:
                    raise ill
            elif f3 == 4:
                raise ill
            else:
                csr = ins >> 20
                old = self.csr_read(h, csr)
                src = rs1 if f3 & 4 else a
                op2 = f3 & 3
                wr = op2 == 1 or rs1 != 0
                if old is None or (wr and (csr >> 10) == 3):
                    raise ill
                if wr:
                    nv = src if op2 == 1 else (old | src) if op2 == 2 else (old & ~src)
                    self.csr_write(h, csr, u64(nv))
                res = old
        elif op == 0x2F:                                     # AMO
            f5 = ins >> 27
            if f3 not in (2, 3) or f5 not in (0, 1, 2, 3, 4, 8, 12, 16, 20, 24, 28):
                raise ill
            if f5 == 2 and rs2 != 0:
                raise ill
            size = 4 if f3 == 2 else 8
            ea = a
            if ea & (size - 1):
                raise Trap(6, ea)
            if not self.is_dram(ea):
                raise Trap(7, ea)
            o = ea - DRAM_BASE
            old = int.from_bytes(self.mem[o:o + size], "little")
            olds = sx(old, 8 * size)
            line = ea >> 6
            if f5 == 2:                                      # LR
                res = olds
                self.resv[h.id] = line
                h.lr_valid, h.lr_line = True, line
            elif f5 == 3:                                    # SC
                ok = h.lr_valid and h.lr_line == line and self.resv.get(h.id) == line
                h.lr_valid = False
                if ok:
                    self.mem[o:o + size] = (b & ((1 << (8 * size)) - 1)).to_bytes(size, "little")
                    self.clear_resv(line)
                self.resv.pop(h.id, None)
                res = 0 if ok else 1
            else:
                bs = sx(b, 8 * size)
                bu = b & ((1 << (8 * size)) - 1)
                if f5 == 1: nv = bs
                elif f5 == 0: nv = olds + bs
                elif f5 == 4: nv = olds ^ bs
                elif f5 == 12: nv = olds & bs
                elif f5 == 8: nv = olds | bs
                elif f5 == 16: nv = min(olds, bs)
                elif f5 == 20: nv = max(olds, bs)
                elif f5 == 24: nv = old if old < bu else bu
                else: nv = old if old > bu else bu
                self.mem[o:o + size] = (nv & ((1 << (8 * size)) - 1)).to_bytes(size, "little")
                self.clear_resv(line)
                res = olds
        else:
            raise ill

        h.pc = u64(npc)
        return rd, res

    @staticmethod
    def muldiv(f3, a, b, w):
        if w:
            a32s, b32s = sx(a, 32), sx(b, 32)
            a32u, b32u = a & 0xFFFFFFFF, b & 0xFFFFFFFF
            if f3 == 0: return sx(a32s * b32s, 32)
            if f3 == 4:
                if b32s == 0: return M64
                if a32s == -(1 << 31) and b32s == -1: return sx(a32s, 32)
                q = abs(a32s) // abs(b32s)
                return sx(-q if (a32s < 0) != (b32s < 0) else q, 32)
            if f3 == 5:
                return M64 if b32u == 0 else sx(a32u // b32u, 32)
            if f3 == 6:
                if b32s == 0: return sx(a32s, 32)
                if a32s == -(1 << 31) and b32s == -1: return 0
                r = abs(a32s) % abs(b32s)
                return sx(-r if a32s < 0 else r, 32)
            return sx(a32u, 32) if b32u == 0 else sx(a32u % b32u, 32)
        sa, sb = s64(a), s64(b)
        if f3 == 0: return a * b
        if f3 == 1: return (sa * sb) >> 64
        if f3 == 2: return (sa * b) >> 64
        if f3 == 3: return (a * b) >> 64
        if f3 == 4:
            if b == 0: return M64
            if sa == -(1 << 63) and sb == -1: return a
            q = abs(sa) // abs(sb)
            return -q if (sa < 0) != (sb < 0) else q
        if f3 == 5:
            return M64 if b == 0 else a // b
        if f3 == 6:
            if b == 0: return a
            if sa == -(1 << 63) and sb == -1: return 0
            r = abs(sa) % abs(sb)
            return -r if sa < 0 else r
        return a if b == 0 else a % b


def merge(old, new, mask):
    for i in range(8):
        if mask >> i & 1:
            old = (old & ~(0xFF << (8 * i))) | (new & (0xFF << (8 * i)))
    return old & M64


def run(elf, cores=24, harts=1, max_steps=5_000_000, trace=None, info=None):
    m = Machine(cores, info)
    m.load_elf(elf)
    active = m.harts[:harts]
    out = open(trace, "w") if trace else None
    steps = 0
    while m.exit_code is None and steps < max_steps:
        progressed = False
        for h in active:
            r = m.step(h)
            m.mtime = u64(m.mtime + 1) if h is active[0] else m.mtime
            if r is not None:
                progressed = True
                if out:
                    pc, ins, rd, val = r
                    out.write(f"R {h.id} {pc:016x} {ins:08x} {rd} {val:016x}\n")
            steps += 1
            if m.exit_code is not None:
                break
        if not progressed and all(h.sleeping for h in active):
            m.mtime = min([m.mtimecmp[h.id] for h in active] + [m.mtime + 1000])
    if out:
        out.close()
    return m, steps


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("elf")
    ap.add_argument("--cores", type=int, default=24)
    ap.add_argument("--harts", type=int, default=1)
    ap.add_argument("--max-steps", type=int, default=5_000_000)
    ap.add_argument("--trace")
    ap.add_argument("--sig")
    a = ap.parse_args()
    m, steps = run(a.elf, a.cores, a.harts, a.max_steps, a.trace)
    sys.stdout.write(m.console.decode(errors="replace"))
    if a.sig:
        with open(a.sig, "w") as f:
            for v in m.sig:
                f.write(f"{v:016x}\n")
    print(f"[iss] {steps} steps, exit code {m.exit_code}")
    sys.exit(0 if m.exit_code == 0 else 1)


if __name__ == "__main__":
    main()
