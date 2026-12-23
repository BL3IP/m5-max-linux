#!/usr/bin/env python3
"""Check that this start used exactly the Stage 1 and the LocalPolicy that are on the SSD.

macOS signs a LocalPolicy for every installed system. For a Mac that starts Linux it
names the custom boot object (aura or m1n1 Stage 1). This compares every link:

  Stage 1 image -> its manifest -> LocalPolicy -> iBoot's record of this start -> Secure Enclave

It needs root, `apfuse` (package aurora-stub-tools) and aura as Stage 1 and 2. The partitions
are only opened through read-only loop devices, and no hash is printed: they identify the Mac.
The signature of the LocalPolicy isn't checked here, iBoot does that at every start.
"""
from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import NamedTuple

RECORD = Path("/proc/device-tree/chosen/aurora,boot-security")
ENCLAVE_DIGEST = "diag/local_policy_digest"
ISCPREBOOT_TYPE = "69646961-6700-11aa-aa11-00306543ecac"


class Tlv(NamedTuple):
    tag: int
    start: int
    body: int
    end: int


def children(data: bytes, start: int, end: int) -> Iterator[Tlv]:
    """The DER elements between two offsets."""
    while start < end:
        tag, at = data[start], start + 1
        if tag & 0x1F == 0x1F:  # a long tag: Apple uses the four letters of the name
            while data[at] & 0x80:
                at += 1
            at += 1
        length, at = data[at], at + 1
        if length & 0x80:
            size = length & 0x7F
            length, at = int.from_bytes(data[at : at + size], "big"), at + size
        if at + length > end:
            raise ValueError("damaged DER data")
        yield Tlv(tag, start, at, at + length)
        start = at + length


def split_img4(data: bytes) -> tuple[bytes, bytes]:
    """The image (IM4P) and the manifest (IM4M) of an IMG4 file."""
    outer = next(children(data, 0, len(data)))
    parts = list(children(data, outer.body, outer.end))
    if data[parts[0].body : parts[0].end] != b"IMG4":
        raise ValueError("not an IMG4 file")
    manifest = next(p for p in parts if p.tag == 0xA0)
    return data[parts[1].start : parts[1].end], data[manifest.body : manifest.end]


def properties(manifest: bytes) -> dict[str, bytes]:
    """The values of a manifest, such as {"MANP/coih": ..., "lpol/DGST": ...}."""
    found: dict[str, bytes] = {}

    def walk(start: int, end: int, parent: str) -> None:
        parts = list(children(manifest, start, end))
        if len(parts) == 2 and parts[0].tag == 0x16 and parts[0].end - parts[0].body == 4:
            name = manifest[parts[0].body : parts[0].end].decode("ascii")
            if not parts[1].tag & 0x20:
                found[f"{parent}/{name}"] = manifest[parts[1].body : parts[1].end]
                return
            parent = name
        for part in parts:
            if part.tag & 0x20:
                walk(part.body, part.end, parent)

    walk(0, len(manifest), "")
    return found


def check(stage1: bytes, policy: bytes, record: dict[str, bytes], enclave: bytes) -> list[tuple[str, bool]]:
    """Every link of the chain and whether it holds. `record` is what iBoot passed on."""
    digest = lambda data: hashlib.sha384(data).digest()  # noqa: E731
    image, manifest = split_img4(stage1)
    policy_image, policy_manifest = split_img4(policy)
    inner, outer = properties(manifest), properties(policy_manifest)
    same = lambda a, b: a is not None and a == b  # noqa: E731
    return [
        ("the Stage 1 image is the one in its manifest", same(inner.get("fuos/DGST"), digest(image))),
        ("the LocalPolicy names this manifest", same(outer.get("MANP/coih"), digest(manifest))),
        ("the LocalPolicy's own image is unchanged", same(outer.get("lpol/DGST"), digest(policy_image))),
        ("iBoot started this Stage 1", same(record.get("lp-coih"), digest(manifest))),
        ("iBoot used this LocalPolicy's firmware set", same(outer.get("MANP/nsih"), record.get("lp-nsih"))),
        ("iBoot started that firmware set", same(record.get("lp-nsih"), record.get("boot-manifest-hash"))),
        ("replay protection: LocalPolicy and iBoot agree", same(outer.get("MANP/lpnh"), record.get("lp-lpnh"))),
        ("replay protection: LocalPolicy and Secure Enclave agree", same(outer.get("MANP/lpnh"), enclave)),
        ("recovery policy: LocalPolicy and iBoot agree", same(outer.get("MANP/rpnh"), record.get("lp-rpnh"))),
    ]


def run(*command: str) -> bytes:
    return subprocess.run(command, capture_output=True, check=True).stdout


class Container:
    """An APFS partition behind a read-only loop device."""

    def __init__(self, partition: str) -> None:
        self.partition = partition

    def __enter__(self) -> Container:
        self.device = run("losetup", "-r", "-f", "--show", self.partition).decode().strip()
        return self

    def __exit__(self, *_: object) -> None:
        run("losetup", "-d", self.device)

    def slots(self, role: str | None = None) -> list[str]:
        text = run("apfuse", "info", self.device).decode()
        volumes = re.findall(r"^volume slot (\d+):.*?^  role +(\w+)", text, re.M | re.S)
        return [slot for slot, name in volumes if role in (None, name)]

    def files(self, slot: str) -> list[str]:
        listing = run("apfuse", "walk", "--no-content", "--no-xattrs", f"--volume={slot}", self.device)
        return [line.split("\t")[0] for line in listing.decode().splitlines()]

    def read(self, slot: str, path: str) -> bytes:
        return run("apfuse", "cat", f"--volume={slot}", path, self.device)


def find(partitions: list[str], role: str | None, pattern: str) -> bytes:
    """The one file whose path matches."""
    for partition in partitions:
        with Container(partition) as container:
            for slot in container.slots(role):
                for path in container.files(slot):
                    if re.search(pattern, path, re.I):
                        return container.read(slot, path)
    raise SystemExit(f"not found on {', '.join(partitions)}: the file for this start")


def main() -> int:
    if not RECORD.is_dir():
        raise SystemExit("no boot record from iBoot: Stage 1 and 2 have to be a recent aura")
    record = {p.name.removeprefix("apple,"): p.read_bytes() for p in RECORD.glob("apple,*")}
    enclave_file = next(Path("/sys/devices/platform").glob(f"soc@*/*.sep/{ENCLAVE_DIGEST}"))
    enclave = bytes.fromhex(enclave_file.read_text())

    disks = json.loads(run("lsblk", "-J", "-p", "-l", "-o", "NAME,FSTYPE,PARTTYPE"))["blockdevices"]
    apfs = [d for d in disks if d["fstype"] == "apfs"]
    policies = [d["name"] for d in apfs if d["parttype"] == ISCPREBOOT_TYPE]
    systems = [d["name"] for d in apfs if d["parttype"] != ISCPREBOOT_TYPE]

    stage1 = find(systems, "preboot", rf"kernelcache\.custom\.{record['lp-coih'].hex()}$")
    # The LocalPolicy with this Stage 1: the folder that has the manifest iBoot recorded.
    results = None
    for partition in policies:
        with Container(partition) as container:
            for slot in container.slots():
                for path in container.files(slot):
                    if not re.search(r"/LocalPolicy/[0-9a-f]+\.img4$", path, re.I):
                        continue
                    policy = container.read(slot, path)
                    if properties(split_img4(policy)[1]).get("MANP/coih") == record["lp-coih"]:
                        results = check(stage1, policy, record, enclave)
    if results is None:
        raise SystemExit("no LocalPolicy names the Stage 1 of this start")
    for name, good in results:
        print(f"{'ok  ' if good else 'FAIL'}  {name}")
    return 0 if all(good for _, good in results) else 1


if __name__ == "__main__":
    sys.exit(main())
