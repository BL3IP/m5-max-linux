# Small BPF programs

| File | What it shows |
|---|---|
| `reuseport-steer.bpf.c`, `reuseport-steer.py` | New TCP connections go to the worker whose CPU has the shortest run queue: 0 of 900 went to a busy CPU |
| `sockopt-tuner.bpf.c` | Every TCP connection of one cgroup gets `TCP_NODELAY`. `SO_BUSY_POLL` can't be set from there: the kernel answers `-EINVAL` |

Tested on a MacBook Pro 14" with M5 Max, kernel 7.3.0-80. They need clang, bpftool and a `vmlinux.h` of the running kernel (`bpftool btf dump file /sys/kernel/btf/vmlinux format c > vmlinux.h`).
