#!/usr/bin/python3
"""m5-silicon-audit: what keeps an idle Mac busy?

  sudo ./m5-silicon-audit.py [--seconds 30] [--save] [--json FILE] [--macos FILE]

Watches the idle system for a while and lists, per cluster, how long the CPUs really sleep, which
power domains are on, memory traffic, GPU use, interrupts and page faults per second, and power.
--save remembers it. Later runs name every power domain that is on now and was off then, and every
number that got clearly worse; exit 1 if there is one. --macos compares with the idle part of the
file from bench/macos-parity.sh. Leave the Mac alone while it runs.
"""
import argparse
import collections
import glob
import json
import os
import re
import subprocess
import sys
import time

BASELINE = "/var/lib/m5-gate/idle.json"
DOMAINS = "/sys/kernel/debug/pm_genpd/pm_genpd_summary"
# how much worse a number may be before it counts: (factor, plus this much)
MARGINS = {"system power W": (1.25, 0.3), "memory read MB/s": (2, 50), "memory write MB/s": (2, 50), "GPU busy %": (1, 2),
           "interrupts /s": (1.5, 200), "page faults /s": (2, 500)}


def read(path):
    try:
        with open(path, encoding="ascii", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def clusters():
    """{name: [cpu, ...]}, by the cpufreq policies: they are one per cluster."""
    found = {}
    for path in sorted(glob.glob("/sys/devices/system/cpu/cpufreq/policy*"), key=lambda p: int(re.sub(r"\D", "", p.rsplit("/", 1)[1]))):
        cpus = [int(c) for c in read(f"{path}/related_cpus").split()]
        found[f"CPU {cpus[0]}-{cpus[-1]}"] = cpus
    return found


def sleep_times():
    """{cpu: microseconds in the deepest state}"""
    found = {}
    for cpu in glob.glob("/sys/devices/system/cpu/cpu[0-9]*"):
        states = sorted(glob.glob(f"{cpu}/cpuidle/state*"))
        if states:
            found[int(re.sub(r"\D", "", cpu.rsplit("/", 1)[1]))] = int(read(f"{states[-1]}/time"))
    return found


def interrupts(text):
    """{name: count over all CPUs}"""
    lines = text.splitlines()
    cpus, found = len(lines[0].split()) if lines else 0, {}
    for line in lines[1:]:
        parts = line.split()
        counts = [p for p in parts[1:1 + cpus] if p.isdigit()]
        name = " ".join(parts[1 + len(counts):]) or parts[0]
        found[f"{parts[0]} {name}"] = found.get(f"{parts[0]} {name}", 0) + sum(map(int, counts))
    return found


def domains(text):
    """{power domain: on?}"""
    found = {}
    for line in text.splitlines()[3:]:
        m = re.match(r"(\S+)\s+(on|off)\b", line)
        if m:
            found[m[1]] = m[2] == "on"
    return found


def faults():
    m = re.search(r"^pgfault (\d+)", read("/proc/vmstat"), re.M)
    return int(m[1]) if m else 0


def gpu_busy():
    m = re.search(r"^busy_ns (\d+)", read((glob.glob("/sys/class/drm/card*/device/agx_stats") or [""])[0]), re.M)
    return int(m[1]) if m else None


def power_sensor():
    for label in glob.glob("/sys/class/hwmon/hwmon*/power*_label"):
        if read(label).strip() == "Total System Power":
            return label.replace("_label", "_input")
    return None


def watch(seconds):
    sensor, watts = power_sensor(), []
    before = sleep_times(), interrupts(read("/proc/interrupts")), faults(), gpu_busy()
    memory = subprocess.Popen(["perf", "stat", "-a", "-x", ",", "-e", "apple_mcc/read_bytes/,apple_mcc/write_bytes/", "sleep", str(seconds)],
                              stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    start = time.monotonic()
    while time.monotonic() - start < seconds:
        if sensor:
            watts.append(int(read(sensor)) / 1e6)
        time.sleep(1)
    took = time.monotonic() - start
    after = sleep_times(), interrupts(read("/proc/interrupts")), faults(), gpu_busy()
    traffic = [line.split(",")[0] for line in memory.communicate()[1].splitlines() if "apple_mcc" in line]
    rates = collections.Counter({k: (v - before[1].get(k, 0)) / took for k, v in after[1].items()})
    numbers = {"system power W": round(sum(watts) / len(watts), 2) if watts else None,
               "interrupts /s": round(sum(rates.values())), "page faults /s": round((after[2] - before[2]) / took),
               "GPU busy %": round(100 * (after[3] - before[3]) / 1e9 / took, 2) if after[3] is not None else None}
    for name, value in zip(("memory read MB/s", "memory write MB/s"), traffic):
        numbers[name] = round(int(value) / took / 1e6, 1) if value.isdigit() else None
    asleep = {name: round(100 * sum(after[0][c] - before[0][c] for c in cpus) / len(cpus) / took / 1e6, 1) for name, cpus in clusters().items()}
    return {"kernel": os.uname().release, "date": time.strftime("%F %T"), "seconds": seconds, "asleep %": asleep, "numbers": numbers,
            "busiest interrupts /s": {k: round(v, 1) for k, v in rates.most_common(6)}, "power domains": domains(read(DOMAINS))}


def worse(now, old):
    """What is worse than in the saved run, as text."""
    found = [f"power domain {name} is on, was off" for name, on in now["power domains"].items() if on and old["power domains"].get(name) is False]
    for name, share in now["asleep %"].items():
        if share < old["asleep %"].get(name, 0) - 2:
            found.append(f"{name} sleeps {share}% of the time, was {old['asleep %'][name]}%")
    for name, (factor, plus) in MARGINS.items():
        a, b = now["numbers"].get(name), old["numbers"].get(name)
        if a is not None and b is not None and a > b * factor + plus:
            found.append(f"{name}: {a}, was {b}")
    return found


def show(now, macos):
    on = sorted(n for n, state in now["power domains"].items() if state)
    print(f"{now['kernel']}, {now['date']}, idle for {now['seconds']} s")
    for name, share in now["asleep %"].items():
        theirs = macos.get("asleep %", {}).get(name)
        print(f"  {name} in the deepest idle state: {share}%" + (f" (macOS {theirs}%)" if theirs is not None else ""))
    for name, value in now["numbers"].items():
        theirs = macos.get("numbers", {}).get(name)
        print(f"  {name}: {'not measured' if value is None else value}" + (f" (macOS {theirs})" if theirs is not None else ""))
    print("  busiest interrupts: " + "; ".join(f"{k} {v}/s" for k, v in now["busiest interrupts /s"].items()))
    print(f"  power domains on: {len(on)} of {len(now['power domains'])}: {', '.join(on)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--seconds", type=int, default=30)
    parser.add_argument("--save", action="store_true")
    parser.add_argument("--json", metavar="FILE")
    parser.add_argument("--macos", metavar="FILE")
    args = parser.parse_args()
    if os.geteuid():
        parser.error("run it as root")
    now = watch(args.seconds)
    show(now, json.loads(read(args.macos)).get("idle", {}) if args.macos else {})
    for path in filter(None, (args.json, BASELINE if args.save else None)):
        with open(path, "w", encoding="utf-8") as f:
            json.dump(now, f, indent=1)
    if args.save:
        return 0
    if not read(BASELINE):
        print("nothing saved to compare with: run it with --save on a system that you trust")
        return 0
    found = worse(now, json.loads(read(BASELINE)))
    print("\n".join(f"WORSE: {text}" for text in found) or "nothing got worse since the saved run")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
