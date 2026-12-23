# m5-flame

Records a profile when the Mac reacts slowly, so that the reason is still there when you look.

A timer asks to be woken 50 times a second and notes how late it is. If the slowest 1% of ten seconds are more than 1.5 ms late, `perf` samples all CPUs for 20 seconds. An idle M5 Max reaches 0.07 ms, one with more busy threads than CPUs about 3 ms. Watching costs 0.1% of one core.

Each folder in `/var/lib/m5-flame` has the stacks of the P and the M cores, and a summary: how late, load, memory traffic (what missed every cache), L1 misses and GPU use. The last 20 are kept, at most one every ten minutes.

```
sudo ./install.sh
sudo m5-flame now 10            # record 10 seconds without waiting for a reason
m5-flame show /var/lib/m5-flame/20261223-104040
```

On another computer, `m5-flame-fetch user@mac` fetches new recordings and draws them with `flamegraph.pl`. Run it from a timer (example in this folder).

The cache counters are those of the M5 Max. On other machines they are missing in the summary and the rest works.
