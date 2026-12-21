#!/usr/bin/env python3
"""Merge deqp-runner slices: status totals, non-passing cases by group, kernel GPU lines.
usage: cts-summary.py RUNS_DIR [PREFIX]   (slices are RUNS_DIR/PREFIX-s*/results.csv)"""
import collections, csv, glob, re, sys
runs, prefix = sys.argv[1], (sys.argv[2] if len(sys.argv) > 2 else "full")
status, groups, fails, slices = collections.Counter(), collections.Counter(), [], 0
for f in sorted(glob.glob(f"{runs}/{prefix}-s*/results.csv")):
    slices += 1
    for row in csv.reader(open(f)):
        if len(row) < 2:
            continue
        name, st = row[0], row[1]
        status[st] += 1
        if st not in ("Pass", "Skip", "ExpectedFail"):
            fails.append((name, st))
            groups[(".".join(name.split(".")[1:3]), st)] += 1
print(f"slices={slices} total={sum(status.values())}")
for st, n in status.most_common():
    print(f"  {st}: {n}")
known = re.compile(r"cooperative_matrix.*reduce_sum_(row|col|rowcol|2x2)\.floate4m3_floate4m3")
print(f"non-passing={len(fails)} (mesa#2416 FP8 reduce_sum: {sum(1 for n, _ in fails if known.search(n))})")
for (g, st), n in groups.most_common():
    print(f"  {n:6d} {st:10s} {g}")
with open(f"{runs}/{prefix}-nonpass.txt", "w") as out:
    for n, st in sorted(fails):
        out.write(f"{n},{st}\n")
kl = collections.Counter()
for f in glob.glob(f"{runs}/{prefix}-s*/kernel.log"):
    for line in open(f, errors="replace"):
        if re.search(r"asahi|aurora_g17|drm|gpu|fault|timeout|hang|recover", line, re.I):
            kl[re.sub(r"^.*?\]: |\[\s*[0-9.]+\] ", "", line.strip())[:140]] += 1
print(f"kernel GPU/DRM lines: {sum(kl.values())}")
for l, n in kl.most_common(15):
    print(f"  {n:5d} {l}")
