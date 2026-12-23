#!/usr/bin/python3
"""Compare Apple's device tree (ADT) with the one that Linux uses.

  m5-adt-auditor.py report   ADT DTB              coverage, and differences in interrupts,
                                                  power domains and DMA protection (DART streams)
  m5-adt-auditor.py manifest ADT DTB [LIKE.txt]   a coverage list in the format of the kernel's
                                                  arch/arm64/boot/dts/apple/adt-coverage; targets of
                                                  LIKE.txt (a sister model) are taken over if they exist

On the Mac itself: ADT is /sys/firmware/apple/adt and DTB is /sys/firmware/fdt (as root).
An ADT holds serial numbers and keys: never publish the file. The output has none of them.
"""
import collections
import re
import struct
import sys

Node = collections.namedtuple("Node", "path props children parent")


# --- the two formats -------------------------------------------------------------------------

def parse_adt(data):
    """Apple's format: counts, then properties with 32-byte names, then the children."""
    def node(at, parent):
        count, kids = struct.unpack_from("<II", data, at)
        at, props = at + 8, {}
        for _ in range(count):
            name = data[at:at + 32].split(b"\0", 1)[0].decode()
            size = struct.unpack_from("<I", data, at + 32)[0] & 0x7FFFFFFF
            props[name] = data[at + 36:at + 36 + size]
            at += 36 + (size + 3 & ~3)
        name = text(props.get("name", b""))
        path = "" if parent is None else f"{parent.path}/{name}"
        me = Node(path, props, [], parent)
        for _ in range(kids):
            child, at = node(at, me)
            me.children.append(child)
        return me, at
    return node(0, None)[0]


def parse_dtb(data):
    magic, _, struct_at, strings_at = struct.unpack_from(">IIII", data)
    if magic != 0xD00DFEED:
        raise ValueError("not a compiled device tree")
    at, here, root = struct_at, None, None
    while True:
        token = struct.unpack_from(">I", data, at)[0]
        at += 4
        if token == 1:          # a node begins
            end = data.index(b"\0", at)
            name = data[at:end].decode()
            at = end + 4 & ~3
            new = Node("" if here is None else f"{here.path}/{name}", {}, [], here)
            if here is None:
                root = new
            else:
                here.children.append(new)
            here = new
        elif token == 2:        # it ends
            here = here.parent
        elif token == 3:        # a property
            size, name_at = struct.unpack_from(">II", data, at)
            end = data.index(b"\0", strings_at + name_at)
            here.props[data[strings_at + name_at:end].decode()] = data[at + 8:at + 8 + size]
            at += 8 + (size + 3 & ~3)
        elif token == 9:
            return root


def walk(node):
    yield node
    for child in node.children:
        yield from walk(child)


def text(raw):
    return raw.split(b"\0", 1)[0].decode(errors="replace")


def cells(raw, order="<"):
    return list(struct.unpack(f"{order}{len(raw) // 4}I", raw[:len(raw) // 4 * 4]))


# --- Apple's side ----------------------------------------------------------------------------

class Adt:
    def __init__(self, data):
        self.root = parse_adt(data)
        self.nodes = [n for n in walk(self.root) if n.path]
        self.by_handle = {cells(n.props["AAPL,phandle"])[0]: n for n in self.nodes if "AAPL,phandle" in n.props}
        self.power = self.power_devices()

    def number(self, node, name, default):
        raw = node.props.get(name)
        return cells(raw)[0] if raw and len(raw) >= 4 else default

    def regs(self, node):
        """[(address on the parent's bus, size)]"""
        parent, raw = node.parent, node.props.get("reg", b"")
        a, s = self.number(parent, "#address-cells", 2), self.number(parent, "#size-cells", 2)
        if a not in (1, 2) or s not in (0, 1, 2):
            return []
        step, found = 4 * (a + s), []
        for at in range(0, len(raw) - step + 1, step):
            value = cells(raw[at:at + step])
            found.append((sum(v << 32 * i for i, v in enumerate(value[:a])),
                          sum(v << 32 * i for i, v in enumerate(value[a:]))))
        return found

    def translate(self, node, address):
        """From the bus of a node to the CPU's address, or None if there is no window."""
        bus = node.parent
        while bus.path:
            raw = bus.props.get("ranges")
            if raw is None:
                return None
            child, size = (self.number(bus, f"#{k}-cells", 2) for k in ("address", "size"))
            up = self.number(bus.parent, "#address-cells", 2)
            step, new = 4 * (child + up + size), None
            for at in range(0, len(raw) - step + 1, step):
                value = cells(raw[at:at + step])
                low, high, length = (sum(v << 32 * i for i, v in enumerate(part)) for part in
                                     (value[:child], value[child:child + up], value[child + up:]))
                if low <= address < low + length:
                    new = address - low + high
                    break
            if new is None and raw:
                return None
            address, bus = address if new is None else new, bus.parent
        return address

    def windows(self, node):
        """[(address for the CPU, size)]"""
        found = ((self.translate(node, address), size) for address, size in self.regs(node))
        return [(address, size) for address, size in found if address]

    def physical(self, node):
        regs = self.regs(node)
        return self.translate(node, regs[0][0]) if regs else None

    def power_devices(self):
        """The power manager's table: {number: (name, parents)}. An entry has 48 bytes and ends with the name."""
        table = {}
        for node in self.nodes:
            raw = node.props.get("devices")
            if node.path != "/arm-io/pmgr" or not raw:
                continue
            for at in range(0, len(raw) - 47, 48):
                entry = raw[at:at + 48]
                name = text(entry[32:48])
                if re.fullmatch(r"[A-Za-z0-9_\-.]+", name):
                    table[struct.unpack_from("<H", entry, 26)[0]] = name, struct.unpack_from("<HH", entry, 4)
        return table

    def gates(self, node):
        """[{a power domain and everything above it}]. Many of Apple's entries are only votes for their parent."""
        def above(number, seen):
            if number in self.power and number not in seen:
                seen.add(number)
                for parent in self.power[number][1]:
                    above(parent, seen)
            return seen
        raw = node.props.get("clock-gates", b"") + node.props.get("power-gates", b"")
        return [(self.power[g][0], {plain(self.power[n][0]) for n in above(g, set())}) for g in cells(raw) if g in self.power]

    def interrupts(self, node):
        aic = next((n for n in self.nodes if n.props.get("device_type", b"").startswith(b"interrupt-controller")
                    and n.path.endswith("/aic")), None)
        parent = self.number(node, "interrupt-parent", None)
        if aic is None or parent != self.number(aic, "AAPL,phandle", -1):
            return None
        return set(cells(node.props.get("interrupts", b"")))

    def streams(self, node):
        """{(address of the DART, stream)}"""
        found = set()
        for handle in cells(node.props.get("iommu-parent", b"")):
            mapper = self.by_handle.get(handle)
            if mapper is not None and mapper.parent.path and "reg" in mapper.props:
                found.add((self.physical(mapper.parent), cells(mapper.props["reg"])[0]))
        return found


# --- the Linux side --------------------------------------------------------------------------

class Dtb:
    def __init__(self, data):
        self.root = parse_dtb(data)
        self.nodes = list(walk(self.root))
        self.paths = {n.path or "/": n for n in self.nodes}
        self.by_handle = {cells(n.props["phandle"], ">")[0]: n for n in self.nodes if "phandle" in n.props}
        self.at = collections.defaultdict(list)
        for node in self.nodes:
            for address, _ in self.windows(node):
                self.at[address].append(node)

    @staticmethod
    def on(node):
        while node is not None:
            if text(node.props.get("status", b"okay")) not in ("okay", "ok"):
                return False
            node = node.parent
        return True

    @staticmethod
    def shape(bus):
        """(#address-cells, #size-cells)"""
        return tuple(cells(bus.props.get(f"#{k}-cells", d), ">")[0]
                     for k, d in (("address", b"\0\0\0\2"), ("size", b"\0\0\0\1")))

    def windows(self, node):
        """[(address for the CPU, size)], through the "ranges" of every bus above the node."""
        bus, raw = node.parent, node.props.get("reg")
        if raw is None or bus is None:
            return []
        value, (a, s) = cells(raw, ">"), self.shape(bus)
        join = lambda part: sum(v << 32 * i for i, v in enumerate(reversed(part)))
        found = [(join(value[i:i + a]), join(value[i + a:i + a + s])) for i in range(0, len(value) - a - s + 1, a + s)]
        while bus.parent is not None and found:
            raw = bus.props.get("ranges")
            if raw is None:
                return []
            if raw:
                (a, s), up, value = self.shape(bus), self.shape(bus.parent)[0], cells(raw, ">")
                step = a + up + s
                maps = [(join(value[i:i + a]), join(value[i + a:i + a + up]), join(value[i + a + up:i + step]))
                        for i in range(0, len(value) - step + 1, step)]
                found = [(start - low + high, size) for start, size in found
                         for low, high, length in maps if low <= start < low + length]
            bus = bus.parent
        return found

    def references(self, node, name, cells_name):
        """The (node, arguments) pairs of a property such as iommus."""
        raw, found = cells(node.props.get(name, b""), ">"), []
        while raw:
            target = self.by_handle.get(raw[0])
            if target is None:
                break
            count = cells(target.props.get(cells_name, b"\0\0\0\0"), ">")[0]
            found.append((target, raw[1:1 + count]))
            raw = raw[1 + count:]
        return found

    def interrupts(self, node):
        """Interrupt numbers at Apple's controller, or None if another controller gets them."""
        up = node
        while up is not None and "interrupt-parent" not in up.props:
            up = up.parent
        aic = self.by_handle.get(cells(up.props["interrupt-parent"], ">")[0]) if up is not None else None
        lists = [(aic, cells(node.props.get("interrupts", b""), ">"))] if "interrupts" in node.props else []
        for target, args in self.references(node, "interrupts-extended", "#interrupt-cells"):
            lists.append((target, args))
        found = set()
        for controller, raw in lists:
            if controller is None or not any(c.endswith("aic3") or c.endswith("aic2") or c.endswith("aic")
                                             for c in controller.props["compatible"].decode().split("\0")):
                continue
            count = cells(controller.props["#interrupt-cells"], ">")[0]
            for at in range(0, len(raw) - count + 1, count):
                if raw[at] == 0:        # AIC_IRQ, not a CPU timer
                    found.add(raw[at + count - 2])
        return found

    def streams(self, node):
        return {(self.windows(dart)[0][0], args[0]) for dart, args in self.references(node, "iommus", "#iommu-cells")
                if self.windows(dart) and args}

    def power(self, node):
        return {text(domain.props.get("label", b"")) for domain, _ in
                self.references(node, "power-domains", "#power-domain-cells")} - {""}


# --- comparing -------------------------------------------------------------------------------

BIG = 64 << 20      # windows above this hold many devices: only their exact start counts


def match(adt, dtb):
    """[(ADT node, address, DT node or None)] for every device with registers. A device is the same
    if a register window starts at the same address, or else if two windows overlap."""
    linux = [(start, start + size, node) for node in dtb.nodes for start, size in dtb.windows(node) if 0 < size <= BIG]
    rows = []
    for node in adt.nodes:
        address, windows = adt.physical(node), adt.windows(node)
        if address is None or node.path == "/arm-io":
            continue
        order = lambda n: (not dtb.on(n), n.path.count("/"), n.path)
        found = sorted(dtb.at.get(address, []), key=order)
        for start, _ in windows:
            found = found or sorted(dtb.at.get(start, []), key=order)
        if not found:
            overlap = [(min(high, start + size) - max(low, start), n) for start, size in windows if 0 < size <= BIG
                       for low, high, n in linux if low < start + size and start < high]
            wires = adt.interrupts(node) or set()
            found = [n for _, n in sorted(overlap, key=lambda o: (not wires & dtb.interrupts(o[1]), -o[0], order(o[1])))]
        rows.append((node, address, found[0] if found else None))
    return rows


def plain(name):
    return re.sub(r"[^a-z0-9]", "", name.lower())


def differences(adt, dtb, rows):
    """Lines about devices that both trees have but describe differently."""
    for node, _, target in rows:
        if target is None or not dtb.on(target):
            continue
        apple, linux = adt.interrupts(node), dtb.interrupts(target)
        if apple is not None and linux - apple:
            yield "interrupt", node.path, target.path, f"Linux waits for {sorted(linux - apple)}, Apple lists {sorted(apple)}"
        apple, linux = adt.streams(node), dtb.streams(target)
        if apple and linux and not linux <= apple:
            show = lambda s: ", ".join(f"{d:#x} stream {i}" for d, i in sorted(s, key=str) if d) or "-"
            yield "stream", node.path, target.path, f"Linux {show(linux)}; Apple {show(apple)}"
        gates, linux = adt.gates(node), dtb.power(target)
        names = ", ".join(name for name, _ in gates)
        if gates and linux and not {plain(p) for p in linux} & set().union(*(chain for _, chain in gates)):
            yield "power", node.path, target.path, f"Linux {', '.join(sorted(linux))}; Apple {names}"
        elif gates and not dtb.references(target, "power-domains", "#power-domain-cells"):
            yield "no power domain", node.path, target.path, f"Apple {names}"


def report(adt, dtb):
    rows = match(adt, dtb)
    mapped = [r for r in rows if r[2] is not None]
    running = [r for r in mapped if dtb.on(r[2])]
    print(f"Apple's tree: {len(adt.nodes)} nodes, {len(rows)} of them with registers the CPU can reach")
    print(f"described for Linux: {len(mapped)} ({len(running)} enabled), missing: {len(rows) - len(mapped)}")
    print("\nMissing devices:")
    for node, address, target in rows:
        if target is None:
            print(f"  {address:#x} {node.path}  {text(node.props.get('compatible', b''))}")
    found = list(differences(adt, dtb, rows))
    checked = {"interrupts": sum(bool(dtb.interrupts(r[2])) for r in running),
               "DMA streams": sum(bool(dtb.streams(r[2])) for r in running),
               "power domains": sum(bool(dtb.power(r[2])) for r in running)}
    print("\nCompared: " + ", ".join(f"{n} with {k}" for k, n in checked.items()))
    print(f"Differences: {len(found)}")
    for kind, apple, linux, what in found:
        print(f"  {kind}: {apple} = {linux}: {what}")


def manifest(adt, dtb, like):
    """The kernel's coverage format. Without LIKE only addresses decide."""
    known = {}
    for line in like:
        m = re.fullmatch(r"(/\S+) (\S+) -> (.+)", line.strip())
        if m:
            known[m[1], m[2]] = m[3]
    print("# SPDX-License-Identifier: GPL-2.0-only")
    print("# Device name, address and DT path only; - means no usable reg address.")
    by_address = {n.path: t.path for n, _, t in match(adt, dtb) if t is not None}
    for path, address in entries(adt):
        target = known.get((path, address))
        if target is None or (target.startswith("/") and target not in dtb.paths):
            target = by_address.get(path, "MISSING")
        print(f"{path} {address} -> {target}")


def entries(adt):
    """(path, address) of every node; brothers of the same name get ~2, ~3 and so on."""
    seen, paths = collections.Counter(), {"": ""}
    for node in adt.nodes:
        path = f"{paths[node.parent.path]}/{node.path.rsplit('/', 1)[1]}"
        seen[path] += 1
        if seen[path] > 1:
            path += f"~{seen[path]}"
        paths[node.path] = path
        address, regs = adt.physical(node), adt.regs(node)
        if address is not None:
            yield path, f"{address:#x}"
        elif regs:
            yield path, f"{paths[node.parent.path]}@{regs[0][0]:#x}"
        else:
            yield path, "-"


def main(argv):
    if len(argv) < 4 or argv[1] not in ("report", "manifest"):
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[2], "rb") as a, open(argv[3], "rb") as d:
        adt, dtb = Adt(a.read()), Dtb(d.read())
    if argv[1] == "report":
        report(adt, dtb)
    else:
        with open(argv[4], encoding="ascii") if len(argv) > 4 else open("/dev/null", encoding="ascii") as like:
            manifest(adt, dtb, like.readlines())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
