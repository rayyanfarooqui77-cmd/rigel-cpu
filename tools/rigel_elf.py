"""Minimal ELF64 (little-endian RISC-V) reader for Rigel-1 tools.

load_elf(path) -> (entry, segments, symbols)
  segments: list of (paddr, bytes) for PT_LOAD segments (file contents only;
            the remainder of p_memsz is zero, like the zeroed DRAM)
  symbols:  dict name -> value
"""
import struct

DRAM_BASE = 0x8000_0000


def load_elf(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise ValueError(f"{path}: not a little-endian ELF64 file")
    (e_type, e_machine, _ver, e_entry, e_phoff, e_shoff, _flags, _ehsize,
     e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from(
        "<HHIQQQIHHHHHH", data, 16)
    if e_machine != 243:
        raise ValueError(f"{path}: not a RISC-V ELF (machine {e_machine})")

    segments = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, _p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, _align = \
            struct.unpack_from("<IIQQQQQQ", data, off)
        if p_type == 1 and p_filesz > 0:          # PT_LOAD
            segments.append((p_paddr or p_vaddr, data[p_offset:p_offset + p_filesz]))

    symbols = {}
    sections = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sections.append(struct.unpack_from("<IIQQQQIIQQ", data, off))
    for sh in sections:
        sh_name, sh_type, _fl, _addr, sh_offset, sh_size, sh_link, _info, _al, sh_entsize = sh
        if sh_type == 2:                          # SHT_SYMTAB
            strtab = sections[sh_link]
            str_off = strtab[4]
            for j in range(sh_size // sh_entsize):
                st_name, _st_info, _other, _shndx, st_value, _st_size = struct.unpack_from(
                    "<IBBHQQ", data, sh_offset + j * sh_entsize)
                if st_name:
                    end = data.index(b"\0", str_off + st_name)
                    symbols[data[str_off + st_name:end].decode()] = st_value
    return e_entry, segments, symbols


def write_hex(segments, path, base=DRAM_BASE):
    """Write a $readmemh image of 64-bit words (word 0 = address `base`)."""
    words = {}
    for addr, blob in segments:
        for i, b in enumerate(blob):
            a = addr + i - base
            if a < 0:
                raise ValueError(f"segment at {addr:#x} is below DRAM base")
            w = a >> 3
            words[w] = words.get(w, 0) | (b << (8 * (a & 7)))
    with open(path, "w") as f:
        prev = None
        for w in sorted(words):
            if prev is None or w != prev + 1:
                f.write(f"@{w:x}\n")
            f.write(f"{words[w]:016x}\n")
            prev = w
    return len(words)


if __name__ == "__main__":
    import sys
    if len(sys.argv) != 3:
        print("usage: rigel_elf.py <in.elf> <out.hex>")
        sys.exit(2)
    _entry, segs, _syms = load_elf(sys.argv[1])
    n = write_hex(segs, sys.argv[2])
    print(f"wrote {n} words to {sys.argv[2]}")
