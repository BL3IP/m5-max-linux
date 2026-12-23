#!/usr/bin/python3
"""Check the CPU event numbers of an Apple M5 against loops with a known count.

Build first:  gcc -O2 -march=armv8.6-a -o pmubench pmubench.c -lpthread
Then, as root: ./pmubench.py [cpu ...]      (default: 0 and 12, one of each core type)

Prints every event with the count per loop that was expected and measured, and
exits with 1 if one is off by more than 5%.
"""
import os
import subprocess
import sys

# loop, iterations, event number, name, count per iteration
KNOWN = [
    ("call", 1000000, 0x88e, "INST_BRANCH_CALL", 64), ("call", 1000000, 0x88f, "INST_BRANCH_RET", 64),
    ("icall", 300000, 0x891, "INST_BRANCH_CALL_INDIR", 64), ("br", 300000, 0x893, "INST_BRANCH_INDIR", 64),
    ("jump", 1000000, 0x890, "INST_BRANCH_TAKEN", 65), ("cbz", 1000000, 0x894, "INST_BRANCH_COND", 65),
    ("add", 2000000, 0x897, "INST_INT_ALU", 65), ("load", 1000000, 0x895, "INST_INT_LD", 64),
    ("store", 1000000, 0x896, "INST_INT_ST", 64), ("load", 1000000, 0x89b, "INST_LDST", 64),
    ("simdld", 1000000, 0x898, "INST_SIMD_LD", 64), ("simdst", 1000000, 0x899, "INST_SIMD_ST", 64),
    ("simd", 2000000, 0x89a, "INST_SIMD_ALU", 64), ("simd", 2000000, 0x89f, "INST_SIMD_ALU_VEC", 64),
    ("dmb", 100000, 0x89c, "INST_BARRIER", 64), ("syscall", 30000, 0x8a4, "INST_MICROCODED", 64),
    ("misp", 200000, 0x8c5, "BRANCH_COND_MISPRED_NONSPEC", 33), ("ret", 200000, 0x8c8, "BRANCH_RET_INDIR_MISPRED_NONSPEC", 64),
    ("indcall", 100000, 0x8ca, "BRANCH_CALL_INDIR_MISPRED_NONSPEC", 56), ("indbr", 100000, 0x8c7, "BRANCH_BR_INDIR_MISPRED_NONSPEC", 56),
    ("x64", 1000000, 0x5b1, "LDST_X64_UOP", 64), ("fwd", 500000, 0x8af, "LD_SRC_STORE_NONSPEC", 64),
    ("excl", 100000, 0x5b3, "ATOMIC_OR_EXCLUSIVE_SUCC", 64), ("l2", 100000, 0x8bf, "L1D_CACHE_MISS_LD_NONSPEC", 64),
    ("mte", 200000, 0x4025, "MEM_ACCESS_CHECKED_RD", 64), ("x2k", 100000, 0x580, "LDST_MEM_ACCESS_CHECKED_X2K", 64),
    ("sme", 20000, 0x8a3, "INST_SME_ENGINE_ALU", 64), ("smeld", 50000, 0x8a1, "INST_SME_ENGINE_LD", 8),
    ("smeld", 50000, 0x8a2, "INST_SME_ENGINE_ST", 8), ("smefp", 20000, 0x8a0, "INST_SME_ENGINE_SCALARFP", 64),
    ("smexpg", 20000, 0x508, "LDST_SME_XPG_UOP", 16),
]
BENCH = os.path.join(os.path.dirname(os.path.abspath(__file__)), "pmubench")
PMU = "apple_t6050_pmu"


def count(cpu, loop, iterations, *events):
    names = ",".join(f"{PMU}/event={e:#x}/u" for e in events)
    cmd = ["taskset", "-c", str(cpu), "perf", "stat", "-x", "\t", "-e", names, "--", BENCH, loop, str(iterations)]
    out = subprocess.run(cmd, capture_output=True, text=True, check=True).stderr
    return [int(line.split("\t")[0]) for line in out.splitlines() if PMU in line]


def main():
    wrong = 0
    for cpu in map(int, sys.argv[1:] or ("0", "12")):
        for loop, n, event, name, expected in KNOWN:
            got = count(cpu, loop, n, event)[0] / n
            good = abs(got - expected) <= expected * 0.05
            wrong += not good
            print(f"cpu{cpu}\t{'PASS' if good else 'FAIL'}\t{event:#06x}\t{name}\t{loop}\t{expected}\t{got:.2f}")
        cycles, stall, spec = count(cpu, "nop", 2000000, 0x11, 0x3f, 0x3b)
        print(f"cpu{cpu}\tINFO\t-\tslots per cycle\tnop\t-\t{(stall + spec) / cycles:.2f}")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
