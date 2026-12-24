#!/usr/bin/python3
"""m5-events: write down two things at the moment they happen.

  Throttling    the kernel slows the CPUs down because the chip is hot: which cluster, how far,
                and all sensors at that moment (journal field SENSORS)
  Boot files    something changes /boot, the EFI partition, /etc/systemd or the firmware from
                macOS: which file, and which program did it

  m5-events daemon    for the systemd service, and before it "m5-events watch"
  m5-events list      file changes since the last "clear" that no update tool made
  m5-events clear     forget them

It sleeps until the kernel reports something. Written for a MacBook Pro with an M5 Max, but it
only uses standard kernel interfaces: thermal events over netlink and fanotify.
"""
import collections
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

    def __init__(self, folder, fd=None):
        folder = os.path.realpath(folder)
        self.whole = os.path.ismount(folder)
        self.root = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        self.fd = fd
        if fd is None:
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
    """Names of processes that ended before we looked, from exited.bpf.c. Optional.

    The kernel writes every end into a ring buffer, in order. It wakes us only when that is half
    full; otherwise we read it when a name is needed."""

    KEEP = 4096

    def __init__(self, path="/sys/fs/bpf/m5-events/exited"):
        self.seen, self.ring = collections.OrderedDict(), None
        try:
            self.bpf = ctypes.CDLL("libbpf.so.1")
        except OSError:
            return
        fd = self.bpf.bpf_obj_get(path.encode())
        if fd < 0:
            return
        self.bpf.ring_buffer__new.restype = ctypes.c_void_p
        self.callback = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t)(self.record)
        self.ring = ctypes.c_void_p(self.bpf.ring_buffer__new(fd, self.callback, None, None))

    def fileno(self):
        return self.bpf.ring_buffer__epoll_fd(self.ring)

    def record(self, _context, data, size):
        pid, *names = struct.unpack("<I" + "16s" * 8, ctypes.string_at(data, size))
        self.seen.pop(pid, None)    # a number that is used again moves to the end
        self.seen[pid] = [n.split(b"\0", 1)[0].decode(errors="replace") for n in names if n[0]]
        if len(self.seen) > self.KEEP:
            self.seen.popitem(last=False)
        return 0

    def read(self):
        if self.ring:
            self.bpf.ring_buffer__consume(self.ring)

    def names(self, pid):
        self.read()
        return self.seen.get(pid, [])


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


def watch():
    """fanotify wants CAP_SYS_ADMIN to set the watches up, but not to read them. So this short step has it,
    and the daemon gets the open watches from systemd."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s:
        s.connect(os.environ["NOTIFY_SOCKET"].replace("@", "\0", 1))
        for folder in filter(os.path.isdir, WATCHED):
            s.send(f"FDSTOREREMOVE=1\nFDNAME={folder}".encode())        # of the last start
            socket.send_fds(s, [f"FDSTORE=1\nFDPOLL=0\nFDNAME={folder}".encode()], [Files(folder).fd])
        done, ours = os.pipe()
        socket.send_fds(s, [b"BARRIER=1"], [ours])
        os.close(ours)
        os.read(done, 1)        # until systemd has read all of it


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
    if exited.ring:
        sources.append(exited)
    names = os.environ.get("LISTEN_FDNAMES", "").split(":")
    sources += [Files(folder, 3 + names.index(folder)) for folder in WATCHED if folder in names]
    journal("watching for throttling and for changes of the boot files", 6)
    while True:
        for source in select.select(sources, [], [])[0]:
            if source is thermal:
                for command, found in thermal.events():
                    if command == EVENT_CDEV:
                        number, level = (struct.unpack("<I", found[a])[0] for a in (ATTR_CDEV_ID, ATTR_CDEV_STATE))
                        base = f"/sys/class/thermal/cooling_device{number}"
                        throttle.step(number, level, read(f"{base}/type"), read(f"{base}/max_state"))
            elif source is exited:
                exited.read()
            else:
                for what, path, pid in source.events():
                    report_file(what, path, pid, lineage(pid, exited))


def main(argv):
    action = argv[1] if len(argv) == 2 else ""
    if action == "daemon":
        daemon()
    elif action == "watch":
        watch()
        return 0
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
