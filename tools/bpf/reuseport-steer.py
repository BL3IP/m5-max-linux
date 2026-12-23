#!/usr/bin/python3
"""Test of reuseport-steer.bpf.c: python3 reuseport-steer.py <bpffs folder with steer, ports, workers, lookup_target>"""
from __future__ import annotations

import collections
import ctypes
import os
import select
import socket
import struct
import subprocess
import sys
import time

LIBC = ctypes.CDLL(None, use_errno=True)
SYS_BPF, MAP_UPDATE, OBJ_GET, LINK_CREATE, SK_LOOKUP = 280, 2, 7, 28, 36


def bpf(cmd: int, attr: bytes) -> int:
    buf = ctypes.create_string_buffer(attr.ljust(128, b"\0"), 128)
    result = LIBC.syscall(SYS_BPF, cmd, buf, 128)
    if result < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
    return result


def pinned(path: str) -> int:
    name = ctypes.create_string_buffer(path.encode())
    return bpf(OBJ_GET, struct.pack("QII", ctypes.addressof(name), 0, 0))


def update(map_fd: int, index: int, sock: socket.socket) -> None:
    key, value = ctypes.c_uint32(index), ctypes.c_uint64(sock.fileno())
    bpf(MAP_UPDATE, struct.pack("IIQQQ", map_fd, 0, ctypes.addressof(key), ctypes.addressof(value), 0))


def main(folder: str) -> int:
    workers = []
    port = 0
    for i in range(6):
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        s.bind(("127.0.0.1", port))
        s.listen(1024)
        port = s.getsockname()[1]
        update(pinned(f"{folder}/workers"), i, s)
        workers.append(s)
    workers[0].setsockopt(socket.SOL_SOCKET, 52, pinned(f"{folder}/steer"))     # SO_ATTACH_REUSEPORT_EBPF

    def spread(count: int = 300) -> list[int]:
        got: collections.Counter[int] = collections.Counter()
        clients = []
        for _ in range(count):
            clients.append(socket.create_connection(("127.0.0.1", port)))
            for s in select.select(workers, [], [], 1)[0]:
                s.accept()[0].close()
                got[workers.index(s)] += 1
        for c in clients:
            c.close()
        return [got[i] for i in range(6)]

    os.sched_setaffinity(0, {0})
    print("connections per worker on CPUs 12 to 17")
    print("  all idle:               ", spread())
    good = True
    for busy in ((12, 13, 14), (15, 16, 17), (12, 13, 14, 15, 16)):
        load = [subprocess.Popen(["taskset", "-c", str(c), "sh", "-c", "while :; do :; done"]) for c in busy for _ in range(2)]
        time.sleep(1)
        got = spread()
        for p in load:
            p.kill()
        wrong = sum(got[c - 12] for c in busy)
        good &= wrong <= 15
        print(f"  busy {str(busy):21}", got, f"to a busy CPU: {wrong}")

    target = socket.socket()
    target.bind(("127.0.0.1", 0))
    target.listen(64)
    update(pinned(f"{folder}/lookup_target"), 0, target)
    netns = os.open("/proc/self/ns/net", os.O_RDONLY)
    link = bpf(LINK_CREATE, struct.pack("IIII", pinned(f"{folder}/ports"), netns, SK_LOOKUP, 0))
    hits = 0
    for p in range(20000, 21000, 10):
        c = socket.create_connection(("127.0.0.1", p))
        a, _ = target.accept()
        hits += a.getsockname()[1] == p
    os.close(link)
    print(f"sk_lookup: {hits} of 100 ports from 20000 to 20990 end at one socket")
    try:
        socket.create_connection(("127.0.0.1", 20000), 1)
        good = False
    except OSError:
        print("sk_lookup: refused again after the program is gone")
    return 0 if good and hits == 100 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
