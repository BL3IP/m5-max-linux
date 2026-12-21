import sys, json
j = json.load(sys.stdin)["jobs"][0]; n = sys.argv[1]
for k in ("read", "write"):
    r = j[k]
    if r["io_bytes"] == 0:
        continue
    p = r["clat_ns"].get("percentile", {})
    print(f'{n}\t{k}\t{r["bw"]/1024:.0f} MiB/s\t{r["iops"]:.0f} IOPS\tmean {r["clat_ns"]["mean"]/1000:.1f} us'
          f'\tp99 {p.get("99.000000",0)/1000:.1f} us\tp99.99 {p.get("99.990000",0)/1000:.1f} us')
s = j.get("sync", {})
if s.get("total_ios"):
    print(f'{n}\tfsync\tmean {s["lat_ns"]["mean"]/1000:.1f} us\tp99 {s["lat_ns"].get("percentile",{}).get("99.000000",0)/1000:.1f} us')
