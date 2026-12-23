#!/usr/bin/env python3
"""How long one thread needs to reach full speed when real work arrives.

    ./clock-ramp.py CPU [light|heavy]

light (default): before every burst the thread wakes up every 5 ms for 0.05 ms of work, like a
browser while nothing happens. heavy: it sleeps, and the kernel remembers the last burst.
It counts loop rounds per millisecond, so it needs neither root nor a clock counter.
"""
import os
import statistics
import sys
import time

BURSTS = 25
BURST_MS = 200
BEFORE_S = 0.3
WAKE_EVERY_S = 0.005
LIGHT_WORK_NS = 50_000


def burst() -> list[tuple[float, int]]:
    """Run flat out for BURST_MS; return (time in ms, rounds in that millisecond)."""
    out: list[tuple[float, int]] = []
    rounds, start = 0, time.perf_counter_ns()
    due = start + 1_000_000
    while True:
        for _ in range(200):
            rounds += 1
        now = time.perf_counter_ns()
        if now < due:
            continue
        out.append(((now - start) / 1e6, rounds))
        rounds, due = 0, now + 1_000_000
        if now - start > BURST_MS * 1_000_000:
            return out


def light_work() -> None:
    for _ in range(int(BEFORE_S / WAKE_EVERY_S)):
        time.sleep(WAKE_EVERY_S)
        end = time.perf_counter_ns() + LIGHT_WORK_NS
        while time.perf_counter_ns() < end:
            pass


def main() -> None:
    if len(sys.argv) not in (2, 3) or sys.argv[2:] not in ([], ["light"], ["heavy"]):
        sys.exit(__doc__)
    cpu, light = int(sys.argv[1]), sys.argv[2:] != ["heavy"]
    os.sched_setaffinity(0, {cpu})
    half: list[float] = []
    ninety: list[float] = []
    for _ in range(BURSTS):
        if light:
            light_work()
        else:
            time.sleep(BEFORE_S)
        run = burst()
        full = statistics.median(rounds for _, rounds in run[-30:])
        half.append(next(t for t, rounds in run if rounds >= 0.5 * full))
        ninety.append(next(t for t, rounds in run if rounds >= 0.9 * full))
    print(f"CPU {cpu}, {'light' if light else 'heavy'} work before: half speed after {statistics.median(half):.1f} ms, "
          f"90% after {statistics.median(ninety):.1f} ms (range {min(ninety):.1f} to {max(ninety):.1f}, {BURSTS} bursts)")


if __name__ == "__main__":
    main()
