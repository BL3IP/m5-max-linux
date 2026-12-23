#!/usr/bin/python3
"""m5-flame: when the Mac reacts slowly, write down what it was doing.

  m5-flame daemon     for the systemd service
  m5-flame now [S]    sample for S seconds (default 20) without waiting for a reason
  m5-flame show DIR   the summary and the busiest functions of one recording

A small timer asks to be woken 50 times a second and notes how late it is. If the slowest 1% of a
ten-second window are later than M5_FLAME_LIMIT_MS (1.5; an idle M5 Max reaches 0.07 ms, one with
more busy threads than CPUs 3 ms), perf samples all CPUs for 20 seconds. Each recording in
/var/lib/m5-flame has the stacks of the P and M cores in the format of flamegraph.pl, and a
summary: lateness, load, memory traffic (what missed every cache), cache misses and GPU use.
"""
import collections
import ctypes
import glob
import json
import os
import shutil
import subprocess
import sys
import time

FOLDER = "/var/lib/m5-flame"
LIMIT_MS = float(os.environ.get("M5_FLAME_LIMIT_MS", "1.5"))
STEP, WINDOW = 0.02, 500        # seconds between two wake-ups, and how many make a window
SECONDS, RATE = 20, 99          # length and frequency of a recording
QUIET = 600                     # seconds without another recording
KEEP = 20                       # recordings
M_CORES = 12                    # M5 Max: CPU 0-11 are M cores, 12-17 P cores
COUNTERS = {
    "dram_read_bytes": "apple_mcc/read_bytes/", "dram_write_bytes": "apple_mcc/write_bytes/",
    "l1d_load_misses": "apple_t6050_pmu/event=0x8bf/", "loads": "apple_t6050_pmu/event=0x895/",
}


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return ""


def slowest(values, share=0.01):
    """The value that the slowest 1% reach."""
    return sorted(values)[-max(1, int(len(values) * share))]


def gpu():
    stats = dict(line.split(None, 1) for line in read((glob.glob("/sys/class/drm/card*/device/agx_stats") or [""])[0]).splitlines() if " " in line)
    return {k: int(stats[k]) for k in ("util_device_percent", "util_renderer_percent", "util_tiler_percent", "busy_ns") if stats.get(k, "").isdigit()}


def fold(lines, m_cores=M_CORES):
    """perf script's text as {"p": {stack: samples}, "m": {...}}, outermost function first."""
    stacks = {"p": collections.Counter(), "m": collections.Counter()}
    cluster, comm, frames = None, "", []

    def done():
        if cluster and comm:
            stacks[cluster][";".join([comm, *reversed(frames)])] += 1
    for line in lines:
        if not line.strip():
            done()
            cluster, comm, frames = None, "", []
        elif not line[0].isspace():
            head = line.split("[")          # "name  [012]"
            comm = "[".join(head[:-1]).strip().replace(" ", "_").replace(";", ":")
            cluster = "m" if int(head[-1].split("]")[0]) < m_cores else "p"
        else:
            parts = line.split(None, 1)     # "ffff8000 function+0x1c (file)"
            name = parts[1].rsplit(" (", 1)[0].split("+0x")[0] if len(parts) > 1 else "[unknown]"
            frames.append(name.replace(";", ":"))
    done()
    return stacks


def counters(seconds):
    """Starts counting; the result is a function to call afterwards."""
    events = [x for name in COUNTERS.values() for x in ("-e", name)]
    process = subprocess.Popen(["perf", "stat", "-a", "-x", ",", *events, "--", "sleep", str(seconds)],
                               stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)

    def result():
        values = [line.split(",")[0] for line in process.communicate()[1].splitlines() if line.count(",") > 2]
        return {name: int(float(v)) for name, v in zip(COUNTERS, values) if v.replace(".", "").isdigit()}
    return result


def record(reason, seconds=SECONDS):
    stamp = time.strftime("%Y%m%d-%H%M%S")
    path = f"{FOLDER}/{stamp}"
    os.makedirs(f"{path}.part", mode=0o750)
    before, count = gpu(), counters(seconds)
    data = f"{path}.part/perf.data"
    subprocess.run(["perf", "record", "-q", "-F", str(RATE), "-a", "-g", "-o", data, "--", "sleep", str(seconds)],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    after = gpu()
    script = subprocess.Popen(["perf", "script", "-i", data, "-F", "comm,cpu,ip,sym"], stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, text=True, errors="replace")
    stacks = fold(line.rstrip("\n") for line in script.stdout)
    script.wait()
    os.remove(data)
    for cluster, found in stacks.items():
        with open(f"{path}.part/{cluster}-cores.folded", "w", encoding="utf-8") as f:
            f.writelines(f"{stack} {n}\n" for stack, n in sorted(found.items()))
    summary = {"time": stamp, "kernel": os.uname().release, "reason": reason, "seconds": seconds,
               "load": read("/proc/loadavg").split()[:3], "samples": {k: sum(v.values()) for k, v in stacks.items()},
               "counters": count(), "gpu": after}
    if "busy_ns" in after and "busy_ns" in before:
        summary["gpu"]["busy_share"] = round((after["busy_ns"] - before["busy_ns"]) / 1e9 / seconds, 3)
    with open(f"{path}.part/summary.json", "w", encoding="utf-8") as f:
        json.dump(summary, f, indent=1)
    os.rename(f"{path}.part", path)         # a reader sees whole recordings only
    for old in sorted(glob.glob(f"{FOLDER}/2*"))[:-KEEP]:
        shutil.rmtree(old)
    return path


def show(path):
    print(read(f"{path}/summary.json"))
    for cluster in ("p", "m"):
        leaves = collections.Counter()
        for line in read(f"{path}/{cluster}-cores.folded").splitlines():
            stack, n = line.rsplit(" ", 1)
            leaves[f"{stack.split(';')[0]}: {stack.split(';')[-1]}"] += int(n)
        print(f"{cluster.upper()} cores:", *(f"  {n:6} {name}" for name, n in leaves.most_common(8)), sep="\n")


def daemon():
    os.makedirs(FOLDER, mode=0o750, exist_ok=True)
    for part in glob.glob(f"{FOLDER}/*.part"):
        shutil.rmtree(part)
    ctypes.CDLL(None).prctl(29, 1000, 0, 0, 0)      # PR_SET_TIMERSLACK: 1 us, to measure the scheduler only
    late, last = [], -QUIET
    due = time.monotonic() + STEP
    while True:
        time.sleep(max(0, due - time.monotonic()))
        now = time.monotonic()
        late.append(now - due)
        due = max(due + STEP, now)
        if len(late) < WINDOW:
            continue
        worst, late = slowest(late) * 1000, []
        if worst > LIMIT_MS and now - last > QUIET:
            last = now
            path = record(f"the slowest 1% of wake-ups were {worst:.1f} ms late")
            print(f"<5>{worst:.1f} ms late (limit {LIMIT_MS:g}): recorded in {path}", flush=True)
            due = time.monotonic() + STEP


def main(argv):
    if argv[1:] == ["daemon"]:
        daemon()
    elif argv[1:2] == ["now"]:
        os.makedirs(FOLDER, mode=0o750, exist_ok=True)
        path = record("asked for", int(argv[2]) if len(argv) > 2 else SECONDS)
        print(path)
        show(path)
    elif argv[1:2] == ["show"] and len(argv) == 3:
        show(argv[2])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
