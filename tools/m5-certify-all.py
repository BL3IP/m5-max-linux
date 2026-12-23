#!/usr/bin/python3
"""m5-certify-all: one command that says whether the Mac is in order, and writes it down.

  sudo ./m5-certify-all.py            quick: reads everything, needs about 10 seconds
  sudo ./m5-certify-all.py --full     runs the conformance gate and the parity benchmark first (about 30 minutes)

Writes certificate.md, certificate.html and certificate.json to /var/lib/m5-gate. Exit 0 if nothing
is wrong, 1 if something is. A part that is not installed, or a test result from another kernel, is
"not checked": it is never counted as fine. No serial numbers, names or addresses are written.
"""
from __future__ import annotations

import glob
import html
import json
import os
import re
import subprocess
import sys
import time
from typing import Callable, NamedTuple

HERE = os.path.dirname(os.path.abspath(__file__))
FOLDER = "/var/lib/m5-gate"
OK, BAD, SKIP = "ok", "WRONG", "not checked"


class Result(NamedTuple):
    state: str
    text: str


def read(path: str) -> str | None:
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return None


def run(*cmd: str, timeout: int = 60) -> tuple[int, str]:
    try:
        done = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout, check=False)
    except FileNotFoundError:
        return 127, f"{cmd[0]} is not installed"
    except subprocess.TimeoutExpired:
        return 124, f"{cmd[0]} did not answer"
    return done.returncode, (done.stdout + done.stderr).strip()


def by_exit(*cmd: str, fine: str | None = None) -> Result:
    code, out = run(*cmd)
    if code == 127:
        return Result(SKIP, out)
    last = " / ".join(out.splitlines()[-3:])
    return Result(OK if code == 0 else BAD, fine if code == 0 and fine else last or f"exit {code}")


def service(name: str, text: str) -> Result:
    _, out = run("systemctl", "show", "-p", "LoadState,ActiveState", name)
    if "LoadState=loaded" not in out:
        return Result(SKIP, f"{name} is not installed")
    return Result(OK, text) if "ActiveState=active" in out else Result(BAD, f"{name} is not running")


def speakers() -> Result:
    return service("speakerguardd-v2.service", "the speaker guard is running")


def settings() -> Result:
    script = f"{HERE}/tuning/check.sh"
    if not os.path.exists(script):
        return Result(SKIP, "tuning/check.sh is missing")
    _, out = run(script)
    wrong = [line for line in out.splitlines() if line.startswith("WRONG")]
    # limits belong to a login, and this may run without one
    wrong = [line for line in wrong if not re.match(r"WRONG (memlock|rtprio)", line)]
    return Result(BAD, "; ".join(wrong)) if wrong else Result(OK, f"{out.count('ok ')} settings as they should be")


def battery() -> Result:
    base = "/sys/class/power_supply/macsmc-battery"
    level, limit, status, tenths = (read(f"{base}/{f}") for f in ("capacity", "charge_control_end_threshold", "status", "temp"))
    if level is None:
        return Result(SKIP, "no battery found")
    warm = int(tenths or 0) / 10
    text = f"{level}%, {status}, charge limit {limit or 'none'}%, {warm:.0f} C"
    over = limit and status == "Charging" and int(level) > int(limit) + 1
    return Result(BAD if over or warm >= 45 else OK, text)


def memory_errors() -> Result:
    counts = [int(read(p) or 0) for p in glob.glob("/sys/devices/system/edac/mc/mc*/[cu]e_count")]
    broken = re.search(r"^HardwareCorrupted: +(\d+)", read("/proc/meminfo") or "", re.M)
    bad = sum(counts) + int(broken[1] if broken else 0)
    seen = f"{len(counts)} error counters" if counts else "this kernel has no error counters; no page is marked as broken"
    return Result(BAD if bad else OK, f"{seen}, {bad} errors")


def kernel_log() -> Result:
    code, out = run("journalctl", "-k", "-b", "-o", "cat", "--no-pager")
    if code:
        return Result(SKIP, "no kernel log")
    # whole words: "Default domain type" is not a fault
    kinds = {"device memory faults (DART)": r"(dart|iommu).*\b(faults?|errors?)\b", "GPU faults": r"\b(agx|drm_aurora|asahi).*\b(faults?|hang|hung|timed out)\b",
             "kernel warnings": r"WARNING: |BUG: |Oops|Internal error|soft lockup|hung_task|rcu.*stall"}
    found = {name: len(re.findall(rf"^.*(?:{pattern}).*$", out, re.M | re.I)) for name, pattern in kinds.items()}
    bad = sum(found.values())
    return Result(BAD if bad else OK, ", ".join(f"{n} {name}" for name, n in found.items()))


def ssd() -> Result:
    code, out = run("nvme", "smart-log", "/dev/nvme0", "-o", "json")
    if code:
        return Result(SKIP, out.splitlines()[-1] if out else "no answer")
    log = json.loads(out)
    text = f"{log.get('percent_used', log.get('percentage_used', '?'))}% worn, {log.get('avail_spare', '?')}% spare, {log.get('media_errors', '?')} media errors"
    return Result(BAD if log.get("critical_warning") or log.get("media_errors") else OK, text)


def root_file_system() -> Result:
    code, out = run("btrfs", "device", "stats", "/")
    if code:
        return Result(SKIP, "root is not btrfs")
    bad = [line for line in out.splitlines() if not line.endswith(" 0")]
    free = os.statvfs("/")
    share = free.f_bavail / free.f_blocks
    return Result(BAD if bad or share < 0.05 else OK, f"{len(bad)} error counters above zero, {share:.0%} free")


def tailscale() -> Result:
    code, out = run("tailscale", "status", "--json")
    if code == 127:
        return Result(SKIP, out)
    try:
        state = json.loads(out)
    except ValueError:
        return Result(BAD, "no answer")
    on = state.get("BackendState") == "Running" and state.get("Self", {}).get("Online")
    return Result(OK if on else BAD, "connected" if on else f"not connected ({state.get('BackendState')})")


def boot_chain() -> Result:
    tool = f"{HERE}/bootpolicy.py"
    if not os.path.exists(tool):
        return Result(SKIP, "bootpolicy.py is missing")
    code, out = run("python3", "-I", tool)
    lines = [line for line in out.splitlines() if line.strip()]
    return Result(OK if code == 0 else BAD, lines[-1][:200] if lines else f"exit {code}")


def result_file(path: str, what: str, judge: Callable[[dict], tuple[bool, str]]) -> Result:
    """A stored result counts only for the kernel that runs now."""
    text = read(path)
    if text is None:
        return Result(SKIP, f"{what} has not run yet")
    data = json.loads(text)
    if data.get("kernel") != os.uname().release:
        return Result(SKIP, f"{what} ran on {data.get('kernel')}, not on this kernel")
    good, words = judge(data)
    return Result(OK if good else BAD, f"{words} ({data.get('date')})")


def gate() -> Result:
    return result_file(f"{FOLDER}/last-gate.json", "the conformance gate", lambda d: (d["exit"] == 0, d["verdict"]))


def parity() -> Result:
    def judge(data: dict) -> tuple[bool, str]:
        missing = [n for n, r in data["results"].items() if "missing" in r]
        return data["worse"] == 0 and not missing, f"{len(data['results'])} speeds measured, {data['worse']} worse than the baseline" + (
            f", no result for {', '.join(missing)}" if missing else "")
    return result_file(f"{FOLDER}/last-parity.json", "the parity benchmark", judge)


PARTS: tuple[tuple[str, Callable[[], Result]], ...] = (
    ("Alarms of m5-sentinel", lambda: by_exit("m5-sentinel", "status", fine="no alarms")),
    ("Boot files", lambda: by_exit("m5-events", "list", fine="no unexpected changes")),
    ("Failed services", lambda: Result(*((OK, "none") if not (out := run("systemctl", "--failed", "--no-legend", "--plain")[1]) else (BAD, out)))),
    ("Speakers", speakers),
    ("Battery and charger", battery),
    ("Settings", settings),
    ("Memory", memory_errors),
    ("Kernel log since the start", kernel_log),
    ("SSD", ssd),
    ("Root file system", root_file_system),
    ("Tailscale", tailscale),
    ("Boot chain", boot_chain),
    ("Conformance gate", gate),
    ("Speed", parity),
)


def pages(results: dict[str, Result], head: str, verdict: str) -> tuple[str, str]:
    md = [f"# {verdict}", "", head, "", "| Part | State | Details |", "|---|---|---|"]
    md += [f"| {name} | {r.state} | {r.text.replace('|', '/')} |" for name, r in results.items()]
    colour = {OK: "#1a7f37", BAD: "#cf222e", SKIP: "#9a6700"}
    rows = "".join(f"<tr><td>{html.escape(name)}<td style='color:{colour[r.state]};font-weight:600'>{r.state}<td>{html.escape(r.text)}"
                   for name, r in results.items())
    page = ("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'><title>M5 certificate</title>"
            "<style>:root{color-scheme:light dark}body{font:16px/1.5 system-ui;max-width:60rem;margin:2rem auto;padding:0 1rem}"
            "table{border-collapse:collapse;width:100%}td,th{text-align:left;padding:.4rem .8rem .4rem 0;border-bottom:1px solid #8884;vertical-align:top}</style>"
            f"<h1>{html.escape(verdict)}</h1><p>{html.escape(head)}<table><tr><th>Part<th>State<th>Details{rows}</table>")
    return "\n".join(md) + "\n", page


def main() -> int:
    if os.geteuid() or len(sys.argv) > 2 or sys.argv[1:] not in ([], ["--full"]):
        print(__doc__, file=sys.stderr)
        return 2
    if sys.argv[1:]:
        for script in ("m5-conformance-gate.sh", "m5-parity-bench.py"):
            print(f"running {script} ...", file=sys.stderr, flush=True)
            subprocess.run([f"{HERE}/{script}"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, check=False)
    results = {}
    for name, check in PARTS:
        try:
            results[name] = check()
        except Exception as err:    # one broken check must not hide the others
            results[name] = Result(BAD, f"the check itself failed: {err!r}")
    count = {state: sum(r.state == state for r in results.values()) for state in (OK, BAD, SKIP)}
    verdict = "Everything checked is in order" if not count[BAD] else f"{count[BAD]} parts are not in order"
    if count[SKIP]:
        verdict += f", {count[SKIP]} not checked"
    head = f"{time.strftime('%F %T')}, kernel {os.uname().release}, {count[OK]} of {len(results)} parts are fine."
    md, page = pages(results, head, verdict)
    os.makedirs(FOLDER, exist_ok=True)
    for name, text in (("certificate.md", md), ("certificate.html", page),
                       ("certificate.json", json.dumps({"date": time.strftime("%F %T"), "kernel": os.uname().release, "count": count,
                                                         "parts": {n: r._asdict() for n, r in results.items()}}, indent=1))):
        with open(f"{FOLDER}/{name}", "w", encoding="utf-8") as f:
            f.write(text)
    print(md, end="")
    return 1 if count[BAD] else 0


if __name__ == "__main__":
    sys.exit(main())
