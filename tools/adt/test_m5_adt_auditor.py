"""Tests for m5-adt-auditor.py with two small made-up trees: python3 -m unittest test_m5_adt_auditor"""
import importlib.util
import os
import struct
import unittest

spec = importlib.util.spec_from_file_location("auditor", os.path.join(os.path.dirname(__file__), "m5-adt-auditor.py"))
au = importlib.util.module_from_spec(spec)
spec.loader.exec_module(au)


def u32(*values, order="<"):
    return struct.pack(f"{order}{len(values)}I", *values)


def u64(*values):
    return struct.pack(f"<{len(values)}Q", *values)


def adt(name, props=None, *children):
    props = {"name": name.encode() + b"\0", **(props or {})}
    out = struct.pack("<II", len(props), len(children))
    for key, value in props.items():
        out += key.encode().ljust(32, b"\0") + u32(len(value)) + value + bytes(-len(value) % 4)
    return out + b"".join(children)


def dtb(tree):
    """tree = (name, props, children)"""
    strings, body = bytearray(), bytearray()

    def add(node):
        name, props, children = node
        body.extend(u32(1, order=">") + name.encode() + b"\0")
        body.extend(bytes(-len(body) % 4))
        for key, value in props.items():
            body.extend(u32(3, len(value), len(strings), order=">") + value + bytes(-len(value) % 4))
            strings.extend(key.encode() + b"\0")
        for child in children:
            add(child)
        body.extend(u32(2, order=">"))
    add(tree)
    body.extend(u32(9, order=">"))
    return u32(0xD00DFEED, 0, 40, 40 + len(body), order=">") + bytes(24) + bytes(body) + bytes(strings)


def power_entry(number, name, parent=0):
    return struct.pack("<IHH", 0, parent, 0) + bytes(18) + struct.pack("<H", number) + bytes(4) + name.encode().ljust(16, b"\0")


APPLE = adt("device-tree", {"#address-cells": u32(2), "#size-cells": u32(2)}, adt(
    "arm-io", {"#address-cells": u32(2), "#size-cells": u32(2), "ranges": u64(0, 0x200000000, 0x100000000)},
    adt("aic", {"device_type": b"interrupt-controller\0", "AAPL,phandle": u32(1), "reg": u64(0x1000, 0x1000)}),
    adt("pmgr", {"devices": power_entry(7, "UART", 0) + power_entry(8, "UART_V", 7), "reg": u64(0x2000, 0x1000)}),
    adt("dart-spi", {"reg": u64(0x3000, 0x1000)}, adt("mapper-spi", {"AAPL,phandle": u32(9), "reg": u32(4)})),
    adt("uart0", {"reg": u64(0x4000, 0x1000), "interrupt-parent": u32(1), "interrupts": u32(50), "clock-gates": u32(8)}),
    adt("spi0", {"reg": u64(0x5000, 0x1000), "interrupt-parent": u32(1), "interrupts": u32(60), "iommu-parent": u32(9)}),
    adt("secret", {"reg": u64(0x9000, 0x1000)})))


def linux(uart_irq=50, stream=4, label=b"uart\0", spi=0x205000100):
    be = lambda *v: u32(*v, order=">")
    reg = lambda a, s=0x1000: be(a >> 32, a & 0xFFFFFFFF, s)
    return dtb(("", {"#address-cells": be(2), "#size-cells": be(1), "interrupt-parent": be(1)}, [
        ("soc", {"#address-cells": be(2), "#size-cells": be(1), "ranges": b""}, [
            ("aic@1", {"phandle": be(1), "compatible": b"apple,aic3\0", "#interrupt-cells": be(3), "reg": reg(0x200001000)}, []),
            ("power@2", {"phandle": be(2), "#power-domain-cells": be(0), "label": label}, []),
            ("iommu@3", {"phandle": be(3), "#iommu-cells": be(1), "reg": reg(0x200003000)}, []),
            ("serial@4", {"reg": reg(0x200004000), "interrupts": be(0, uart_irq, 4), "power-domains": be(2)}, [])]),
        # a second bus with a window: 0 there is 0x200000000 for the CPU
        ("soc@2", {"#address-cells": be(1), "#size-cells": be(1), "ranges": be(0, 2, 0, 0x100000)}, [
            ("spi@5", {"reg": be(0x5100, 0x100), "iommus": be(3, stream), "interrupts": be(0, 60, 4), "status": b"okay\0"}, [])])]))


class Auditor(unittest.TestCase):
    def compare(self, **changes):
        apple, other = au.Adt(APPLE), au.Dtb(linux(**changes))
        rows = au.match(apple, other)
        return {n.path: t.path if t else None for n, _, t in rows}, list(au.differences(apple, other, rows))

    def test_devices_are_found_by_address_and_by_overlap(self):
        found, differences = self.compare()
        self.assertEqual(found["/arm-io/uart0"], "/soc/serial@4")
        self.assertEqual(found["/arm-io/spi0"], "/soc@2/spi@5")
        self.assertIsNone(found["/arm-io/secret"])
        self.assertEqual(differences, [])

    def test_wrong_interrupt(self):
        self.assertEqual(self.compare(uart_irq=51)[1],
                         [("interrupt", "/arm-io/uart0", "/soc/serial@4", "Linux waits for [51], Apple lists [50]")])

    def test_wrong_stream(self):
        (kind, node, _, what), = self.compare(stream=5)[1]
        self.assertEqual((kind, node), ("stream", "/arm-io/spi0"))
        self.assertIn("Linux 0x200003000 stream 5; Apple 0x200003000 stream 4", what)

    def test_a_vote_counts_for_its_parent_but_another_domain_does_not(self):
        self.assertEqual([d[0] for d in self.compare(label=b"spi\0")[1]], ["power"])

    def test_broken_input_is_refused(self):
        with self.assertRaises(ValueError):
            au.Dtb(bytes(64))


if __name__ == "__main__":
    unittest.main()
