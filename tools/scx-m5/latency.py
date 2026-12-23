#!/usr/bin/python3
"""Wake-up delay of threads that use the GPU or a video engine, beside busy loops.

Each worker calls a driver, computes for 1 ms and sleeps for 4 ms, as a renderer
at 200 frames per second would. The busy loops are started here too, so that
they run for the whole measurement.

  latency.py DEVICE WORKERS SECONDS BUSY_LOOPS [FIRST_FAST_CPU]
"""
import ctypes
import fcntl
import multiprocessing
import os
import sys
import time

CALLS = {"dri": 0xC0406400, "video": 0x80685600}    # DRM_IOCTL_VERSION, VIDIOC_QUERYCAP


def spin(end: float) -> None:
    while time.time() < end:
        pass


def worker(device: str, start: float, end: float, first_fast: int, out) -> None:
    call = CALLS["dri" if "/dri/" in device else "video"]
    handle, buffer = os.open(device, os.O_RDWR), bytearray(256)
    cpu = ctypes.CDLL(None).sched_getcpu
    late, fast = [], 0
    time.sleep(max(0.0, start - time.time()))
    while time.time() < end:
        try:
            fcntl.ioctl(handle, call, buffer)
        except OSError:
            pass            # the call counts, not its result
        done = time.perf_counter() + 0.001
        while time.perf_counter() < done:
            pass
        fast += cpu() >= first_fast
        before = time.perf_counter()
        time.sleep(0.004)
        late.append((time.perf_counter() - before - 0.004) * 1e6)
    out.put((late, fast))


def main() -> None:
    device, workers, seconds, loops = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), int(sys.argv[4])
    first_fast = int(sys.argv[5]) if len(sys.argv) > 5 else 12
    multiprocessing.set_start_method("fork")
    start = time.time() + 1
    out = multiprocessing.Queue()
    busy = [multiprocessing.Process(target=spin, args=(start + seconds,)) for _ in range(loops)]
    ours = [multiprocessing.Process(target=worker, args=(device, start, start + seconds, first_fast, out)) for _ in range(workers)]
    for process in busy + ours:
        process.start()
    results = [out.get() for _ in ours]
    for process in busy + ours:
        process.join()
    late = sorted(value for values, _ in results for value in values)
    fast = sum(count for _, count in results)
    print(f"{workers} workers, {loops} busy loops: late by {late[len(late) // 2]:.0f} us (median), "
          f"{late[len(late) * 99 // 100]:.0f} us (99%), {late[-1]:.0f} us (worst); "
          f"{fast * 100 // len(late)}% on fast cores, {len(late) / workers / seconds:.0f} frames/s each")


if __name__ == "__main__":
    main()
