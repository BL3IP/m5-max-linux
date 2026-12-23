#!/usr/bin/python3
"""hwid: the factory identity of an Apple silicon Mac, as Linux sees it.

The boot loader copies Apple's factory data (serial numbers, sales region,
regulatory model) into the device tree and the DMI tables; the battery reports
its own. Values that identify one machine are hidden unless --show is given, so
that the output can be posted. Reading them needs root.

  hwid.py [--show]
"""
import argparse
import re
import sys
from pathlib import Path

DMI = "sys/class/dmi/id"
BATTERY = "sys/class/power_supply/macsmc-battery"

# name, path, identifies one machine
FIELDS = (
    ("model", "proc/device-tree/model", False),
    ("board", f"{DMI}/board_name", False),
    ("regulatory model", f"{DMI}/product_version", False),
    ("serial number (SrNm)", "proc/device-tree/serial-number", True),
    ("serial number in DMI", f"{DMI}/product_serial", True),
    ("logic board (MLB#)", f"{DMI}/board_serial", True),
    ("part number", "proc/device-tree/smbios/smbios/chassis/sku", True),
    ("battery (BATT)", f"{BATTERY}/serial_number", True),
    ("battery model", f"{BATTERY}/model_name", False),
    ("battery cycles", f"{BATTERY}/cycle_count", False),
)


def read(root: Path, path: str) -> str | None:
    """The text of a file without the device tree's closing NUL, or None."""
    try:
        return (root / path).read_text(errors="replace").strip("\0\n ") or None
    except OSError:
        return None


def region(part_number: str | None) -> str | None:
    """The sales region (Regn): "LL/A" in "MRX33LL/A" and in the custom order "Z1AU0001ALL/A"."""
    match = re.fullmatch(r"(?:Z\w{8}|\w*\d)([A-Z]{1,2}/[A-Z])", part_number or "")
    return match[1] if match else None


def identity(root: Path) -> list[tuple[str, str | None, bool]]:
    rows = [(name, read(root, path), private) for name, path, private in FIELDS]
    part = next(value for name, value, _ in rows if name == "part number")
    return rows + [("sales region (Regn)", region(part), False)]


def problems(rows: list[tuple[str, str | None, bool]]) -> list[str]:
    values = {name: value for name, value, _ in rows}
    found = [f"{name} is missing" for name, value in values.items() if value is None]
    tree, dmi = values["serial number (SrNm)"], values["serial number in DMI"]
    if tree and dmi and tree != dmi:
        found.append("the device tree and DMI name different serial numbers")
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description="Factory identity of an Apple silicon Mac")
    parser.add_argument("--show", action="store_true", help="print serial numbers in full")
    show = parser.parse_args().show
    rows = identity(Path("/"))
    for name, value, private in rows:
        hidden = private and value and not show
        print(f"{name:22} {f'present, {len(value)} characters' if hidden else value or '-'}")
    bad = problems(rows)
    print("\n".join(f"problem: {text}" for text in bad) or "all present, serial numbers agree")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
