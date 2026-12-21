# Kernel config: Fedora package vs `aurora_defconfig`

Aurora's Fedora kernel package (`kernel-aurora`) is built from its own base config, not from linux's `arch/arm64/configs/aurora_defconfig`. On 7.3.0-78 that base leaves off several features that both `aurora_defconfig` and stock Fedora 45 enable: KASLR, MGLRU, sched_ext, crash dumps, livepatch, fs-verity, memory-failure handling, AF_XDP, I/O latency cgroups and hardened usercopy.

Reported upstream in [aurora-silicon/fedora-aurora#1026](https://github.com/aurora-silicon/fedora-aurora/issues/1026); fix in [#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027), tested on J714c with exactly those options (`KFRAG`).

## A/B on J714c (2026-12-21)

The same linux source (4c95123e1579) was built twice with [`scripts/m5dev_kernel.sh`](../scripts/m5dev_kernel.sh) and booted once each on the same Mac:

- **package config:** the 7.3.0-78 package kernel's own config;
- **`aurora_defconfig`:** `KCONFIG=aurora_defconfig`.

| | package config | `aurora_defconfig` |
|---|---|---|
| CPUs / failed units / kernel errors / SELinux denials | 18 / 0 / 0 / 0 | 18 / 0 / 0 / 0 |
| Audit checks passing ([`data/audit/`](../data/audit/)) | 109 | 121 (+12, no regressions) |
| KASLR | off | `KASLR enabled` |
| MGLRU (`lru_gen/enabled`) | absent | `0x0001` |
| sched_ext | absent | available |
| CPU: stress-ng matrixprod, 18 threads, 30 s, 3 runs after cooling below 55 °C | 1841 / 1836 / 1871 | 1798 / 1811 / 1867 |
| Kernel boot phase | 467 ms | 683 ms |

Kernel-path microbenchmarks (`perf bench`, median of 3) are in [`data/bench/`](../data/bench/). The differences are inside the package kernel's own run-to-run spread.

The full `aurora_defconfig` differs from the package config in about 6,000 options. Among them is hardening with a per-syscall cost (`RANDOMIZE_KSTACK_OFFSET_DEFAULT`, `INIT_STACK_ALL_ZERO`, `UBSAN_BOUNDS`, `DEBUG_LIST`, `ARM64_PSEUDO_NMI`), and it leaves `IKCONFIG` (`/proc/config.gz`) off. So the proposal upstream is narrower: add just the feature options ([`data/kernel-config-features.config`](../data/kernel-config-features.config)) to the package's `fedora.config` override.

## Reproduce

```sh
# on the build host, with the target Mac reachable by SSH key
M5=user@mac KCONFIG=aurora_defconfig scripts/m5dev_kernel.sh build <linux-ref>
M5=user@mac KFRAG=$PWD/data/kernel-config-features.config scripts/m5dev_kernel.sh build <linux-ref>
M5=user@mac scripts/m5dev_kernel.sh deploy   # non-default boot entry; boot it once with grub2-reboot
sudo bash tools/m5-audit.sh                    # on the Mac
```
