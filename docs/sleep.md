# J714c sleep: deep sleep, s2idle and what survives a wake

Kernel 7.3.0-80.fc45.aurora (linux 14684aee7579), macOS 27.2 stub, on the power adapter, lid open, logged out at the GNOME login screen. `/sys/power/mem_sleep` offers `s2idle [deep]`; deep sleep is the default.

Each cycle is `rtcwake -d rtc1 -m <mode> -s 20` (rtc1 is the PMU RTC; the SMC RTC, rtc0, has no wake alarm), then the checks in [`scripts/m5-sleep-cycles.sh`](../scripts/m5-sleep-cycles.sh):

- Wi-Fi associated again;
- USB device count back to its baseline;
- 256 MB O_DIRECT read from the NVMe;
- all 37 DARTs still bound, 0 failed systemd units;
- the internal panel turned on again through Mutter;
- Bluetooth still powered, the same sound cards;
- no new kernel errors.

The script runs detached (`systemd-run`) so a dropped SSH session cannot stop it, and it stops at the first failed check.

## Results

| Mode | Cycles held | Data |
|---|---|---|
| deep (`mem`) | **20 of 20** | [tsv](../data/sleep/j714c-deep-20x20s-20261221.tsv) |
| s2idle (`freeze`), Wake-on-WLAN `any` armed (the default on the adapter) | **0 of 6**: each ends within a second | [tsv](../data/sleep/j714c-s2idle-wowlan-any-20261221.tsv) |
| s2idle, Wake-on-WLAN off | 1 of 1 | |
| s2idle, `any` armed, wake disabled on the Wi-Fi function | 1 of 1 | |

**Deep sleep** comes back whole every time:

- Wi-Fi is associated when the first check runs.
- USB is re-enumerated within a second.
- NVMe reads at 7–11 GB/s.
- DARTs, units, panel, Bluetooth and sound are all as before.
- There are 0 new kernel errors.

The kernel's own timings, from the monotonic clock, which stops while asleep, over the 20 cycles:

| | Mean | Max |
|---|---:|---:|
| Resume: `Enabling non-boot CPUs` to `PM: suspend exit` | 37 ms | 46 ms |
| Whole cycle: `PM: suspend entry` to `PM: suspend exit` | 1170 ms | 1249 ms |

**s2idle** ends at once with `PM: Triggering wakeup from IRQ 231`, a `centauri_t6050` MSI of the N1 Wi-Fi/Bluetooth chip.

- **Cause:** on the power adapter, Aurora's `aurora-wake-for-network` arms Wake-on-WLAN, and the N1 driver offers only `any`, which wakes on ordinary traffic.
- **Upstream:** reported by the maintainers for the M5 Pro as [linux#7345](https://github.com/aurora-silicon/linux/issues/7345). This Mac's data is in [a comment there](https://github.com/aurora-silicon/linux/issues/7345#issuecomment-7925144308). The fix stops arming `any` for drivers without magic-packet wake: [fedora-aurora#1052](https://github.com/aurora-silicon/fedora-aurora/pull/1052).
- **Workaround until it lands:** `echo never | sudo tee /etc/aurora/wake-for-network`.
- **Deep sleep is not affected:** all 20 cycles above ran with `any` armed.

## Thunderbolt networking does not survive a deep sleep

A USB4 host-to-host cable to an x86 Linux laptop (Intel JHL9580 Barlow Ridge, `thunderbolt-net`) does not come back after one deep sleep. This is the problem tracked in [linux#2726](https://github.com/aurora-silicon/linux/issues/2726), which so far had only M4 data. What happens on the M5:

1. On wake the ACIO port restarts as a cold start (lane init action 0).
2. Phase 3 times out on the sideband (`Timeout for at_rt command response expired!!!. register=12`).
3. The driver cycles the port three times, 3 s apart, then logs `peer link still down after 3 port restarts, leaving the port alone`.
4. Rebooting the M5 does not bring the link back, and neither does resetting the laptop's host router (driver unbind/bind): the M5 still gets no sideband answer. The laptop's lane adapters sit in CLd (link down).

Seen again on 2026-12-22, with two more findings:

- **It disturbs the other computer.** After a restart, on 7.3.0-80 as on `main`, the M5 starts the link again every 16 to 18 s without end. Each try logs PCIe AER errors on the laptop's Thunderbolt bridges, 50 to 80 lines a minute. The day before, that went on for 15 hours and the laptop then froze. Whether the errors caused the freeze isn't proven.
- **What stops it:** switch off that port on the M5 until its next restart, with `echo 2a1ac0000.acio | sudo tee /sys/bus/platform/drivers/thunderbolt-apple-acio/unbind`. The link itself came back after a restart of the laptop.

If you connect an M5 to another computer over Thunderbolt, unplug the cable before a deep sleep.

## Panel power-on noise

Each time the internal panel powers on, with or without a sleep, the DCP logs 5 to 13 `AFK[ep:..]: unable to match service ...` errors. The services are the DP ones: `AppleDCPDPTXPowerController`, `DCPDPDevice`, `AppleDCPAgileCDIDPDisplay`, `DCPAVSimpleVideoInterface` and others. The driver already logs `AppleDCPDPTXController` at debug level, so these look like the same case. The panel itself comes on every time.

After a deep sleep only, it also logs `unmap buffer 3 address mismatch memdesc.dva:1ffffd60000 dva:1000001ff` once.

The sleep script counts these errors in a column of their own (`dpms_err`) rather than failing on them.

## Not tested yet

- Battery drain while asleep (needs the adapter unplugged).
- Lid-close sleep.
- Sleep with an external display or USB devices attached.
- Long soaks.
