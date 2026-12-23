# Settings for the M5 Max

`sudo ./install.sh` installs them, `./check.sh` compares the running system with them, `sudo ./install.sh remove` takes them away (the old values are back after a restart). All of them survive a restart.

Measured on a MacBook Pro 14" (J714c), Aurora Fedora Remix 45, kernel 7.3.0-80:

| File | What it changes | Effect |
|---|---|---|
| `m5-mm.conf`, `m5-shm.service` | Huge pages for shared memory (`/dev/shm`, memfd) | Filling 256 MB takes 6–10 ms instead of 17–28 ms, with 8 page faults instead of 16,384 |
| `m5-mm.conf` | Huge pages at once for programs that ask, in the background for others | 512 MB: 13–16 ms instead of 30–42 ms |
| `m5-mm.conf` | Kernel background work only on the 12 M cores | Worst wake-up on the P cores beside disk writes: median 446 µs instead of 594 µs (20 runs each, 1.1% chance of luck) |
| `m5-cpufreq.conf` | A thread that stays busy for 0.25 ms gets the full clock at once (`busy_boost_us`) | After light work a thread reaches 90% of full speed in 4–8 ms instead of 140–155 ms. Speedometer 3.1 in Chromium: about 51 instead of 29 points, for 16% more energy per run. Idle and 1080p video use the same power as before |
| `btrfs-scrub-root.timer` | Reads the whole root file system once a month and checks its checksums, only on mains power and with low priority | Bad blocks show up while a backup still exists. 78.7 GB took 10 s and found no errors |
| `m5-limits.conf`, `99-m5-realtime.conf` | Programs may lock all their memory and use real-time priority up to 85 | PipeWire at 32 samples (0.67 ms) for 62 s beside 18 busy CPUs: no dropout |
| `60-ioschedulers.rules` | No I/O scheduler for the SSD, `bfq` for external disks and cards | – |
| `60-ioschedulers.rules` | 2 MB read-ahead for the SSD | No difference for files: btrfs always uses 4 MB of its own. It is for raw reads and ext4 |
| `zram-generator.conf` | 32 GB of compressed swap with zstd instead of 8 GB with lzo-rle | Packs a test program 7.5 : 1 instead of 3.6 : 1; reading its 1.7 GB back takes 0.92 instead of 0.56 s |
| `m5-oom.conf` | When memory runs out, Tailscale, the network, logins, the speaker guard and m5-sentinel go last | 134 of 138 programs are ahead of them |
| `99-m5-tuning.conf` | Constants in unprivileged BPF programs are blinded; programs may only trace their own children | – |
| `99-m5-tuning.conf` | `vm.page-cluster=0` | No difference here: zram reads single pages anyway |

Raw output: [data](../../data/functional/j714c-tuning-20261223.txt), [clock](../../data/functional/j714c-clock-ramp-20261223.txt).

The CPU mask is for the M5 Max, so the installer stops on other chips. `memlock` without a limit lets every program of yours lock as much memory as it likes.

## Write protection for macOS

`sudo ./protect-macos.sh` makes the partitions of macOS and its recovery system read-only for Linux, now and after every start. A wrong `dd` or `mkfs` on one of them then fails with "Operation not permitted". Two partitions stay writeable on purpose: iBootSystemContainer, where the Secure Enclave driver keeps its records, and the small container that starts Linux. Root can still write to the whole disk, so this guards against mistakes, not against attackers.
