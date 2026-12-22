"""Summarise fanlog.sh CSVs: fanstat.py FILE.csv..."""
import sys, csv, statistics as st
for p in sys.argv[1:]:
    L = open(p).read().split("\n"); rows = list(csv.DictReader(l for l in L if l and not l.startswith("#")))
    R = [(float(r["t_s"]), float(r["soc_C"]), int(r["fan1_rpm"]), int(r["fan1_target"]), r["cooling_state"], float(r["sys_W"])) for r in rows if r["running"] == "1"]
    R = [r for r in R if r[0] > 20]; f = [r[2] for r in R]; T = [r[1] for r in R]; dur = R[-1][0] - R[0][0]
    # surge = the speed rises 1000 rpm or more from a local low, then falls 1000 rpm or more
    lo = hi = f[0]; up = True; surges = 0
    for v in f:
        if up:
            lo = min(lo, v)
            if v - lo >= 1000: up = False; hi = v
        else:
            hi = max(hi, v)
            if hi - v >= 1000: surges += 1; up = True; lo = v
    j = [abs(R[i + 4][2] - R[i][2]) for i in range(len(R) - 4)]
    q = lambda a, x: sorted(a)[int(x * (len(a) - 1))]
    print(L[0][2:]); print(f"  {dur:.0f} s | fan1 rpm mean {st.mean(f):.0f} median {st.median(f):.0f} p5 {q(f,.05)} p95 {q(f,.95)} stdev {st.pstdev(f):.0f} | surges >=1000 rpm: {surges} ({surges*60/dur:.1f}/min) | change per ~1 s: mean {st.mean(j):.0f} p95 {q(j,.95)} max {max(j)}")
    print(f"  SoC C mean {st.mean(T):.1f} p95 {q(T,.95):.1f} max {max(T):.1f} | system W mean {st.mean([r[5] for r in R]):.1f} | fan at/near min (<2600): {100*sum(v<2600 for v in f)/len(f):.0f}% | above 5000: {100*sum(v>5000 for v in f)/len(f):.0f}% | cooling states {sorted(set(r[4] for r in R))}")
