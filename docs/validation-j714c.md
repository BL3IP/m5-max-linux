# J714c (MacBook Pro 14", M5 Max) — Linux validation

Results from one Mac17,7 (`apple,j714c` / `apple,t6050`, 18 CPUs, 128 GB, 2 TB) running Aurora Fedora Remix 45.
Each row says how it was tested. "Not tested" means exactly that; a probed driver is not counted as working.

## Build under test

| Item | Version |
|---|---|
| Installer | aurora-installer v0.2.0-beta.1 (macOS 27.2 stub) |
| macOS / system firmware | 27.2 (26B123), iBoot 20457.61.4 |
| Bootloader | aura 1.0.0b23 → U-Boot 2026.07-aurora → GRUB (BLS) |
| Kernel | 7.3.0-78.fc45.aurora.aarch64 (clang 23.1.6, 16K pages) |
| Mesa | 27.0.0-devel, Vulkan 1.4.370 |

## Results (2026-12-20)

| Area | Result | How it was tested |
|---|---|---|
| Boot / SMP | pass | All 18 CPUs online (2×6 M + 6 P); `apple-cpufreq`, `apple_idle` |
| CPU frequency | pass | M clusters up to 4380 MHz, P cluster up to 4608 MHz under load |
| Thermal / fans | **fail → fixed in testing** | SoC 94–108 °C with fans at minimum under an all-core load ([aurora-silicon/linux#7194](https://github.com/aurora-silicon/linux/issues/7194)); see [thermal.md](thermal.md) |
| GPU | pass | vkcube on "Apple M5 Max (G17C B1)", 3000 frames in 29.3 s (~102 fps), no GPU faults |
| Internal display | pass | eDP 3024×1964 |
| External display | not tested | Upstream reports partial support (aurora-silicon/linux#6443) |
| NVMe | pass | fio read-only: 11.0 GB/s sequential read, 285k IOPS 4K random read |
| Wi-Fi | pass | Wi-Fi 7 at 5 GHz, link 1201/1080 Mbit/s; iperf3 ~765 down / ~754 up Mbit/s |
| Bluetooth | probed | `hci0` present; no device paired yet |
| Keyboard / trackpad | pass | Used interactively |
| Audio | probed | Card `AppleJ714` present; playback not tested |
| Cameras | probed | `/dev/video0`, `/dev/video10`, `/dev/video11` present; capture not tested |
| Battery / AC / lid | pass | `macsmc` battery, AC and lid events report |
| Thunderbolt / USB4 | not tested | DROM read warnings in the log |
| Touch ID | not tested | |
| Suspend / resume | not tested | |
| SD card reader | not tested | Fix not yet on `main` upstream |

## Known log noise (not failures on their own)

- `apple-clpc ...: DT missing apple,power-key-id; falling back to PHPC`
- SPMI faults, PMP-report missing DT properties, SEP catacomb messages, Thunderbolt DROM read warnings
