#!/usr/bin/python3
"""m5-sentinel: check a Linux machine once a minute and report what changed.

Written for a MacBook Pro with an M5 Max, but every check reads standard kernel
interfaces and is skipped when its source is missing, so it runs on other
machines too.

  m5-sentinel daemon   check every minute, for the systemd service
  m5-sentinel run      check once, log each alarm that starts or ends, save the state
  m5-sentinel status   print the saved state; exit code 1 if an alarm is active,
                       3 if the last check is older than three minutes

An alarm goes to the journal. If /etc/m5-sentinel/hook is executable, it is also
called as: hook raised|cleared <alarm> <text>.
"""
import collections
import glob
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time

STATE = "/var/lib/m5-sentinel/state.json"
HOOK = "/etc/m5-sentinel/hook"

EVERY = 60              # seconds between two checks
STALE = 180             # a state older than this means that nothing checks any more
LOOP_LINES = 8          # the same kernel message this often between two runs is a loop
HOT_C = 95              # a SoC this hot ...
HOT_RUNS = 3            # ... for this many runs in a row with all fans standing still
BATTERY_HOT_C = 45      # above this a lithium battery ages quickly
DISK_FREE = 0.05        # share of the root file system that has to stay free
WATCHED_SERVICES = ("speakerguardd-v2.service",)    # protects the speakers


class Host:
    """Everything the checks read, so that the tests can replace it."""

    def __init__(self, root="/"):
        self.root = root

    def glob(self, pattern):
        return sorted(glob.glob(os.path.join(self.root, pattern)))

    def read(self, path):
        try:
            with open(os.path.join(self.root, path), encoding="utf-8", errors="replace") as f:
                return f.read().strip()
        except OSError:
            return None

    def number(self, path):
        text = self.read(path)
        return int(text) if text and re.fullmatch(r"-?\d+", text) else None

    def run(self, *cmd):
        """The output of a command, or None if it is missing, fails or hangs."""
        try:
            done = subprocess.run(cmd, capture_output=True, text=True, timeout=20, check=False)
        except (OSError, subprocess.TimeoutExpired):
            return None
        return done.stdout if done.returncode == 0 else None

    def free_share(self):
        fs = os.statvfs(self.root)
        return fs.f_bavail / fs.f_blocks


def count_cpus(text):
    """The number of CPUs in a list such as 0-5,8."""
    total = 0
    for part in filter(None, (text or "").split(",")):
        first, _, last = part.partition("-")
        total += int(last or first) - int(first) + 1
    return total


def message_shape(text):
    """A kernel message without its numbers, so that repeats look the same."""
    return re.sub(r"0x[0-9a-f]+|\b[0-9a-f]*\d[0-9a-f]*\b", "#", text.lower())


def check_units(host, old, new):
    # systemd hides units that this service may not see, for example under SELinux
    if host.run("systemctl", "list-units", "--state=active", "--plain", "--no-legend") == "":
        yield "units", "systemd shows no services, so failed ones would go unnoticed"
    failed = host.run("systemctl", "list-units", "--failed", "--plain", "--no-legend")
    for line in (failed or "").splitlines():
        unit = line.split()[0]
        yield f"unit:{unit}", f"{unit} failed"
    stopped = []
    for unit in WATCHED_SERVICES:
        shown = host.run("systemctl", "show", "-p", "LoadState,ActiveState", unit) or ""
        if "LoadState=loaded" in shown and "ActiveState=active" not in shown:
            stopped.append(unit)
    new["stopped"] = stopped
    # two checks in a row: right after a start it is not up yet
    for unit in set(stopped) & set(old.get("stopped", [])):
        yield f"service:{unit}", f"{unit} is not running"


def check_cpus(host, _old, _new):
    base = "sys/devices/system/cpu/"
    present, online = (count_cpus(host.read(base + f)) for f in ("present", "online"))
    if online < present:
        yield "cpus", f"only {online} of {present} CPUs are online"


def check_kernel_log(host, old, new):
    """Loops of one message, and faults of the memory protection of a device."""
    cmd = ["journalctl", "-k", "-b", "-o", "json", "--output-fields=MESSAGE,PRIORITY", "--no-pager"]
    # On the first run only the last minute counts, not the whole boot.
    cmd.append(f"--after-cursor={old['cursor']}" if old.get("cursor") else "--since=-1min")
    lines = host.run(*cmd)
    if lines is None:       # the cursor is gone, for example after the journal was cleaned
        return
    new["cursor"] = old.get("cursor")
    shapes, example = collections.Counter(), {}
    for line in lines.splitlines():
        entry = json.loads(line)
        new["cursor"] = entry["__CURSOR"]
        text = entry.get("MESSAGE")
        if not isinstance(text, str) or int(entry.get("PRIORITY", 6)) > 4:
            continue
        shape = message_shape(text)
        shapes[shape] += 1
        example[shape] = text
    loops = [(n, example[s]) for s, n in shapes.most_common() if n >= LOOP_LINES]
    if loops:
        yield "kernel-loop", f"the kernel repeats itself: {loops[0][0]} times \"{loops[0][1][:160]}\""
    faults = [t for t in example.values() if re.search(r"(dart|iommu|smmu|dmar).*fault", t, re.I)]
    if faults:
        yield "iommu-fault", f"a device accessed memory it may not: {faults[0][:160]}"


def check_pcie(host, old, new):
    """New PCIe errors since the last run, per device."""
    before, now = old.get("aer", {}), {}
    for path in host.glob("sys/bus/pci/devices/*/aer_dev_*"):
        total = re.search(r"^TOTAL_ERR_\w+ (\d+)$", host.read(path) or "", re.M)
        if total:
            key = f"{path.split('/')[-2]} {path.rsplit('_', 1)[1]}"
            now[key] = int(total[1])
    new["aer"] = now
    for key, total in now.items():
        more = total - before.get(key, total)
        if more > 0:
            yield f"pcie:{key.replace(' ', ':')}", f"{more} new PCIe errors ({key})"


def check_memory(host, _old, _new):
    """Errors that the memory controller counted, and pages taken out of use."""
    for path in host.glob("sys/devices/system/edac/mc/mc*/[cu]e_count"):
        if host.number(path):
            yield f"memory:{path.split('/')[-2]}", f"{host.number(path)} memory errors ({'/'.join(path.split('/')[-2:])})"
    bad = re.search(r"^HardwareCorrupted: +([1-9]\d*) kB$", host.read("proc/meminfo") or "", re.M)
    if bad:
        yield "memory-bad", f"{bad[1]} kB of memory are marked as broken"


def check_heat(host, old, new):
    """A hot chip whose fans stand still."""
    temps, fans = [], []
    for hwmon in host.glob("sys/class/hwmon/hwmon*"):
        name = host.read(f"{hwmon}/name")
        if name in ("macsmc_soc_die", "coretemp", "k10temp"):
            temps += [host.number(t) for t in host.glob(f"{hwmon}/temp*_input")]
        fans += [host.number(f) for f in host.glob(f"{hwmon}/fan*_input")]
    temps, fans = ([v for v in values if v is not None] for values in (temps, fans))
    hot = bool(temps and fans) and max(temps) >= HOT_C * 1000 and max(fans) == 0
    new["hot_runs"] = old.get("hot_runs", 0) + 1 if hot else 0
    if new["hot_runs"] >= HOT_RUNS:
        yield "heat", f"{max(temps) // 1000} C and no fan is turning"


def check_battery(host, _old, _new):
    """A hot battery, and charging that goes on although the limit is reached."""
    for supply in host.glob("sys/class/power_supply/*"):
        tenths = host.number(f"{supply}/temp")
        if host.read(f"{supply}/type") == "Battery" and tenths is not None and tenths >= BATTERY_HOT_C * 10:
            yield "battery-hot", f"the battery has {tenths / 10:.0f} C"
        limit, level = (host.number(f"{supply}/{f}") for f in ("charge_control_end_threshold", "capacity"))
        if None in (limit, level) or limit >= 100:
            continue
        if host.read(f"{supply}/status") == "Charging" and level > limit + 1:
            yield "charge-limit", f"the battery charges at {level}%, the limit is {limit}%"


def check_disks(host, _old, _new):
    for path in host.glob("dev/nvme[0-9]"):
        out = host.run("nvme", "smart-log", path, "-o", "json")
        log = json.loads(out) if out else {}
        name = os.path.basename(path)
        if log.get("critical_warning"):
            yield f"ssd:{name}", f"{name} reports a critical warning ({log['critical_warning']})"
        if log.get("media_errors"):
            yield f"ssd-media:{name}", f"{name} has {log['media_errors']} media errors"
    for path in host.glob("sys/fs/btrfs/*/devinfo/*/error_stats"):
        errors = re.findall(r"^(\w+) ([1-9]\d*)$", host.read(path) or "", re.M)
        if errors:
            yield "btrfs", "btrfs counted errors: " + ", ".join(f"{n} {k}" for k, n in errors)
    free = host.free_share()
    if free < DISK_FREE:
        yield "disk-full", f"only {free:.0%} of the root file system is free"


def check_files(host, _old, _new):
    """Boot files that something other than an update changed, as recorded by m5-events."""
    lines = (host.read("var/lib/m5-events/files") or "").splitlines()
    if lines:
        yield "files", f"{len(lines)} unexpected changes of boot files, last: {lines[-1]} (m5-events list)"


def check_tailscale(host, old, new):
    """Two checks in a row without a connection: right after a start there is none yet."""
    out = host.run("tailscale", "status", "--json")
    state = json.loads(out) if out else {}
    offline = bool(state) and not (state.get("BackendState") == "Running" and state.get("Self", {}).get("Online"))
    new["offline_runs"] = old.get("offline_runs", 0) + 1 if offline else 0
    if new["offline_runs"] >= 2:
        yield "tailscale", f"Tailscale is not connected ({state.get('BackendState')})"


CHECKS = (check_units, check_cpus, check_kernel_log, check_pcie, check_memory, check_heat, check_battery, check_disks, check_files,
          check_tailscale)


def tell_systemd(message):
    """sd_notify: READY=1 once, WATCHDOG=1 as a sign of life."""
    address = os.environ.get("NOTIFY_SOCKET")
    if address:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
            s.sendto(message.encode(), "\0" + address[1:] if address[0] == "@" else address)


def run_checks(host, old):
    """The new state: what the next run needs, and the active alarms."""
    boot = host.read("proc/sys/kernel/random/boot_id")
    if old.get("boot") != boot:     # counters and the log start again with each boot
        old = {}
    new = {"boot": boot, "alarms": {}}
    for check in CHECKS:
        tell_systemd("WATCHDOG=1")
        try:
            new["alarms"].update(check(host, old, new))
        except Exception as err:    # one broken check must not hide the others
            new["alarms"][f"check:{check.__name__}"] = f"{check.__name__} does not work: {err!r}"
    return new


def changes(old, new):
    before, now = old.get("alarms", {}), new["alarms"]
    return [("raised", k, now[k]) for k in now if k not in before] + \
           [("cleared", k, before[k]) for k in before if k not in now]


def load(path):
    try:
        with open(path, encoding="utf-8") as f:
            state = json.load(f)
        return state if isinstance(state, dict) else {}
    except (OSError, ValueError):
        return {}


def save(path, state):
    folder = os.path.dirname(path)
    os.makedirs(folder, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=folder, delete=False, encoding="utf-8") as f:
        json.dump(state, f, indent=1)
        os.fchmod(f.fileno(), 0o644)
    os.replace(f.name, path)


def status(state, now):
    """The lines to print and the exit code."""
    age = now - state.get("time", 0)
    if age > STALE:
        return ["no check has run yet" if "time" not in state else f"the last check was {age / 60:.0f} minutes ago"], 3
    return list(state["alarms"].values()) or ["no alarms"], 1 if state["alarms"] else 0


def run_once():
    old = load(STATE)
    new = run_checks(Host(), old)
    new["time"] = int(time.time())
    save(STATE, new)
    for what, key, text in changes(old, new):
        # <4> and <6> set the journal's priority: warning and information.
        print(f"<{4 if what == 'raised' else 6}>{what}: {text}", flush=True)
        if os.access(HOOK, os.X_OK):
            subprocess.run([HOOK, what, key, text], timeout=20, check=False)


def main(argv):
    action = argv[1] if len(argv) == 2 else ""
    if action == "status":
        lines, code = status(load(STATE), time.time())
        print(*lines, sep="\n")
        return code
    if action == "run":
        run_once()
        return 0
    if action == "daemon":
        tell_systemd("READY=1")
        while True:
            run_once()
            for _ in range(EVERY // 10):
                tell_systemd("WATCHDOG=1")
                time.sleep(10)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
