# Settings for the M5 Max

`sudo ./install.sh` installs them, `./check.sh` compares the running system with them, `sudo ./install.sh remove` takes them away (the old values are back after a restart). All of them survive a restart.

Measured on a MacBook Pro 14" (J714c), Aurora Fedora Remix 45, kernel 7.3.0-80:

| File | What it changes | Effect |
|---|---|---|
| `m5-mm.conf`, `m5-shm.service` | Huge pages for shared memory (`/dev/shm`, memfd) | Filling 256 MB takes 6–10 ms instead of 17–28 ms, with 8 page faults instead of 16,384 |
| `m5-mm.conf` | Huge pages at once for programs that ask, in the background for others | 512 MB: 13–16 ms instead of 30–42 ms |
| `m5-mm.conf` | Kernel background work only on the 12 M cores | Worst wake-up on the P cores beside disk writes: median 446 µs instead of 594 µs (20 runs each, 1.1% chance of luck) |
| `m5-limits.conf`, `99-m5-realtime.conf` | Programs may lock all their memory and use real-time priority up to 85 | PipeWire at 32 samples (0.67 ms) for 62 s beside 18 busy CPUs: no dropout |
| `60-ioschedulers.rules` | No I/O scheduler for the SSD, `bfq` for external disks and cards | – |
| `99-m5-tuning.conf` | Constants in unprivileged BPF programs are blinded; programs may only trace their own children | – |
| `99-m5-tuning.conf` | `vm.page-cluster=0` | No difference here: zram reads single pages anyway |

Raw output: [data](../../data/functional/j714c-tuning-20261223.txt).

The CPU mask is for the M5 Max, so the installer stops on other chips. `memlock` without a limit lets every program of yours lock as much memory as it likes.
