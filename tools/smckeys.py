#!/usr/bin/python3
"""List the keys of an Apple SMC and find sensors that Linux doesn't show yet.

Needs root and a kernel whose macsmc-hwmon has the debugfs file "keys"
(aurora-silicon/linux since 7.3.0-88). It only reads.

  smckeys.py                 counts per type, and the sensor keys missing in hwmon
  smckeys.py KEY [KEY ...]   type, size, flags and value of single keys
"""
from __future__ import annotations

import collections
import glob
import re
import sys
from typing import NamedTuple

KEYS = "/sys/kernel/debug/macsmc-hwmon/keys"
# First letter of a sensor key: temperature, power, voltage, current, fan
SENSORS = {"T": "temperature", "P": "power", "V": "voltage", "I": "current", "F": "fan"}


class Key(NamedTuple):
    type: str
    size: int
    flags: int
    value: str | None


def parse(text: str) -> dict[str, Key]:
    """The kernel prints: index key type size flags [value], floats times 1000."""
    keys = {}
    for line in text.splitlines():
        m = re.match(r" *\d+ (.{4}) (.{4}) +(\d+) ([0-9a-f]+)(?: (-?\d+))?$", line)
        if m:
            value = m[5]
            if value and m[2].strip() == "flt":
                value = f"{int(value) / 1000:g}"
            keys[m[1]] = Key(m[2].strip(), int(m[3]), int(m[4], 16), value)
    return keys


def shown_by_hwmon() -> set[str]:
    labels = set()
    for path in glob.glob("/sys/class/hwmon/hwmon*/*_label"):
        with open(path, encoding="utf-8") as f:
            labels.add(f.read().strip())
    return labels


def main(argv: list[str]) -> int:
    with open(KEYS, encoding="latin-1") as f:
        text = f.read()
    keys = parse(text)
    announced = keys["#KEY"].value if "#KEY" in keys else "?"
    if argv[1:]:
        for name in argv[1:]:
            print(name, *(keys[name] if name in keys else ("not in this SMC",)))
        return 0
    print(f"{len(keys)} keys read, the SMC announces {announced}")
    for kind, n in collections.Counter(k.type for k in keys.values()).most_common():
        print(f"  {kind:5} {n}")
    labels = shown_by_hwmon()
    for letter, what in SENSORS.items():
        have = {n for n, k in keys.items() if n[0] == letter and k.type in ("flt", "ioft")}
        missing = sorted(have - labels)
        print(f"{what}: {len(have)} keys, {len(have & labels)} by name in hwmon, {len(missing)} not")
        for name in missing:
            print(f"  {name} {keys[name].value}")
    return 0 if str(len(keys)) == announced else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
