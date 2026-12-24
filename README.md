# m5-max-linux

Linux bring-up, validation and fixes for the **14" MacBook Pro with M5 Max** (Mac17,7, board `J714c`, SoC `T6050`).

The machine runs [Aurora Silicon](https://github.com/aurora-silicon)'s stack (aura → U-Boot → GRUB → Linux). This repo collects what I built and measured on top of it:
- a reproducible build host and kernel pipeline;
- a safe way to try device-tree changes on real hardware;
- test results with raw data.

Fixes go upstream to [aurora-silicon/linux](https://github.com/aurora-silicon/linux); this repo keeps the tooling and the evidence.

## Status

| Area | State | Details |
|---|---|---|
| Boot, all 18 CPUs, cpufreq/idle | ✅ works | [docs/validation-j714c.md](docs/validation-j714c.md) |
| GPU (Vulkan 1.4), internal display, NVMe, Wi-Fi 7, keyboard/trackpad | ✅ works | same |
| CPU thermal: fans under sustained CPU load | ✅ fixed in Aurora main by [PR #7262](https://github.com/aurora-silicon/linux/pull/7262), verified here: 63.7 W sustained instead of 45.6 W ([issue #7194](https://github.com/aurora-silicon/linux/issues/7194)); not in package kernel 80 yet | [docs/thermal.md](docs/thermal.md) |
| Sleep | ✅ deep sleep 20 of 20 cycles: Wi-Fi, USB, NVMe, DARTs, panel, Bluetooth and sound all come back; resume 37 ms. ⚠️ s2idle ends at once on the adapter because Wake-on-WLAN `any` is armed ([linux#7345](https://github.com/aurora-silicon/linux/issues/7345), fix in [fedora-aurora#1052](https://github.com/aurora-silicon/fedora-aurora/pull/1052)). ⚠️ Thunderbolt networking does not come back after a deep sleep ([linux#2726](https://github.com/aurora-silicon/linux/issues/2726)) | [docs/sleep.md](docs/sleep.md) |
| External display, Thunderbolt devices, audio playback, Touch ID | not tested yet | |
| Crash dumps (kdump) | ✅ works with the crash-kernel fix [linux#7330](https://github.com/aurora-silicon/linux/pull/7330) (merged) and `CRASH_DUMP` ([fedora-aurora#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027)): vmcore saved 2 of 2 times, back by itself in 32–36 s. Neither is in a package kernel yet; the 7.3.0-81 test package (`CRASH_DUMP` on) boots with kdump active. Without the fix, the crash kernel hangs on the DART of a powered-down USB-C display processor ([linux#7326](https://github.com/aurora-silicon/linux/issues/7326)) | [docs/kdump.md](docs/kdump.md) |
| Feature coverage against my 449-block bring-up spec | Judged by each block's own success criteria: 98 proven part by part with saved raw output, 16 not possible here. Open: 116 partly proven, 33 to build or test over SSH, 67 waiting on a merge or a package, 56 need someone at the Mac, 63 need cables or devices | [docs/coverage.md](docs/coverage.md) |
| Kernel config: Fedora package vs `aurora_defconfig` (KASLR, MGLRU, sched_ext, crash dump) | +12 audit checks, no regressions, no measurable cost; reported in [fedora-aurora#1026](https://github.com/aurora-silicon/fedora-aurora/issues/1026), fix in [#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027) | [docs/kernel-config.md](docs/kernel-config.md) |
| NVMe, video decode/encode (AVD/AVE), JPEG and ProRes engines, GPU (Vulkan/GL/OpenCL, llama.cpp), Neural Engine | ✅ 9 GB/s read; every AVD frame bit-exact (H.264/HEVC/VP9/AV1, 8+10-bit); AVE limited to 2 encode sessions; ProRes decode exact, all six profiles encode; JPEG decode 816 fps with the STREAMOFF fix ([linux#7243](https://github.com/aurora-silicon/linux/pull/7243)) for the DART fault in [linux#7238](https://github.com/aurora-silicon/linux/issues/7238); vkmark 31112, 16 TFLOPS fp32; full Vulkan CTS 1.4.7.1 (3.2M cases) with no hang, 4 new bugs filed ([mesa#3432](https://github.com/aurora-silicon/mesa/issues/3432)–[#3435](https://github.com/aurora-silicon/mesa/issues/3435)); ANE runs six `vane` models byte-identical to its simulator, Qwen2.5-0.5B-Instruct at 41–45 tok/s and all 57 programs of Kokoro-82M bit-exact, with a fix for load timeouts in [linux#7437](https://github.com/aurora-silicon/linux/pull/7437) | [docs/functional-tests.md](docs/functional-tests.md) |

## Layout

| Path | What |
|---|---|
| `scripts/setup_m5_host.sh` | Idempotent Fedora x86_64 build-host setup: aarch64 GCC/LLVM, Rust, bindgen, libimobiledevice/idevicerestore, kpatch, sources |
| `scripts/build_aurora.sh` | Build aura (stage 1, stage 2, dev) and an Aurora kernel + DTB from source, with a SHA-256 manifest |
| `scripts/m5dev_kernel.sh` | Build a kernel from the target's own running config and stage it as a **non-default, one-shot** GRUB entry; the installed kernel stays the fallback |
| `scripts/m5_dtb_trial.sh` | Try a modified board DTB through Aurora's **aura-try** Stage 2 trial, which falls back automatically if the boot fails; `restore` undoes it |
| `scripts/m5-upstream-export.sh` | Turn a branch into a checked patch series (checkpatch, sign-off, rustfmt, bindings, recipients, applies to the base again), and an audit into [a table](docs/capabilities.md) |
| `tools/bootpolicy.py` | Check that this start used exactly the Stage 1 and the LocalPolicy on the SSD: image, manifest, iBoot's record and the Secure Enclave's replay value. Only reads |
| `scripts/m5-bisect-ci.py` | Build a kernel or Mesa, try it once on the Mac, find the commit that broke something; also a nightly check that a list of branches still merges and builds |
| `tools/repro/` | Build the kernel, aura or Mesa twice in fresh containers and compare every file |
| `tools/m5-certify-all.py` | One command: is this Mac in order? 14 parts, as text, page and JSON |
| `tools/bench/clock-ramp.py` | How long a thread needs to reach full speed when real work arrives: 150 ms by default, 7 ms with one setting ([data](data/functional/j714c-clock-ramp-20261223.txt)) |
| `tools/m5-parity-bench.py`, `tools/m5-delta-report.py` | 15 speeds against the last good run, and against macOS on the same Mac (`tools/bench/macos-parity.sh`) |
| `tools/m5-silicon-audit.py` | What keeps an idle Mac busy: sleep per cluster, power domains, memory traffic, interrupts |
| `tools/adt/` | Compare Apple's device tree with the one of Linux: missing devices, interrupts, power domains, DMA streams |
| `tools/m5-rescue-info.py` | Save what a repair from another computer needs (ECID, nonces, boot policy) in a private file |
| `tools/m5-conformance-gate.sh` | Check a new kernel or Mesa against a saved baseline: V4L2 compliance, kernel self-tests, a sample of the Vulkan CTS, vkmark and the kernel log |
| `tools/m5-audit.sh` | Read-only audit (165 checks) of CPU features, kernel options, drivers, devices and services; TSV output |
| `tools/m5-functest.sh`, `-hw.sh`, `-io.sh`, `-extra.sh` | Functional tests: kernel, CPU, memory, KVM, network; NVMe, PCIe, Secure Enclave, power; sensors, Wi-Fi, Bluetooth; crypto, containers, BPF, file systems, GPU, browser, V4L2. TSV output, changes undone |
| `tools/smcread.c` | Reads SMC fan, temperature and power keys on macOS, for Linux/macOS comparisons |
| `scripts/m5-sleep-cycles.sh` | Deep-sleep or s2idle cycles on the PMU RTC with checks after each wake (Wi-Fi, USB, NVMe, DARTs, panel, Bluetooth, sound, kernel errors); one TSV row per cycle |
| `tools/fanlog.sh`, `tools/fanstat.py` | Log fan speed, fan target and SoC temperature four times a second while a command runs, and count the surges |
| `tools/thermlog.sh` | Run an all-core load and sample SoC temperature, fans, power, clocks and cooling states to CSV |
| `patches/` | Device-tree changes, as tested here before going upstream |
| `data/thermal/`, `data/sleep/`, `data/functional/` | Raw data behind every number in `docs/` |
| `tools/events/` | Log CPU throttling with all sensors, and which program changed a boot file |
| `tools/flame/` | Record a profile by itself when the Mac reacts slowly |
| `tools/sep-pkcs11/` | PKCS#11 module: SSH and TLS keys that never leave the Secure Enclave |
| `tools/audio/` | A sound output that plays quiet and loud sources equally loud, with no peak above -0.1 dBFS |
| `tools/ready/` | Tap the trackpad's motor when a Mac without a screen is ready |
| `tools/scx-m5/` | CPU scheduler (sched_ext) that keeps threads which use the GPU or a video engine on the fast cores |
| `tools/tuning/` | Tested system settings for the M5 Max, with installer and checker, and write protection for the macOS partitions |
| `tools/x86-containers/` | Official x86-64 container images such as Redis and Node on a kernel with 16 KB pages: a small package on top of Fedora's QEMU |
| `tools/attest/` | Ask the Mac's Secure Enclave from another computer whether it is the same Mac with the same boot files |
| `tools/hwid.py` | Serial, logic board, part number, region and battery as Linux sees them, hidden unless asked |
| `tools/bpf/` | Small BPF programs: connections to the least busy CPU, socket options per cgroup |
| `tools/bench/` | NVMe, media, GPU, Vulkan CTS and Neural Engine scripts behind `docs/functional-tests.md` |
| `experimental/m1n1-hv/` | Early route: Linux under the m1n1 hypervisor on a macOS 26.7.4 stub. Only one CPU starts there (the stub needs 27.2+). Kept for reference. |

## Trying a device-tree change safely

Aurora builds Stage 2 (aura + DTB + U-Boot) from `/usr/lib/modules/<kernel>/dtb`, and refuses when `/boot/dtb-<kernel>` differs. `m5_dtb_trial.sh` swaps the board DTB in both places and lets `update-aura` arm a trial:

```sh
sudo scripts/m5_dtb_trial.sh stage t6050-j714c.dtb   # arm; reboot to try it once
sudo scripts/m5_dtb_trial.sh status                  # after the reboot: trial + commit state
sudo scripts/m5_dtb_trial.sh restore                 # put the original back (also via a trial)
```

If the trial boot comes up, `aurora-stage2-commit` keeps it. If it doesn't, the next boot uses the previous Stage 2.

## Licence

Scripts and docs: MIT ([LICENSE](LICENSE)). Patches under `patches/` modify Linux and follow the licence of the files they change (GPL-2.0 OR MIT for Apple device trees).
