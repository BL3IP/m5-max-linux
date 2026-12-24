# J714c feature coverage

Where Linux on the 14" M5 Max stands against my bring-up spec: 449 feature blocks in 12 areas, from boot and CPU features to GPU, wireless and kernel operations. The spec itself is private; this page shows only how it was measured and what came out.

## Strict count (2026-12-23)

The tables further down count a block as present when its features are there. That says too little, so every block was read again and judged by its own success criteria. Since 2026-12-23 the bar is higher still: a block is done only when every part of it has been shown to work on this Mac, with the raw output saved.

That evening I checked all 213 finished blocks against their saved output and opened 79 of them again. Some had a result but no saved proof, some proved only a part, and a few were wrong. The count fell from 213 to 134 and rose to 175 with new tests. The numbers I showed here before (189 done, 24 not possible) were too high.

Late on 2026-12-23 I checked the 175 again, stricter: each part of each block against its raw file. 61 did not pass and are open again, so the count is now 114. Typical gaps: proof only from a test kernel and not from the package, one named part never tried, or an extension that is offered without a saved test result. Part of the reason was my own tool, which showed the wrong text for some blocks.

| State | Blocks |
|---|---:|
| Done: every part shown to work on this Mac, raw output saved | 98 |
| Not possible on this Mac, shown by a measurement or the source | 16 |
| Partly proven: it works, but at least one part has no proof yet | 116 |
| To build | 25 |
| Can be tested over SSH | 8 |
| Waiting upstream: driver work, a merge or a package | 67 |
| Needs a person at the Mac (display, trackpad, camera, battery, sound) | 56 |
| Needs a cable, dock, monitor, card or headphones | 63 |
| **Total** | **449** |

21 blocks repeat an earlier one and take its state. "Not possible" includes `kexec` into a new kernel: Aurora confines the running kernel's code to a protected window, and the kernel refuses to load another one. It also includes a log that survives a restart: 2 MB filled with a pattern are all zero after it, so only crash dumps to the SSD are left.

## Method

1. [`tools/m5-audit.sh`](../tools/m5-audit.sh) runs about 160 read-only checks on the Mac: kernel options, CPU feature bits, sysfs and device nodes, bound drivers, services, Vulkan/OpenCL/EGL devices. It changes nothing. Raw results: [`data/audit/`](../data/audit/).
2. Each spec block is matched to the checks that cover it, plus every kernel option (`CONFIG_*`) and Vulkan extension the block names, which are looked up directly in the running kernel's config and `vulkaninfo`.
3. A block's status:
   - **present**: every matching check passes;
   - **present, subsystem tested**: present, and the subsystem the block depends on has a documented functional test ([functional tests](functional-tests.md), [thermal](thermal.md)): NVMe, GPU/Vulkan (full CTS), video, JPEG and ProRes engines, Neural Engine, fans and thermal. The specific detail a block asks for may still be untested;
   - **present, functional test owed**: the device and driver are there, but a load or behaviour test still has to run (for example, the GPU is there but a benchmark is still owed);
   - **partial**: some checks pass and some fail;
   - **gap**: none pass;
   - **not possible here**: everything else passes, but part of the block cannot exist on this Mac (see below);
   - **tooling / host**: build-host or workflow items, with no feature to check on the Mac.

"Present" means the base feature is there; it does not prove every tuning detail a block asks for.

## Result (kernel 7.3.0-80 package config, 2026-12-21)

Wi-Fi 7 is measured by the link in use (`iw link`), not only by the advertised capabilities. The audit on 7.3.0-80 gives the same pass/fail result for every check as on 7.3.0-78 ([raw](../data/audit/j714c-package-config-7.3.0-80-20261221.tsv)); the changes from the first version of this page come from the functional tests since then and from pstore and PTP, which turned out to be platform limits.

| Area | Blocks | Present | Present, subsystem tested | Present, functional test owed | Partial | Gap | Not possible here | Tooling / host | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| I Boot & firmware | 46 | 17 | 3 | 20 | 4 | 1 | 1 | 0 | 0 |
| II CPU | 24 | 14 | 0 | 6 | 2 | 2 | 0 | 0 | 0 |
| III Power, thermal, battery | 48 | 5 | 8 | 32 | 2 | 0 | 1 | 0 | 0 |
| IV Interrupts, timers, scheduling | 21 | 5 | 2 | 8 | 5 | 0 | 1 | 0 | 0 |
| V Memory | 45 | 17 | 2 | 20 | 6 | 0 | 0 | 0 | 0 |
| VI Storage | 24 | 8 | 4 | 6 | 6 | 0 | 0 | 0 | 0 |
| VII PCIe, USB, Thunderbolt | 32 | 0 | 0 | 30 | 1 | 0 | 1 | 0 | 0 |
| VIII Display | 42 | 1 | 0 | 41 | 0 | 0 | 0 | 0 | 0 |
| IX GPU, media, ANE | 45 | 0 | 40 | 1 | 4 | 0 | 0 | 0 | 0 |
| X Audio | 16 | 0 | 0 | 15 | 0 | 0 | 1 | 0 | 0 |
| XI Input, wireless, security, camera, sensors | 34 | 0 | 0 | 31 | 2 | 0 | 0 | 0 | 1 |
| XII Toolchain, kernel ops, networking | 46 | 17 | 0 | 4 | 5 | 3 | 3 | 14 | 0 |
| Matched only by a named kernel option or Vulkan extension | 7 | 6 | 0 | 0 | 0 | 1 | 0 | 0 | 0 |
| Not named in the sources | 19 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 19 |
| **Total** | **449** | **90** | **59** | **214** | **37** | **7** | **8** | **14** | **20** |

## What holds blocks back

| Gap | Blocks | Cause | Next step |
|---|---:|---|---|
| Wi-Fi 7: EHT not advertised to the kernel; no 320 MHz or MLO | 2 | The link already runs EHT (`EHT-MCS 9-10`, 160 MHz, 6 GHz) at the same rate and throughput as macOS, but the firmware's capability reply has no EHT element, so `iw phy` shows Wi-Fi 6 only | Reported with macOS/Linux data on [aurora-silicon/linux#4730](https://github.com/aurora-silicon/linux/issues/4730#issuecomment-7902021628) |
| Crash capture: kdump, crash dumps | 6 | `CRASH_DUMP` off in the package config, so kdump cannot be set up. With it on, the crash kernel hung on the DART of a powered-down USB-C display processor ([linux#7326](https://github.com/aurora-silicon/linux/issues/7326)) | `CRASH_DUMP` in [fedora-aurora#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027) (release 81); crash-kernel fix in [linux#7330](https://github.com/aurora-silicon/linux/pull/7330) (merged, waiting for a package pin), dumps verified here ([kdump.md](kdump.md)); Apple crash-kernel support is upstream ([linux#1200](https://github.com/aurora-silicon/linux/pull/1200)) |
| Kernel options off in the Fedora package config | ~25 | The package builds from an older base config, not Aurora's `aurora_defconfig`, which already enables KASLR, MGLRU, sched_ext, livepatch, fs-verity, hardened usercopy, memory-failure handling and AF_XDP | Same-source A/B done; the options are in [fedora-aurora#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027) (approved; to be rebased on release 82) |
| CoreSight trace, EDAC memory errors | 4 | Not exposed by the platform | Research |
| Vulkan `VK_EXT_depth_bounds`, `discard_rectangles`, `rasterization_order_attachment_access` | 3 | Not exposed by the Mesa driver | Upstream Mesa |

Not in the hardware (not counted as failures): SVE/SVE2 outside streaming mode, SSBS, the branch recorder (BRBE), SPE, asynchronous memory tagging and the `RNG` instruction. Random numbers come from the Secure Enclave (`apple-sep`) instead.

Not possible on this Mac (the "not possible here" column, 8 blocks):
- **pstore (ramoops, EFI)**: the RAM a crashed kernel leaves behind does not survive the restart (iBoot keeps no Linux panic record, as found in [linux#1200](https://github.com/aurora-silicon/linux/pull/1200)), the device tree reserves no ramoops region, and U-Boot's EFI runtime gives `efi-pstore` no backend (`pstore.backend` is `(null)`). kdump is the substitute for crash forensics.
- **Hardware PTP clock**: no network interface on the J714c has one (`ethtool -T` reports no PTP hardware clock for Wi-Fi or Thunderbolt networking). It needs an external Ethernet adapter with hardware timestamping.
