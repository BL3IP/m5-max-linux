#!/usr/bin/python3
"""m5-parity-bench: is this kernel or Mesa slower than the last good one, and how far from macOS?

  sudo ./m5-parity-bench.py setup            get and build CoreMark and vkpeak (once)
  sudo ./m5-parity-bench.py --save           measure and remember the result as the baseline
  sudo ./m5-parity-bench.py                  measure and compare: exit 1 if something got worse
       [--json FILE] [--only NAME,NAME]

Every test runs three times (the median counts) after the chip has cooled down. A test whose tool
is missing is reported as missing, never as passed. Macs differ and rooms do too: compare a Mac
only with itself. Values for macOS come from macos-27.2.json next to this file, where we have them.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import statistics
import subprocess
import sys
import time
from typing import Callable, NamedTuple

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = "/var/tmp/m5-parity"
BASELINE = "/var/lib/m5-gate/parity.json"
LAST = "/var/lib/m5-gate/last-parity.json"      # for m5-certify-all.py
MACOS = f"{HERE}/bench/macos-27.2.json"
COREMARK = ("https://github.com/eembc/coremark", "1f483d5b8316753a742cbf5590caf5bd0a4e4777")
VKPEAK = "https://github.com/nihui/vkpeak"
P_CORE, P_CORES = "12", "12-17"     # M5 Max: CPU 0-11 are M cores, 12-17 P cores
COOL_C = 62           # start each run below this ...
COOL_S = 60           # ... or after this many seconds


class Missing(Exception):
    """The tool or the file for a test is not there."""


def run(cmd: str, timeout: int = 300) -> str:
    done = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, timeout=timeout, check=False)
    if done.returncode == 127:
        raise Missing((done.stderr.strip().splitlines() or [cmd])[-1])
    return done.stdout + done.stderr


def number(pattern: str, output: str) -> float:
    found = re.search(pattern, output)
    if not found:
        raise Missing(f"no result in: {output.strip()[-200:]!r}")
    return float(found[1])


def tool(name: str) -> str:
    path = f"{WORK}/{name}"
    if not os.path.exists(path):
        raise Missing(f"{path}: run setup first")
    source = f"{HERE}/bench/{name}.c"
    if os.path.exists(source) and os.path.getmtime(source) > os.path.getmtime(path):
        raise Missing(f"{path} is older than its source: run setup again")
    return path


def fio(options: str, field: str) -> float:
    out = run(f"fio --name=x --filename={WORK}/fio.dat --size=16G --direct=1 --ioengine=io_uring --time_based "
              f"--runtime=5 --output-format=json {options}")
    start = out.find("{")
    if start < 0:
        raise Missing("fio gave no result")
    job = json.loads(out[start:out.rfind("}") + 1])["jobs"][0]
    kind, value = field.split(".")
    return job[kind][value]


def video_source() -> str:
    path = f"{WORK}/2160p30.y4m"
    if not os.path.exists(path):
        run("ffmpeg -hide_banner -nostdin -y -loglevel error -f lavfi -i "
            f"'testsrc2=s=3840x2160:r=30,noise=alls=8:allf=t,format=yuv420p' -t 5 {path}")
    return path


def encode() -> float:
    source, start = video_source(), time.perf_counter()
    run(f"ffmpeg -hide_banner -nostdin -y -loglevel error -vaapi_device /dev/dri/renderD128 -i {source} "
        f"-vf format=nv12,hwupload -c:v hevc_vaapi -b:v 40M {WORK}/2160.mkv")
    if os.path.getsize(f"{WORK}/2160.mkv") < 100_000:
        raise Missing("the encoder wrote nothing")
    return 150 / (time.perf_counter() - start)


def decode() -> float:
    if not os.path.exists(f"{WORK}/2160.mkv"):
        encode()
    out = run(f"ffmpeg -hide_banner -nostdin -benchmark -hwaccel vaapi -hwaccel_output_format vaapi "
              f"-stream_loop 3 -i {WORK}/2160.mkv -f null -")
    return 600 / number(r"rtime=([\d.]+)s", out)


def vkpeak() -> str:
    cache = f"{WORK}/vkpeak.out"
    if not os.path.exists(cache) or time.time() - os.path.getmtime(cache) > 120:
        out = run(f"{tool('vkpeak/build/vkpeak')} 0", 600)
        with open(cache, "w", encoding="utf-8") as f:
            f.write(out)
    with open(cache, encoding="utf-8") as f:
        return f.read()


def fans_turn() -> bool:
    for path in glob.glob("/sys/class/hwmon/hwmon*/fan*_input"):
        with open(path, encoding="ascii") as f:
            if int(f.read()):
                return True
    return False


def power(seconds: int = 40) -> float:
    """The lowest ten-second average of the system's power: a passing task doesn't count. Fans that
    still turn after some work need 0.5 W, so wait up to five minutes for them."""
    for _ in range(60):
        if not fans_turn():
            break
        time.sleep(5)
    found = [p for p in glob.glob("/sys/class/hwmon/hwmon*/power*_label") if open(p, encoding="ascii").read().strip() == "Total System Power"]
    if not found:
        raise Missing("no system power sensor")
    values = []
    for _ in range(seconds * 2):
        with open(found[0].replace("_label", "_input"), encoding="ascii") as f:
            values.append(int(f.read()) / 1e6)
        time.sleep(0.5)
    return min(statistics.mean(values[i:i + 20]) for i in range(len(values) - 19))


class Test(NamedTuple):
    name: str
    unit: str
    higher: bool        # is more better?
    margin: float       # how much worse it may be before it counts
    measure: Callable[[], float]
    runs: int = 3


TESTS = (
    Test("idle power", "W", False, 0.25, power, 1),
    Test("CoreMark, one P core", "/s", True, 0.03, lambda: number(r"Iterations/Sec\s*:\s*([\d.]+)", run(f"taskset -c {P_CORE} {tool('coremark1')}"))),
    Test("CoreMark, 18 threads", "/s", True, 0.10, lambda: number(r"Iterations/Sec\s*:\s*([\d.]+)", run(tool("coremark18")))),
    Test("sleep to full clock", "us", False, 0.50, lambda: float(run(f"taskset -c {P_CORE} {tool('parity')} ramp"))),
    Test("light work to full clock", "us", False, 0.50, lambda: float(run(f"taskset -c {P_CORE} {tool('parity')} ramp-light"))),
    Test("memory triad", "GB/s", True, 0.05, lambda: float(run(f"{tool('parity')} triad"))),
    Test("system call", "ns", False, 0.05, lambda: float(run(f"taskset -c {P_CORE} {tool('parity')} syscall"))),
    Test("pipe round trip", "us", False, 0.10, lambda: float(run(f"taskset -c {P_CORES} {tool('parity')} pipe"))),
    Test("SSD write", "GB/s", True, 0.20, lambda: float(run(f"{tool('parity')} write {WORK}/file.dat"))),
    Test("SSD read", "GB/s", True, 0.10, lambda: float(run(f"{tool('parity')} read {WORK}/file.dat"))),
    Test("SSD 4K random read", "kIOPS", True, 0.10, lambda: fio("--rw=randread --bs=4k --iodepth=32 --numjobs=8 --group_reporting", "read.iops") / 1e3),
    Test("GPU float, 32 bit", "GFLOPS", True, 0.03, lambda: max(float(v) for v in re.findall(r"fp32-(?:scalar|vec4)\s*=\s*([\d.]+)", vkpeak()) or [number("(no fp32 result)", "")]), 1),
    Test("GPU float, 16 bit", "GFLOPS", True, 0.03, lambda: max(float(v) for v in re.findall(r"fp16-(?:scalar|vec4)\s*=\s*([\d.]+)", vkpeak()) or [number("(no fp16 result)", "")]), 1),
    # 40 cores with 16384 threads each. Kernels whose groups all wait for each other must not need more than this:
    # above it, a waiting group made no room for one more within the test's waiting limit. With 32 invocations per
    # group the number of groups is the limit instead, about 3750.
    Test("GPU threads at once", "threads", True, 0.02, lambda: number(r"256 invocations per group: \d+ groups \((\d+) threads\)", run(f"{tool('gpu-groups')} {WORK}/gpu-groups.spv"))),
    Test("HEVC encode 4K", "fps", True, 0.10, encode),
    Test("HEVC decode 4K", "fps", True, 0.10, decode),
    Test("network loopback", "Gbit/s", True, 0.10, lambda: json.loads(run(f"taskset -c 13 iperf3 -s -1 -D -p 5997; sleep 0.5; taskset -c {P_CORE} iperf3 -c 127.0.0.1 -p 5997 -t 3 -J"))["end"]["sum_received"]["bits_per_second"] / 1e9),
)


def chip_temperature() -> float:
    for zone in glob.glob("/sys/class/thermal/thermal_zone*"):
        with open(f"{zone}/type", encoding="ascii") as f:
            if f.read().strip() == "macsmc_soc_die":
                with open(f"{zone}/temp", encoding="ascii") as t:
                    return int(t.read()) / 1000
    return 0


def cool_down() -> None:
    for _ in range(COOL_S // 2):
        if chip_temperature() < COOL_C:
            return
        time.sleep(2)


def measure(tests) -> dict:
    results = {}
    for test in tests:
        values = []
        try:
            for _ in range(test.runs):
                cool_down()
                values.append(test.measure())
            results[test.name] = {"value": round(statistics.median(values), 3), "unit": test.unit,
                                  "low": round(min(values), 3), "high": round(max(values), 3)}
        except (Missing, subprocess.TimeoutExpired, OSError, ValueError, KeyError) as err:
            results[test.name] = {"missing": str(err)[:200]}
        print(f"  {test.name}: {results[test.name].get('value', 'MISSING')}", file=sys.stderr, flush=True)
    return results


def verdict(test: Test, now: dict, before: dict | None) -> str:
    """ok, new, worse, better or missing"""
    if "missing" in now:
        return "missing" if before is None or "missing" in before else "worse"
    if before is None or "missing" in before:
        return "new"
    change = now["value"] / before["value"] - 1
    if not test.higher:
        change = -change
    return "worse" if change < -test.margin else "better" if change > test.margin else "ok"


def compare(tests, now: dict, before: dict, macos: dict) -> tuple[list[str], int]:
    lines, bad = [f"{'':24}{'now':>12}{'last good':>12}{'macOS':>12}"], 0
    for test in tests:
        result, old, mac = now[test.name], before.get(test.name), macos.get(test.name)
        word = verdict(test, result, old)
        bad += word == "worse"
        shown = [f"{r['value']:.5g}" if r and "value" in r else "-" for r in (result, old, mac)]
        share = ""
        if mac and "value" in mac and "value" in result:
            share = f"  {100 * (result['value'] / mac['value'] if test.higher else mac['value'] / result['value']):.0f}% of macOS"
        lines.append(f"{test.name:24}{shown[0]:>12}{shown[1]:>12}{shown[2]:>12}  {test.unit:7}{word}{share}"
                     + (f" ({result['missing']})" if "missing" in result else ""))
    return lines, bad


def load(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except OSError:
        return {}


def setup() -> int:
    os.makedirs(WORK, exist_ok=True)
    flags = "-O3 -mcpu=native -funroll-all-loops"
    for command in (
        f"[ -d {WORK}/coremark ] || git clone -q {COREMARK[0]} {WORK}/coremark && git -C {WORK}/coremark checkout -q {COREMARK[1]}",
        f"cd {WORK}/coremark && make -s clean >/dev/null; make -s link PORT_DIR=linux XCFLAGS='{flags}' OUTFLAG=-o OPATH={WORK}/ OUTNAME=coremark1 >/dev/null && test -x {WORK}/coremark1",
        f"cd {WORK}/coremark && make -s link PORT_DIR=linux XCFLAGS='{flags} -DMULTITHREAD=18 -DUSE_PTHREAD -pthread' OUTNAME=coremark18 OPATH={WORK}/ >/dev/null && test -x {WORK}/coremark18",
        f"[ -d {WORK}/vkpeak ] || git clone -q --recursive --shallow-submodules {VKPEAK} {WORK}/vkpeak",
        f"cmake -S {WORK}/vkpeak -B {WORK}/vkpeak/build -DCMAKE_BUILD_TYPE=Release >/dev/null && cmake --build {WORK}/vkpeak/build -j >/dev/null",
        f"cc -O3 -mcpu=native {HERE}/bench/parity.c -o {WORK}/parity -lpthread",
        f"glslc {HERE}/bench/gpu-groups.comp -o {WORK}/gpu-groups.spv && cc -O2 {HERE}/bench/gpu-groups.c -o {WORK}/gpu-groups -lvulkan",
    ):
        done = subprocess.run(["bash", "-c", command], capture_output=True, text=True, check=False)
        print(("ok      " if done.returncode == 0 else "FAILED  ") + command[:110])
        if done.returncode:
            print(done.stderr[-1500:])
            return 1
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("action", nargs="?", choices=["setup"])
    parser.add_argument("--save", action="store_true")
    parser.add_argument("--json", metavar="FILE")
    parser.add_argument("--only", default="")
    args = parser.parse_args()
    if os.geteuid():
        parser.error("run it as root: it drops caches, sets the power profile and reads all sensors")
    if args.action == "setup":
        return setup()
    wanted = set(filter(None, args.only.split(",")))
    tests = [t for t in TESTS if not wanted or t.name in wanted]
    profile = run("powerprofilesctl get").strip()
    run("powerprofilesctl set performance")
    try:
        results = measure(tests)
    finally:
        run(f"powerprofilesctl set {profile or 'balanced'}")
    record = {"kernel": os.uname().release, "mesa": run("rpm -q --qf '%{VERSION}-%{RELEASE}' mesa-aurora-vulkan-drivers").strip(),
              "date": time.strftime("%F %T"), "results": results}
    before = load(BASELINE)
    lines, bad = compare(tests, results, before.get("results", {}), load(MACOS).get("results", {}))
    record["worse"] = bad
    for path in filter(None, (args.json, None if wanted else LAST)):
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            json.dump(record, f, indent=1)
    print(f"{record['kernel']}, Mesa {record['mesa']}; last good: {before.get('kernel', 'none')}", *lines, sep="\n")
    if args.save:
        os.makedirs(os.path.dirname(BASELINE), exist_ok=True)
        with open(BASELINE, "w", encoding="utf-8") as f:
            json.dump(record, f, indent=1)
        print(f"saved as the baseline: {BASELINE}")
        return 0
    print("nothing got worse" if not bad else f"{bad} results got worse")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
