#!/usr/bin/env python3
"""Rigel-1 build / simulate / test driver.

  python tools/rigel.py build  <test>            compile sw/tests/<test>.{c,S}
  python tools/rigel.py sim    <test> [options]  run it on the RTL (Icarus Verilog)
  python tools/rigel.py iss    <test>            run it on the Python golden model
  python tools/rigel.py diff   <test> [options]  RTL vs golden model, trace by trace
  python tools/rigel.py random [count] [seed]   random differential testing
  python tools/rigel.py test   [--quick]         full regression

Options: --cores N  --slices N  --trace  --stats  --max-cycles N  --mem-lat N
"""
import argparse
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import rigel_elf  # noqa: E402

BUILD = os.path.join(ROOT, "build")
SW = os.path.join(ROOT, "sw")
RTL = os.path.join(ROOT, "rtl")

CFLAGS = ["-target", "riscv64-freestanding-none",
          "-mcpu=generic_rv64+m+a+zicsr+zifencei", "-mabi=lp64", "-mcmodel=medany",
          "-O2", "-ffreestanding", "-nostdlib", "-fno-builtin",
          "-Wall", "-Wno-unused-function"]


def find_tool(name, extra_dirs=()):
    p = shutil.which(name)
    if p:
        return p
    for d in extra_dirs:
        c = os.path.join(d, name + (".exe" if os.name == "nt" else ""))
        if os.path.exists(c):
            return c
    return None


IVERILOG = find_tool("iverilog", [r"C:\iverilog\bin"])
VVP = find_tool("vvp", [r"C:\iverilog\bin"])


def cc_cmd():
    gcc = shutil.which("riscv64-unknown-elf-gcc")
    if gcc:
        return [gcc, "-march=rv64ima_zicsr_zifencei", "-mabi=lp64", "-mcmodel=medany",
                "-O2", "-ffreestanding", "-nostdlib", "-fno-builtin", "-Wall"]
    return [sys.executable, "-m", "ziglang", "cc"] + CFLAGS


def build_sw(test, out_dir=None, linker="link.ld"):
    """Compile a test program; return (elf, hex) paths."""
    out_dir = out_dir or os.path.join(BUILD, "sw")
    os.makedirs(out_dir, exist_ok=True)
    src = None
    for ext in (".c", ".S"):
        cand = os.path.join(SW, "tests", test + ext)
        if os.path.exists(cand):
            src = cand
    if src is None and os.path.exists(test):
        src = test
    if src is None:
        raise SystemExit(f"no such test: {test}")
    name = os.path.splitext(os.path.basename(src))[0]
    elf = os.path.join(out_dir, name + ".elf")
    hexf = os.path.join(out_dir, name + ".hex")
    common = os.path.join(SW, "common")
    if src.endswith(".c"):
        srcs = [os.path.join(common, "crt0.S"), os.path.join(common, "rigel_lib.c"), src]
    else:
        srcs = [src]                                   # standalone assembly test
    deps = srcs + [os.path.join(common, f) for f in os.listdir(common)]
    if (os.path.exists(elf) and os.path.exists(hexf) and
            os.path.getmtime(hexf) >= os.path.getmtime(elf) >= max(os.path.getmtime(d) for d in deps)):
        return elf, hexf                               # up to date
    cmd = cc_cmd() + ["-I" + common, "-Wl,-T," + os.path.join(common, linker),
                      "-o", elf] + srcs
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout + r.stderr)
        raise SystemExit(f"compile failed: {test}")
    _entry, segs, _syms = rigel_elf.load_elf(elf)
    rigel_elf.write_hex(segs, hexf)
    return elf, hexf


def build_rtl(cores=24, slices=4, defines=()):
    """Compile the RTL for a configuration; cached until a source changes."""
    if not IVERILOG:
        raise SystemExit("iverilog not found (install Icarus Verilog)")
    os.makedirs(BUILD, exist_ok=True)
    tag = f"c{cores}_s{slices}" + "".join("_" + d.replace("=", "") for d in defines)
    vvp = os.path.join(BUILD, f"rigel_{tag}.vvp")
    srcs = [os.path.join(ROOT, "tb", "tb_rigel.v")] + sorted(
        os.path.join(RTL, f) for f in os.listdir(RTL) if f.endswith(".v"))
    deps = srcs + [os.path.join(RTL, f) for f in os.listdir(RTL) if f.endswith(".vh")]
    if os.path.exists(vvp) and os.path.getmtime(vvp) > max(os.path.getmtime(d) for d in deps):
        return vvp
    cmd = [IVERILOG, "-g2005", "-Wall", "-Wno-timescale", "-Wno-sensitivity-entire-array",
           "-I", RTL, f"-DNCORE={cores}", f"-DNSLICE={slices}"]
    cmd += [f"-D{d}" for d in defines]
    cmd += ["-o", vvp] + srcs
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or r.stderr.strip():
        sys.stderr.write(r.stdout + r.stderr)
        if r.returncode != 0:
            raise SystemExit("RTL compile failed")
    return vvp


def run_sim(hexf, cores=24, slices=4, trace=False, stats=False, max_cycles=5_000_000,
            mem_lat=40, extra=(), quiet=False, sig=None, timeout=None):
    vvp = build_rtl(cores, slices)
    cmd = [VVP, "-n", vvp, f"+hex={hexf}", f"+max_cycles={max_cycles}", f"+mem_lat={mem_lat}"]
    if trace:
        cmd.append("+trace")
    if stats:
        cmd.append("+stats")
    if sig:
        cmd.append(f"+sig={sig}")
    cmd += list(extra)
    t0 = time.time()
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    dt = time.time() - t0
    out = r.stdout
    if not quiet:
        sys.stdout.write(out)
        if r.stderr:
            sys.stderr.write(r.stderr)
        print(f"[simulated in {dt:.1f} s]")
    passed = "RESULT          : PASS" in out
    return passed, out, dt


def diff_one(elf, hexf, cores=1, slices=4, max_cycles=2_000_000, mem_lat=40, show=True):
    """Run hart 0 of a program on the RTL and on the golden model and compare
    every retired instruction plus the signature. Returns (ok, message)."""
    import rigel_iss
    base = os.path.splitext(hexf)[0]
    iss_trace = base + ".iss.trace"
    rtl_sig = base + ".rtl.sig"
    m, _steps = rigel_iss.run(elf, cores=cores, harts=1, trace=iss_trace)
    _passed, out, dt = run_sim(hexf, cores, slices, trace=True, quiet=True,
                               max_cycles=max_cycles, mem_lat=mem_lat, sig=rtl_sig)
    rtl = [ln for ln in out.splitlines() if ln.startswith("R 0 ")]
    with open(iss_trace) as f:
        iss = f.read().splitlines()
    for i, (r, s) in enumerate(zip(rtl, iss)):
        if r != s:
            ctx = "\n".join(f"      {x}" for x in iss[max(0, i - 4):i])
            return False, (f"trace mismatch at retired instruction #{i}\n{ctx}\n"
                           f"  RTL {r}\n  ISS {s}")
    # the RTL keeps running for a few cycles after the EXIT store (it parks
    # in WFI); the golden model stops at the EXIT store itself
    if len(rtl) < len(iss):
        return False, f"RTL retired only {len(rtl)} of {len(iss)} instructions"
    with open(rtl_sig) as f:
        rsig = [int(x, 16) for x in f.read().split()]
    if rsig != m.sig:
        bad = next(i for i in range(min(len(rsig), len(m.sig))) if rsig[i] != m.sig[i]) \
            if len(rsig) == len(m.sig) else -1
        return False, f"signature mismatch (first differing word {bad})"
    for ln in out.splitlines():
        if ln.startswith("ASSERT"):
            return False, ln
    if m.exit_code != 0:
        return False, f"program exited with code {m.exit_code:#x} (both models agree)"
    return True, f"{len(iss)} instructions match ({dt:.1f} s)"


def cmd_build(a):
    elf, hexf = build_sw(a.test)
    print(f"built {elf}\n      {hexf}")


def cmd_sim(a):
    _elf, hexf = build_sw(a.test)
    passed, _out, _dt = run_sim(hexf, a.cores, a.slices, a.trace, a.stats, a.max_cycles, a.mem_lat)
    sys.exit(0 if passed else 1)


def cmd_diff(a):
    elf, hexf = build_sw(a.test)
    ok, msg = diff_one(elf, hexf, a.cores, a.slices, a.max_cycles, a.mem_lat)
    print(("PASS " if ok else "FAIL ") + a.test + ": " + msg)
    sys.exit(0 if ok else 1)


def cmd_random(a):
    import gen_random
    out_dir = os.path.join(BUILD, "random")
    os.makedirs(out_dir, exist_ok=True)
    fails = 0
    for i in range(a.count):
        seed = a.seed + i
        src = os.path.join(out_dir, f"rand_{seed}.S")
        gen_random.generate(src, seed, a.length)
        elf, hexf = build_sw(src, out_dir)
        ok, msg = diff_one(elf, hexf, a.cores, a.slices, a.max_cycles, a.mem_lat)
        print(f"{'PASS' if ok else 'FAIL'} random seed {seed}: {msg}", flush=True)
        fails += 0 if ok else 1
        if not ok and a.stop:
            break
    print(f"{a.count - fails if not a.stop else i + 1 - fails} passed, {fails} failed")
    sys.exit(1 if fails else 0)


DIRECTED = ["isa", "traps", "hello", "atomics", "coherence", "interrupts",
            "primes", "matmul", "mandel", "bench"]


def cmd_test(a):
    tests = a.tests or DIRECTED
    results = []
    for t in tests:
        _elf, hexf = build_sw(t)
        passed, out, dt = run_sim(hexf, a.cores, a.slices, stats=False,
                                  max_cycles=a.max_cycles, mem_lat=a.mem_lat, quiet=True)
        if any(ln.startswith("ASSERT") for ln in out.splitlines()):
            passed = False
        cyc = next((ln.split(":")[1].strip() for ln in out.splitlines()
                    if ln.strip().startswith("cycles")), "?")
        ipc = next((ln.split(":")[1].strip() for ln in out.splitlines()
                    if ln.strip().startswith("chip IPC")), "?")
        status = "PASS" if passed else "FAIL"
        results.append((t, status))
        print(f"{status}  {t:<12} {a.cores:>2} cores  {cyc:>9} cycles  IPC {ipc:>6}  ({dt:.0f} s)", flush=True)
        if a.verbose or not passed:
            for ln in out.splitlines():
                if not ln.startswith(("R ", "[progress]")) and "$finish" not in ln:
                    print("    | " + ln)
    bad = [t for t, s in results if s != "PASS"]
    print(f"{len(results) - len(bad)}/{len(results)} passed" + (f"; failed: {' '.join(bad)}" if bad else ""))
    sys.exit(1 if bad else 0)


FPGA = os.path.join(ROOT, "fpga")


def fpga_program(test):
    out = os.path.join(BUILD, "fpga")
    return build_sw(test, out, "link_fpga.ld")


def cmd_fpga_sim(a):
    """Simulate the FPGA build (board top level + UART) running a program."""
    _elf, hexf = fpga_program(a.test)
    out = os.path.join(BUILD, "fpga")
    vvp = os.path.join(out, f"tb_fpga_{a.test}_c{a.cores}.vvp")
    srcs = [os.path.join(ROOT, "tb", "tb_fpga.v"), os.path.join(FPGA, "rigel_fpga_top.v"),
            os.path.join(FPGA, "rigel_uart_tx.v")] + sorted(
        os.path.join(RTL, f) for f in os.listdir(RTL) if f.endswith(".v"))
    hexarg = hexf.replace("\\", "/")
    cmd = [IVERILOG, "-g2005", "-Wall", "-Wno-timescale", "-Wno-sensitivity-entire-array",
           "-I", RTL, f'-DHEXFILE="{hexarg}"', f"-DFPGA_NCORE={a.cores}", "-o", vvp] + srcs
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0 or r.stderr.strip():
        sys.stderr.write(r.stdout + r.stderr)
        if r.returncode != 0:
            raise SystemExit("FPGA testbench compile failed")
    t0 = time.time()
    r = subprocess.run([VVP, "-n", vvp, f"+max_cycles={a.max_cycles}"], capture_output=True, text=True)
    sys.stdout.write("\n".join(ln for ln in r.stdout.splitlines() if "$finish" not in ln) + "\n")
    print(f"[simulated in {time.time() - t0:.1f} s]")
    sys.exit(0 if "RESULT          : PASS" in r.stdout else 1)


def cmd_fpga_synth(a):
    """Synthesize the FPGA build with Yosys for a Lattice ECP5 (default) or a
    Xilinx 7-series (--target xc7)."""
    _elf, hexf = fpga_program(a.test)
    out = os.path.join(BUILD, "fpga")
    rtl = " ".join("rtl/" + f for f in sorted(os.listdir(RTL)) if f.endswith(".v"))
    # the FPGA top loads build/fpga/program.hex into block RAM
    shutil.copyfile(hexf, os.path.join(out, "program.hex"))
    tgt = a.target
    script = os.path.join(out, f"synth_{tgt}.ys")
    with open(script, "w") as f:
        f.write(f"read_verilog -DSYNTHESIS -I rtl {rtl} fpga/rigel_uart_tx.v fpga/rigel_fpga_top.v\n")
        f.write(f"hierarchy -check -top rigel_fpga_top -chparam NCORE {a.cores}\n")
        if tgt == "ecp5":
            f.write("synth_ecp5 -top rigel_fpga_top -json build/fpga/rigel_fpga.json\n")
        else:
            f.write("synth_xilinx -family xc7 -top rigel_fpga_top -edif build/fpga/rigel_fpga_xc7.edif\n")
        f.write(f"tee -o build/fpga/synth_{tgt}_stat.txt stat\n")
    yosys = shutil.which("yowasp-yosys") or shutil.which("yosys")
    if not yosys:
        raise SystemExit("yosys not found (pip install yowasp-yosys)")
    t0 = time.time()
    # relative paths: the WebAssembly build of Yosys only sees the working directory
    r = subprocess.run([yosys, "-q", "-l", f"build/fpga/synth_{tgt}.log", f"build/fpga/synth_{tgt}.ys"],
                       cwd=ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout[-3000:] + r.stderr[-3000:])
        raise SystemExit("synthesis failed")
    print(f"[synthesized in {time.time() - t0:.0f} s]")
    keep = ("cells", "LUT4", "TRELLIS_FF", "DP16KD", "TRELLIS_DPR16X4", "MULT18X18D", "CCU2C", "PFUMX",
            "L6MUX21", "LUT1", "LUT2", "LUT3", "LUT5", "LUT6", "FDRE", "FDSE", "FDCE", "FDPE",
            "RAMB36E1", "RAMB18E1", "RAM32M", "RAM64M", "RAM32X1D", "RAM64X1D", "DSP48E1",
            "MUXF7", "MUXF8", "CARRY4")
    with open(os.path.join(out, f"synth_{tgt}_stat.txt")) as f:
        lines = f.read().splitlines()
    start = max(i for i, ln in enumerate(lines) if ln.startswith("=== rigel_fpga_top"))
    for ln in lines[start:]:
        if ln.startswith("===") or any(ln.strip().endswith(k) for k in keep):
            print(ln)


def cmd_iss(a):
    import rigel_iss
    elf, _hexf = build_sw(a.test)
    m, steps = rigel_iss.run(elf, cores=a.cores, harts=a.harts)
    sys.stdout.write(m.console.decode(errors="replace"))
    print(f"[iss] {steps} steps, exit code {m.exit_code}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    def common(p):
        p.add_argument("--cores", type=int, default=24)
        p.add_argument("--slices", type=int, default=4)
        p.add_argument("--trace", action="store_true")
        p.add_argument("--stats", action="store_true")
        p.add_argument("--max-cycles", type=int, default=5_000_000)
        p.add_argument("--mem-lat", type=int, default=40)

    p = sub.add_parser("build"); p.add_argument("test"); p.set_defaults(fn=cmd_build)
    p = sub.add_parser("sim"); p.add_argument("test"); common(p); p.set_defaults(fn=cmd_sim)
    p = sub.add_parser("diff"); p.add_argument("test"); common(p); p.set_defaults(fn=cmd_diff, cores=1)
    p = sub.add_parser("random"); common(p)
    p.add_argument("count", type=int, nargs="?", default=10)
    p.add_argument("seed", type=int, nargs="?", default=1)
    p.add_argument("--length", type=int, default=400)
    p.add_argument("--stop", action="store_true")
    p.set_defaults(fn=cmd_random, cores=1)
    p = sub.add_parser("test"); common(p)
    p.add_argument("tests", nargs="*")
    p.add_argument("-v", "--verbose", action="store_true")
    p.set_defaults(fn=cmd_test)
    p = sub.add_parser("fpga-sim"); p.add_argument("test"); common(p)
    p.set_defaults(fn=cmd_fpga_sim, cores=1, max_cycles=2_000_000)
    p = sub.add_parser("fpga-synth"); p.add_argument("test", nargs="?", default="hello"); common(p)
    p.add_argument("--target", choices=["ecp5", "xc7"], default="ecp5")
    p.set_defaults(fn=cmd_fpga_synth, cores=1)
    p = sub.add_parser("iss"); p.add_argument("test"); common(p)
    p.add_argument("--harts", type=int, default=1); p.set_defaults(fn=cmd_iss)
    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
