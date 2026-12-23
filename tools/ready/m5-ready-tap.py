#!/usr/bin/python3
"""m5-ready-tap: a double tap of the trackpad's motor once the Mac can be reached and used.

  m5-ready-tap wait     wait until Tailscale is connected and the GPU is there, then tap twice
                        (one long buzz of five taps if that takes more than two minutes)
  m5-ready-tap tap [N]  tap N times now

For a Mac that starts without anybody looking at the screen. Needs the force-feedback interface of
hid-apple-mtp-haptic (Aurora Silicon's kernel).
"""
import fcntl
import glob
import json
import os
import struct
import subprocess
import sys
import time

FF_HAPTIC, EV_FF, PRESS = 0x4F, 0x15, 0x1006        # HID haptics page: "press"
EFFECT = struct.Struct("<HhHHHHHxxHHBxHHH20x")      # struct ff_effect with a struct ff_haptic_effect
EVIOCSFF, EVIOCRMFF = 0x40304580, 0x40044581
LIMIT = 120


def motor():
    """The input device whose motor plays haptic effects."""
    for path in glob.glob("/sys/class/input/event*/device/capabilities/ff"):
        with open(path, encoding="ascii") as f:
            bits = 0
            for word in f.read().split():
                bits = bits << 64 | int(word, 16)
        if bits >> FF_HAPTIC & 1:
            return "/dev/input/" + path.split("/")[4]
    raise SystemExit("no haptic motor found")


def tap(times, pause=0.18):
    fd = os.open(motor(), os.O_RDWR | os.O_CLOEXEC)
    try:
        effect = bytearray(EFFECT.pack(FF_HAPTIC, -1, 0, 0, 0, 0, 0, PRESS, 0, 0, 100, 0, 0))
        fcntl.ioctl(fd, EVIOCSFF, effect)
        number = struct.unpack_from("<h", effect, 2)[0]
        for _ in range(times):
            os.write(fd, struct.pack("<qqHHi", 0, 0, EV_FF, number, 1))
            time.sleep(pause)
        fcntl.ioctl(fd, EVIOCRMFF, number)
    finally:
        os.close(fd)


def missing():
    """What the Mac still waits for."""
    found = []
    if not glob.glob("/dev/dri/renderD*"):
        found.append("the GPU")
    try:
        out = subprocess.run(["tailscale", "status", "--json"], capture_output=True, text=True, timeout=10, check=False).stdout
        state = json.loads(out or "{}")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        state = {}
    if state.get("BackendState") != "Running" or not state.get("Self", {}).get("Online"):
        found.append("Tailscale")
    return found


def main(argv):
    if argv[1:2] == ["tap"]:
        tap(int(argv[2]) if len(argv) > 2 else 1)
        return 0
    if argv[1:] != ["wait"]:
        print(__doc__, file=sys.stderr)
        return 2
    start = time.monotonic()
    while waiting := missing():
        if time.monotonic() - start > LIMIT:
            print(f"<4>still waiting for {' and '.join(waiting)} after {LIMIT} s")
            tap(5, 0.08)
            return 1
        time.sleep(1)
    with open("/proc/uptime", encoding="ascii") as f:
        print(f"ready {float(f.read().split()[0]):.0f} s after the start of the kernel")
    tap(2)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
