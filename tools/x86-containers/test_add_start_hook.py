import importlib.machinery
import importlib.util
import struct
from pathlib import Path

import pytest

loader = importlib.machinery.SourceFileLoader("add_start_hook", str(Path(__file__).with_name("add-start-hook")))
tool = importlib.util.module_from_spec(importlib.util.spec_from_loader("add_start_hook", loader))
loader.exec_module(tool)

LOAD, INTERP, NOTE, STACK = 1, 3, 4, 0x6474E551
X86_64, AARCH64 = 62, 183
HOOK = b"\0" * 8 + b"HOOKCODE"
GOOD = [(LOAD, 0, 0x100), (LOAD, 0x428570, 0x85CB8), (NOTE, 0x238, 0x24), (STACK, 0, 0)]


def program(kinds, machine=AARCH64):
    head = struct.pack(tool.EHDR, b"\x7fELF\x02\x01\x01", 3, machine, 1, 0x3B40, 64, 0, 0, 64, 56, len(kinds), 0, 0, 0)
    table = b"".join(struct.pack(tool.PHDR, kind, 5, 0, addr, addr, 0x100, size, 0x10000) for kind, addr, size in kinds)
    return (head + table).ljust(0x12345, b"q")


def test_the_kernel_loads_the_hook_behind_everything_else():
    out = tool.add_hook(program(GOOD), HOOK)
    note = struct.unpack_from(tool.PHDR, out, 64 + 2 * 56)
    assert note == (LOAD, 5, 0x20000, 0x4B0000, 0x4B0000, len(HOOK), len(HOOK), 0x10000)


def test_the_program_starts_in_the_hook_and_the_hook_finds_the_old_start():
    out = tool.add_hook(program(GOOD), HOOK)
    assert struct.unpack_from(tool.EHDR, out)[4] == 0x4B0008
    assert struct.unpack_from("<q", out, 0x20000)[0] == 0x3B40 - 0x4B0000
    assert out[0x20008:] == b"HOOKCODE"


def test_nothing_else_changes():
    before = program(GOOD)
    changed = [i for i, (a, b) in enumerate(zip(before, tool.add_hook(before, HOOK))) if a != b]
    entry, note = range(24, 32), range(64 + 2 * 56, 64 + 3 * 56)
    assert all(i in entry or i in note for i in changed)


@pytest.mark.parametrize("data", [
    program(GOOD, X86_64),
    program(GOOD + [(INTERP, 0, 1)]),
    program([(LOAD, 0, 0x100)]),
    b"#!/bin/sh\n".ljust(100),
], ids=["another processor", "needs a dynamic linker", "no header to spare", "a script"])
def test_refuses_what_it_cannot_handle(data):
    with pytest.raises(ValueError):
        tool.add_hook(data, HOOK)
