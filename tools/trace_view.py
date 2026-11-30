#!/usr/bin/env python3
"""Show part of a Rigel-1 retire trace for one hart.

usage: trace_view.py <trace.txt> <hart> [start_pc_hex] [count]
Prints `count` retired instructions of `hart`, starting at the first time
`start_pc` retires (default: from the beginning).
"""
import sys


def main():
    path, hart = sys.argv[1], int(sys.argv[2])
    start = int(sys.argv[3], 16) if len(sys.argv) > 3 else None
    count = int(sys.argv[4]) if len(sys.argv) > 4 else 60
    started = start is None
    shown = 0
    with open(path) as f:
        for line in f:
            p = line.split()
            if len(p) != 6 or p[0] != "R" or int(p[1]) != hart:
                continue
            pc = int(p[2], 16)
            if not started and pc == start:
                started = True
            if started:
                print(line.rstrip())
                shown += 1
                if shown >= count:
                    break


if __name__ == "__main__":
    main()
