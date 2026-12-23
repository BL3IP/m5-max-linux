# What Linux finds on the M5 Max (J714c)

Made with `scripts/m5-upstream-export.sh matrix` from [the audit of kernel 7.3.0-80](../data/audit/j714c-package-config-7.3.0-80-20261221.tsv) (`tools/m5-audit.sh`). `fail` means that a kernel option or device the audit looks for is not there; several of them come with [fedora-aurora#1027](https://github.com/aurora-silicon/fedora-aurora/pull/1027).

| Area | Result | Check | Value |
|---|---|---|---|
| I | info | device-tree model | Apple MacBook Pro (14-inch, M5 Max, 2026) |
| I | info | kernel | 7.3.0-80.fc45.aurora.aarch64 |
| I | pass | EFI runtime / efivarfs | /sys/firmware/efi/efivars |
| I | pass | BLS boot entries | 2 |
| I | pass | aurora Stage 2 commit service | enabled |
| I | fail | CONFIG_RANDOMIZE_BASE |  |
| I | pass | hardware RNG | apple-sep |
| I | pass | hardware watchdog | apple-watchdog |
| I | pass | SPI NOR exposed (MTD) | 4 |
| I | pass | Apple NVRAM access tool | /usr/sbin/aurora-bless |
| I | info | aura (m1n1) package | aura-1.0.0~b23-4.fc45.aarch64 |
| I | fail | CONFIG_DEFERRED_STRUCT_PAGE_INIT |  |
| II | pass | 18 CPUs online | 18 |
| II | info | cluster capacities |      12 754       6 1024  |
| II | pass | hwcap paca | paca |
| II | pass | hwcap pacg | pacg |
| II | pass | hwcap bti | bti |
| II | pass | hwcap mte | mte |
| II | pass | hwcap sme | sme |
| II | pass | hwcap sme2 | sme2 |
| II | fail | hwcap sve |  |
| II | fail | hwcap sve2 |  |
| II | pass | hwcap i8mm | i8mm |
| II | pass | hwcap bf16 | bf16 |
| II | fail | hwcap ssbs |  |
| II | pass | hwcap sb | sb |
| II | pass | hwcap flagm2 | flagm2 |
| II | pass | hwcap dcpodp | dcpodp |
| II | fail | hwcap rng |  |
| II | pass | 16K pages | 16384 |
| II | info | L1D line size (getconf) | 64 |
| II | info | CPU vulnerabilities not 'Vulnerable' | 17 |
| II | pass | CONFIG_ARM64_PTR_AUTH_KERNEL | CONFIG_ARM64_PTR_AUTH_KERNEL=y |
| II | fail | CONFIG_ARM64_BTI_KERNEL |  |
| II | pass | CONFIG_ARM64_MTE | CONFIG_ARM64_MTE=y |
| II | pass | CONFIG_ARM64_SME | CONFIG_ARM64_SME=y |
| II | pass | CONFIG_RSEQ | CONFIG_RSEQ=y |
| II | fail | CONFIG_SHADOW_CALL_STACK |  |
| II | fail | CoreSight devices | 0 |
| II | pass | CPU PMU (perf) | 1 |
| III | info | cpufreq driver | apple-cpufreq |
| III | info | cpufreq governor | schedutil |
| III | info | max freq per policy (kHz) | 4380000 4608000 4380000  |
| III | pass | cpuidle states | 2 |
| III | pass | platform profile | balanced |
| III | pass | thermal zones | 3 |
| III | pass | fan rpm via hwmon | 0 |
| III | pass | system power sensor | /sys/class/hwmon/hwmon1/power1_input |
| III | pass | battery | Battery |
| III | pass | battery capacity % | 100 |
| III | pass | charge limit control | /sys/class/power_supply/macsmc-battery/charge_control_end_threshold |
| III | pass | battery cycle count | 2 |
| III | pass | AC adapter | /sys/class/power_supply/macsmc-ac/type |
| III | info | sleep states | freeze mem |
| III | fail | hibernation (swap >= RAM) |  |
| III | pass | CONFIG_ENERGY_MODEL | CONFIG_ENERGY_MODEL=y |
| III | pass | CONFIG_APPLE_PMGR_PWRSTATE | CONFIG_APPLE_PMGR_PWRSTATE=y |
| IV | pass | AIC interrupt controller | AIC-FIQ |
| IV | info | clocksource | arch_sys_counter |
| IV | pass | RTC | macsmc-rtc macsmc-rtc |
| IV | fail | sched_ext available |  |
| IV | pass | EAS (energy-aware scheduling) | 1 |
| IV | info | preemption model | (full) lazy  |
| IV | pass | CONFIG_NO_HZ_FULL | CONFIG_NO_HZ_FULL=y |
| IV | pass | CONFIG_PREEMPT_DYNAMIC | CONFIG_PREEMPT_DYNAMIC=y |
| IV | fail | CONFIG_SCHED_CLASS_EXT |  |
| IV | pass | rtkit-daemon | active |
| V | info | MemTotal | MemTotal:       128092464 kB |
| V | pass | IOMMU (DART) instances | 37 |
| V | fail | MGLRU enabled |  |
| V | pass | zram swap | /dev/zram0 |
| V | pass | KSM available | /sys/kernel/mm/ksm/run |
| V | pass | THP | always [madvise] never |
| V | pass | mTHP sizes | 11 |
| V | pass | CMA | CmaTotal:          65536 kB |
| V | fail | EDAC memory controller | 0 |
| V | fail | CONFIG_MEMORY_FAILURE |  |
| V | fail | CONFIG_ARM64_MPAM |  |
| VI | info | NVMe model | APPLE SSD AP2048Z                        |
| VI | info | root filesystem | btrfs rw,relatime,seclabel,compress=zstd:1,ssd,discard=async,space_cache=v2,subvolid=256,subvol=/root |
| VI | pass | periodic TRIM | enabled |
| VI | pass | io_uring enabled | enabled |
| VI | fail | CONFIG_FS_VERITY |  |
| VI | pass | CONFIG_EROFS_FS | CONFIG_EROFS_FS=m |
| VI | pass | CONFIG_XFS_FS | CONFIG_XFS_FS=m |
| VI | fail | CONFIG_BLK_CGROUP_IOLATENCY |  |
| VI | pass | CONFIG_BLK_INLINE_ENCRYPTION | CONFIG_BLK_INLINE_ENCRYPTION=y |
| VI | fail | encrypted root |  |
| VII | pass | PCIe devices | 6 |
| VII | pass | Thunderbolt/USB4 domains | 3 |
| VII | pass | Type-C ports | 6 |
| VII | pass | USB PD partner info | 2 |
| VII | pass | USB host controllers | 2 |
| VII | pass | boltd | active |
| VIII | pass | DRM cards | 2 |
| VIII | info | connected connectors | card1-eDP-1  |
| VIII | info | internal panel modes | 2420x1572 3024x1964 3476x2256  |
| VIII | pass | backlight control | 600 |
| VIII | pass | boot framebuffer handed over (no simpledrm left) |  |
| IX | pass | GPU render node | /dev/dri/renderD128 |
| IX | info | GPU kernel driver | drm_aurora |
| IX | pass | Vulkan device |  |
| IX | pass | OpenGL (EGL, surfaceless) | OpenGL core profile renderer: Apple M5 Max (G17C B1) |
| IX | pass | OpenCL (rusticl) |  `-- Device #0: Apple M5 Max (G17C B1) |
| IX | pass | V4L2 video devices | 11 |
| IX | pass | compute accelerator (ANE) | ane_t6021 |
| IX | info | Mesa | mesa-aurora-dri-drivers-27.0.0-13.fc45.aurora.aarch64 |
| X | pass | ALSA cards | 2 |
| X | info | ALSA card names | [AppleJ714Mic   ] [AppleJ714      ]  |
| X | pass | speaker protection daemon | active |
| X | pass | PipeWire running | 3950 |
| XI | pass | internal keyboard | N: Name="Apple MTP keyboard" |
| XI | pass | trackpad | N: Name="Apple MTP multi-touch Force Click" |
| XI | pass | keyboard backlight | /sys/class/leds/kbd_backlight |
| XI | pass | Wi-Fi interface | phy0 |
| XI | pass | Wi-Fi 7 (EHT) link in use | 160MHz EHT-MCS 9 |
| XI | fail | EHT advertised to cfg80211 (iw phy) |  |
| XI | pass | Bluetooth controller | hci0 |
| XI | pass | fingerprint reader (Touch ID) | found 1 devices |
| XI | pass | camera via libcamera/V4L2 | MacBook Pro Camera (platform:580000000.isp): |
| XI | pass | IIO sensors (ALS/IMU/lid) | 6 |
| XI | pass | SD card reader | /sys/class/mmc_host/mmc0 |
| XI | pass | keystore / TPM-like device | /dev/sep-attest |
| XI | pass | lid switch | N: Name="Apple SMC power/lid events" |
| XII | info | kernel compiler | clang version 23.1.8 (Fedora 23.1.8-2.fc45 |
| XII | fail | CONFIG_LTO_CLANG_THIN |  |
| XII | pass | CONFIG_KEXEC_FILE | CONFIG_KEXEC_FILE=y |
| XII | fail | CONFIG_CRASH_DUMP |  |
| XII | pass | CONFIG_PSTORE_RAM | CONFIG_PSTORE_RAM=m |
| XII | fail | CONFIG_LIVEPATCH |  |
| XII | pass | CONFIG_BPF_JIT | CONFIG_BPF_JIT=y |
| XII | pass | CONFIG_DEBUG_INFO_BTF | CONFIG_DEBUG_INFO_BTF=y |
| XII | fail | CONFIG_XDP_SOCKETS |  |
| XII | pass | CONFIG_NET_SCH_CAKE | CONFIG_NET_SCH_CAKE=m |
| XII | pass | CONFIG_SECURITY_LANDLOCK | CONFIG_SECURITY_LANDLOCK=y |
| XII | pass | CONFIG_SECCOMP_FILTER | CONFIG_SECCOMP_FILTER=y |
| XII | fail | kdump service | inactive |
| XII | fail | pstore backend |  |
| XII | pass | PSI | some avg10=0.00 avg60=0.00 avg300=0.05 total=2733956 |
| XII | pass | systemd-oomd | active |
| XII | pass | CONFIG_TCP_CONG_BBR | CONFIG_TCP_CONG_BBR=m |
| XII | info | TCP congestion control in use | cubic |
| XII | pass | Landlock in active LSMs | lockdown,capability,landlock,yama,selinux,bpf,ima |
| XII | pass | SELinux enforcing | Enforcing |
| XII | pass | container runtime | podman version 6.2.1 |
| XII | fail | kpatch tool |  |
| XII | fail | PTP hardware clock | 0 |
| XII | pass | KVM virtualisation | /dev/kvm |
| XII | info | Vulkan extension count | 230 |
| II | pass | hwcap aes | aes |
| II | pass | hwcap pmull | pmull |
| II | pass | hwcap sha2 | sha2 |
| II | pass | hwcap sha3 | sha3 |
| II | pass | hwcap sha512 | sha512 |
| II | pass | hwcap crc32 | crc32 |
| II | pass | hwcap atomics | atomics |
| II | pass | CONFIG_CRYPTO_AES_ARM64_CE_BLK | CONFIG_CRYPTO_AES_ARM64_CE_BLK=y |
| V | pass | CONFIG_ARM64_TLB_RANGE | CONFIG_ARM64_TLB_RANGE=y |
| V | fail | CONFIG_LRU_GEN_WALKS_MMU |  |
| VI | pass | CONFIG_IOSCHED_BFQ | CONFIG_IOSCHED_BFQ=y |
| XII | fail | CONFIG_KASAN |  |
| XII | fail | CONFIG_UBSAN |  |
| XII | fail | CONFIG_KSTACK_ERASE |  |
| I | info | boot time | Startup finished in 465ms (kernel) + 2.774s (initrd) + 6.059s (userspace) = 9.298s  |
| III | pass | SPMI PMIC devices | 8 |

fail: 32  info: 24  pass: 109  
