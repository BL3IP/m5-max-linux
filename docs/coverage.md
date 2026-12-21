# J714c feature coverage

Where Linux on the 14" M5 Max stands against my bring-up spec: 449 feature blocks in 12 areas, from boot and CPU features to GPU, wireless and kernel operations. The spec itself is private; this page shows only how it was measured and what came out.

## Method

1. [`tools/m5-audit.sh`](../tools/m5-audit.sh) runs about 160 read-only checks on the Mac: kernel options, CPU feature bits, sysfs and device nodes, bound drivers, services, Vulkan/OpenCL/EGL devices. It changes nothing. Raw results: [`data/audit/`](../data/audit/).
2. Each spec block is matched to the checks that cover it, plus every kernel option (`CONFIG_*`) and Vulkan extension the block names, which are looked up directly in the running kernel's config and `vulkaninfo`.
3. A block's status:
   - **present**: every matching check passes;
   - **present, functional test owed**: the device and driver are there, but a load or behaviour test still has to run (for example, the GPU is there but a benchmark is still owed);
   - **partial**: some checks pass and some fail;
   - **gap**: none pass;
   - **tooling / host**: build-host or workflow items, with no feature to check on the Mac.

"Present" means the base feature is there; it does not prove every tuning detail a block asks for.

## Result (kernel 7.3.0-78 package config, 2026-12-21)

Wi-Fi 7 is measured by the link in use (`iw link`), not only by the advertised capabilities.

| Area | Blocks | Present | Present, functional test owed | Partial | Gap | Tooling / host | Other |
|---|---:|---:|---:|---:|---:|---:|---:|
| I Boot & firmware | 46 | 17 | 23 | 5 | 1 | 0 | 0 |
| II CPU | 24 | 14 | 6 | 2 | 2 | 0 | 0 |
| III Power, thermal, battery | 48 | 5 | 40 | 3 | 0 | 0 | 0 |
| IV Interrupts, timers, scheduling | 21 | 5 | 10 | 6 | 0 | 0 | 0 |
| V Memory | 45 | 17 | 22 | 6 | 0 | 0 | 0 |
| VI Storage | 24 | 8 | 10 | 6 | 0 | 0 | 0 |
| VII PCIe, USB, Thunderbolt | 32 | 0 | 30 | 2 | 0 | 0 | 0 |
| VIII Display | 42 | 1 | 41 | 0 | 0 | 0 | 0 |
| IX GPU, media, ANE | 45 | 0 | 41 | 4 | 0 | 0 | 0 |
| X Audio | 16 | 0 | 15 | 1 | 0 | 0 | 0 |
| XI Input, wireless, security, camera, sensors | 34 | 0 | 31 | 2 | 0 | 0 | 1 |
| XII Toolchain, kernel ops, networking | 46 | 17 | 4 | 8 | 3 | 14 | 0 |
| Matched only by a named kernel option or Vulkan extension | 7 | 6 | 0 | 0 | 1 | 0 | 0 |
| Not named in the sources | 19 | 0 | 0 | 0 | 0 | 0 | 19 |
| **Total** | **449** | **90** | **273** | **45** | **7** | **14** | **20** |

## What holds blocks back

| Gap | Blocks | Cause | Next step |
|---|---:|---|---|
| Wi-Fi 7: EHT not advertised to the kernel; no 320 MHz or MLO | 2 | The link already runs EHT (`EHT-MCS 9-10`, 160 MHz, 6 GHz) at the same rate and throughput as macOS, but the firmware's capability reply has no EHT element, so `iw phy` shows Wi-Fi 6 only | Reported with macOS/Linux data on [aurora-silicon/linux#4730](https://github.com/aurora-silicon/linux/issues/4730#issuecomment-7902021628) |
| Crash capture: kdump, crash dumps, pstore backend | 12 | `CRASH_DUMP` off in the package config; no pstore backend; kdump not set up | Aurora has Apple crash-kernel support on `main` (#1200) |
| Kernel options off in the Fedora package config | ~25 | The package builds from an older base config, not Aurora's `aurora_defconfig`, which already enables KASLR, MGLRU, sched_ext, livepatch, fs-verity, hardened usercopy, memory-failure handling and AF_XDP | Same-source A/B: the package config vs `aurora_defconfig` |
| Hardware PTP clock | 4 | No PTP clock exposed | Needs a NIC with hardware timestamping (USB/TB) |
| CoreSight trace, EDAC memory errors | 4 | Not exposed by the platform | Research |
| Vulkan `VK_EXT_depth_bounds`, `discard_rectangles`, `rasterization_order_attachment_access` | 3 | Not exposed by the Mesa driver | Upstream Mesa |

Not in the hardware (not counted as failures): SVE/SVE2 outside streaming mode, SSBS and the `RNG` instruction. Random numbers come from the Secure Enclave (`apple-sep`) instead.
