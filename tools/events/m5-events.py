#!/usr/bin/python3
"""m5-events: write down two things at the moment they happen.

  Throttling    the kernel slows the CPUs down because the chip is hot: which cluster, how far,
                and all sensors at that moment (journal field SENSORS)
  Boot files    something changes /boot, the EFI partition, /etc/systemd or the firmware from
                macOS: which file, and which program did it

  m5-events daemon    for the systemd service
  m5-events list      file changes since the last "clear" that no update tool made
  m5-events clear     forget them

It sleeps until the kernel reports something. Written for a MacBook Pro with an M5 Max, but it
only uses standard kernel interfaces: thermal events over netlink and fanotify.
"""
import ctypes
import glob
import json
import os
import select
import socket
import struct
import sys
import time

LIST = "/var/lib/m5-events/files"
FIRMWARE = "/usr/lib/firmware/vendor"
WATCHED = ("/boot", "/boot/efi", "/etc/systemd", FIRMWARE)
SNAPSHOT_EVERY = 10     # seconds; steps in between are counted

# Programs that change these files as a part of their work, and everything they start. The kernel
# keeps 15 characters of a program's name.
UPDATERS = {name[:15] for name in (
    "dnf", "dnf5", "dnf5daemon-server", "rpm", "packagekitd", "kernel-install", "dracut", "update-aura", "bootctl",
    "grub2-editenv", "grub2-reboot", "grub2-set-default", "grub2-set-bootflag", "grub2-mkconfig")}


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().strip()
    except OSError:
        return None


def journal(message, priority, **fields):
    """One entry with extra fields. A value may hold any text."""
    out = b""
    for key, value in {"MESSAGE": message, "PRIORITY": priority, "SYSLOG_IDENTIFIER": "m5-events", **fields}.items():
        data = str(value).encode()
        out += key.encode() + b"\n" + struct.pack("<Q", len(data)) + data + b"\n"
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
        s.sendto(out, "/run/systemd/journal/socket")


# --- netlink ---------------------------------------------------------------------------------

NETLINK_GENERIC, SOL_NETLINK, ADD_MEMBERSHIP = 16, 270, 1
CTRL_ID, GETFAMILY = 16, 3
EVENT_CDEV, ATTR_CDEV_ID, ATTR_CDEV_STATE = 12, 15, 16   # include/uapi/linux/thermal.h


def attributes(data):
    """Netlink attributes as {type: bytes}."""
    found = {}
    while len(data) >= 4:
        size, kind = struct.unpack_from("<HH", data)
        if size < 4:
            break
        found[kind & 0x3FFF] = data[4:size]
        data = data[(size + 3) & ~3:]
    return found


def messages(data):
    """The generic netlink messages of one datagram: (command, attributes)."""
    while len(data) >= 20:
        size, kind = struct.unpack_from("<IH", data)
        if size < 20:
            break
        if kind >= 16:      # below are errors and control messages
            yield data[16], attributes(data[20:size])
        data = data[(size + 3) & ~3:]


class Thermal:
    """The kernel's messages about trip points and cooling."""

    def __init__(self):
        self.socket = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_GENERIC)
        self.socket.settimeout(5)
        self.socket.bind((0, 0))
        name = struct.pack("<HH", 12, 2) + b"thermal\0"
        self.socket.send(struct.pack("<IHHIIBBH", 20 + len(name), CTRL_ID, 1, 1, 0, GETFAMILY, 1, 0) + name)
        for _, found in messages(self.socket.recv(65536)):
            for group in attributes(found.get(7, b"")).values():
                parts = attributes(group)
                if parts.get(1, b"").rstrip(b"\0") == b"event":
                    self.socket.setsockopt(SOL_NETLINK, ADD_MEMBERSHIP, struct.unpack("<I", parts[2])[0])
                    self.socket.setblocking(False)
                    return
        raise OSError("the kernel has no thermal events")

    def fileno(self):
        return self.socket.fileno()

    def events(self):
        while True:
            try:
                data = self.socket.recv(65536)
            except BlockingIOError:
                return
            except OSError:     # ENOBUFS: too many at once, some are lost
                continue
            yield from messages(data)


def sensors():
    """Every hwmon reading, in the units of the kernel."""
    found = {}
    for hwmon in glob.glob("/sys/class/hwmon/hwmon*"):
        chip = read(f"{hwmon}/name")
        for path in glob.glob(f"{hwmon}/*_input"):
            value = read(path)
            if value and value.lstrip("-").isdigit():
                base = path.rsplit("_", 1)[0]
                found[f"{chip}/{read(base + '_label') or os.path.basename(base)}"] = int(value)
    for policy in glob.glob("/sys/devices/system/cpu/cpufreq/policy*"):
        found[f"{os.path.basename(policy)}/MHz"] = int(read(f"{policy}/scaling_cur_freq") or 0) // 1000
    return found


class Throttle:
    """Turns single steps into few, readable journal entries."""

    def __init__(self, log=journal, snapshot=sensors, clock=time.monotonic):
        self.log, self.snapshot, self.clock = log, snapshot, clock
        self.state, self.steps, self.last, self.start = {}, 0, None, None

    def step(self, device, level, name, highest):
        before = self.state.get(device, 0)
        self.state[device] = level
        if level == before:
            return
        now = self.clock()
        self.steps += 1
        if self.start is None:
            self.start = now
        if not any(self.state.values()):
            self.log(f"throttling ended after {now - self.start:.0f} s and {self.steps} steps", 6, THROTTLE="end")
            self.steps, self.last, self.start = 0, None, None
        elif self.last is None or now - self.last >= SNAPSHOT_EVERY:
            self.last = now
            seen = self.snapshot()
            heat = max((v for k, v in seen.items() if k.startswith("macsmc_soc_die/")), default=0)
            clocks = ", ".join(f"{k.split('/')[0]} {v} MHz" for k, v in sorted(seen.items()) if k.endswith("/MHz"))
            self.log(f"throttling: {name} at step {level} of {highest}, chip {heat / 1000:.0f} C, {clocks}", 4,
                     THROTTLE="step", COOLING_DEVICE=name, SENSORS=json.dumps(seen, sort_keys=True))


# --- fanotify --------------------------------------------------------------------------------

CREATE, DELETE, WRITTEN, MOVED_FROM, MOVED_TO = 0x100, 0x200, 0x8, 0x40, 0x80
ONDIR, ON_CHILD, OVERFLOW = 0x40000000, 0x08000000, 0x4000
MARK_ADD, MARK_FILESYSTEM = 0x1, 0x100
WORDS = {CREATE: "created", DELETE: "deleted", WRITTEN: "written", MOVED_FROM: "moved away", MOVED_TO: "moved in"}
libc = ctypes.CDLL(None, use_errno=True)


def checked(result, what):
    if result < 0:
        raise OSError(ctypes.get_errno(), f"{what}: {os.strerror(ctypes.get_errno())}")
    return result


class Files:
    """Changes below one folder, with the process that made them. Each folder has a group of its
    own, because the kernel refuses to mix btrfs subvolumes with other file systems in one."""

    def __init__(self, folder):
        folder = os.path.realpath(folder)
        self.whole = os.path.ismount(folder)
        self.root = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        self.fd = checked(libc.fanotify_init(0xC00 | 0x1 | 0x2, os.O_RDONLY | os.O_CLOEXEC), "fanotify_init")
        for path in [folder] if self.whole else [path for path, _, _ in os.walk(folder)]:
            self.mark(path)

    def fileno(self):
        return self.fd

    def mark(self, path):
        mask = CREATE | DELETE | WRITTEN | MOVED_FROM | MOVED_TO | ONDIR | (0 if self.whole else ON_CHILD)
        flags = MARK_ADD | (MARK_FILESYSTEM if self.whole else 0)
        checked(libc.fanotify_mark(self.fd, flags, ctypes.c_uint64(mask), -100, os.fsencode(path)), f"cannot watch {path}")

    def folder(self, handle):
        fd = libc.open_by_handle_at(self.root, handle, os.O_PATH | os.O_CLOEXEC)
        if fd < 0:
            return "(deleted folder)"
        try:
            return os.readlink(f"/proc/self/fd/{fd}")
        finally:
            os.close(fd)

    def events(self):
        """(what, path, pid)"""
        data = os.read(self.fd, 1 << 18)
        while len(data) >= 24:
            size, _, _, head, mask, _, pid = struct.unpack_from("<IBBHQii", data)
            record, data = data[head:size], data[size:]
            if mask & OVERFLOW:
                yield "lost: too many changes at once", "", 0
                continue
            if len(record) < 20:
                continue
            # header (4), file system id (8), then the folder's handle and the name in it
            end = 20 + struct.unpack_from("<I", record, 12)[0]
            path = os.path.join(self.folder(record[12:end]), record[end:].split(b"\0", 1)[0].decode(errors="replace"))
            if not self.whole and mask & ONDIR and mask & (CREATE | MOVED_TO):
                try:
                    self.mark(path)
                except OSError:
                    pass        # it is gone again
            yield " and ".join(w for bit, w in WORDS.items() if mask & bit), path, pid


class Exited:
    """Names of processes that ended before we looked, from exited.bpf.c. Optional."""

    SYSCALL = {"aarch64": 280, "x86_64": 321}.get(os.uname().machine)

    def __init__(self, path="/sys/fs/bpf/m5-events/exited"):
        self.path = ctypes.create_string_buffer(path.encode())
        self.map = self.call(7, struct.pack("<QII", ctypes.addressof(self.path), 0, 0))     # BPF_OBJ_GET

    def call(self, command, attr):
        buffer = ctypes.create_string_buffer(attr, 64)
        return libc.syscall(self.SYSCALL, command, buffer, 64) if self.SYSCALL else -1

    def names(self, pid):
        if self.map < 0:
            return []
        key, value = ctypes.create_string_buffer(struct.pack("<I", pid), 4), ctypes.create_string_buffer(128)
        if self.call(1, struct.pack("<IIQQQ", self.map, 0, ctypes.addressof(key), ctypes.addressof(value), 0)) < 0:
            return []
        parts = (value.raw[i:i + 16].split(b"\0", 1)[0].decode(errors="replace") for i in range(0, 128, 16))
        return [name for name in parts if name]


def lineage(pid, exited=None):
    """The names of a process and its ancestors, the process first."""
    names = []
    while pid > 0 and len(names) < 30:
        stat = read(f"/proc/{pid}/stat")
        if not stat:
            return names + (exited.names(pid) if exited else [])
        names.append(stat[stat.index("(") + 1:stat.rindex(")")])
        pid = int(stat[stat.rindex(")") + 2:].split()[1])
    return names


def report_file(what, path, pid, names, log=journal, store=LIST):
    expected = bool(UPDATERS & set(names))
    who = f"{names[0]} ({pid})" if names else f"a process that has ended ({pid})"
    if len(names) > 1:
        who += f", started by {names[1]}"
    text = f"{path} was {what} by {who}"
    log(text, 6 if expected else 4, FILE=path, BY=" < ".join(names))
    if not expected:
        with open(store, "a", encoding="utf-8") as f:
            f.write(f"{time.strftime('%F %T')} {text}\n")


def daemon():
    os.makedirs(os.path.dirname(LIST), exist_ok=True)
    sources = []
    try:
        thermal, throttle = Thermal(), Throttle()
        sources.append(thermal)
    except OSError as err:
        thermal = None
        journal(f"no throttling log: {err}", 4)
    exited = Exited()
    sources += [Files(folder) for folder in WATCHED if os.path.isdir(folder)]
    journal("watching for throttling and for changes of the boot files", 6)
    while True:
        for source in select.select(sources, [], [])[0]:
            if source is thermal:
                for command, found in thermal.events():
                    if command == EVENT_CDEV:
                        number, level = (struct.unpack("<I", found[a])[0] for a in (ATTR_CDEV_ID, ATTR_CDEV_STATE))
                        base = f"/sys/class/thermal/cooling_device{number}"
                        throttle.step(number, level, read(f"{base}/type"), read(f"{base}/max_state"))
            else:
                for what, path, pid in source.events():
                    report_file(what, path, pid, lineage(pid, exited))


def main(argv):
    action = argv[1] if len(argv) == 2 else ""
    if action == "daemon":
        daemon()
    elif action == "list":
        text = read(LIST)
        print(text or "no unexpected changes")
        return 1 if text else 0
    elif action == "clear":
        if os.path.exists(LIST):
            os.remove(LIST)
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
