#!/usr/bin/env bash
# m5-audit.sh: read-only feature audit of an Apple silicon Mac running Linux.
# Prints one TSV row per check: id, domain, result (pass|fail|absent|info), check, detail.
# Run as root for complete results (debugfs, dmesg, battery details). Changes nothing.
set -u
export LC_ALL=C
CFG=/proc/config.gz; [ -r "$CFG" ] || CFG=/boot/config-$(uname -r)

row() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5"; }
# chk ID DOMAIN "description" command...: pass when the command succeeds; detail = its first line of output
chk() {
	local id=$1 dom=$2 desc=$3 out; shift 3
	if out=$("$@" 2>/dev/null); then row "$id" "$dom" pass "$desc" "$(head -n1 <<<"$out" | cut -c1-160)"
	else row "$id" "$dom" fail "$desc" "$(head -n1 <<<"$out" | cut -c1-160)"; fi
}
info() { local id=$1 dom=$2 desc=$3; shift 3; row "$id" "$dom" info "$desc" "$("$@" 2>/dev/null | head -n1 | cut -c1-160)"; }
kcfg() { zgrep -qE "^CONFIG_$1=(y|m)" "$CFG" && zgrep -E "^CONFIG_$1=" "$CFG"; }
cfg() { chk "cfg-$1" "$2" "CONFIG_$1" kcfg "$1"; }
has() { [ -e "$1" ] && echo "$1"; }
mod() { grep -qw "^$1" /proc/modules && echo "loaded" || { modinfo "$1" >/dev/null 2>&1 && echo "available, not loaded" && return 1; }; }
hwcap() { grep -m1 '^Features' /proc/cpuinfo | grep -qw "$1" && echo "$1"; }
count() { local n; n=$(eval "$1" 2>/dev/null | wc -l); echo "$n"; [ "$n" -gt 0 ]; }

# I: boot, firmware interfaces, RNG, watchdog
info  I-model I "device-tree model" tr -d '\0' </proc/device-tree/model
info  I-kernel I "kernel" uname -r
chk   I-efi I "EFI runtime / efivarfs" has /sys/firmware/efi/efivars
chk   I-bls I "BLS boot entries" count "ls /boot/loader/entries/*.conf"
chk   I-stage2 I "aurora Stage 2 commit service" systemctl is-enabled aurora-stage2-commit.service
cfg   RANDOMIZE_BASE I
chk   I-hwrng I "hardware RNG" cat /sys/class/misc/hw_random/rng_current
chk   I-wdt I "hardware watchdog" sh -c 'basename $(readlink /sys/class/watchdog/watchdog0/device/driver)'
chk   I-mtd I "SPI NOR exposed (MTD)" count "grep -v ^dev /proc/mtd"
chk   I-nvram I "Apple NVRAM access tool" sh -c 'command -v aurora-bless || command -v asahi-bless'
info  I-aura I "aura (m1n1) package" rpm -q aura
cfg   DEFERRED_STRUCT_PAGE_INIT I

# II: CPU features and mitigations
chk   II-ncpu II "18 CPUs online" sh -c '[ "$(nproc)" -eq 18 ] && nproc'
info  II-clusters II "cluster capacities" sh -c 'cat /sys/devices/system/cpu/cpu*/cpu_capacity | sort -n | uniq -c | tr "\n" " "'
for f in paca pacg bti mte sme sme2 sve sve2 i8mm bf16 ssbs sb flagm2 dcpodp rng; do chk "II-hwcap-$f" II "hwcap $f" hwcap "$f"; done
chk   II-pagesize II "16K pages" sh -c '[ "$(getconf PAGESIZE)" = 16384 ] && getconf PAGESIZE'
info  II-cacheline II "L1D line size (getconf)" getconf LEVEL1_DCACHE_LINESIZE
info  II-vuln II "CPU vulnerabilities not 'Vulnerable'" sh -c 'grep -L "Vulnerable" /sys/devices/system/cpu/vulnerabilities/* | wc -l; grep -l Vulnerable /sys/devices/system/cpu/vulnerabilities/* | xargs -r -n1 basename | tr "\n" " "'
cfg   ARM64_PTR_AUTH_KERNEL II
cfg   ARM64_BTI_KERNEL II
cfg   ARM64_MTE II
cfg   ARM64_SME II
cfg   RSEQ II
cfg   SHADOW_CALL_STACK II
chk   II-coresight II "CoreSight devices" count "ls /sys/bus/coresight/devices"
chk   II-pmu II "CPU PMU (perf)" count "ls -d /sys/bus/event_source/devices/*pmu*"

# III: power, clocks, thermal, battery
info  III-cpufreq III "cpufreq driver" cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver
info  III-gov III "cpufreq governor" cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor
info  III-fmax III "max freq per policy (kHz)" sh -c 'cat /sys/devices/system/cpu/cpufreq/policy*/cpuinfo_max_freq | tr "\n" " "'
chk   III-cpuidle III "cpuidle states" sh -c 'ls /sys/devices/system/cpu/cpu0/cpuidle/ | grep -c state && cat /sys/devices/system/cpu/cpu0/cpuidle/state*/name | tr "\n" " "'
chk   III-profile III "platform profile" sh -c 'cat /sys/firmware/acpi/platform_profile /sys/class/platform-profile/*/profile 2>/dev/null | grep -m1 .'
chk   III-tz III "thermal zones" count "ls -d /sys/class/thermal/thermal_zone*"
chk   III-fans III "fan rpm via hwmon" sh -c 'cat /sys/class/hwmon/hwmon*/fan1_input'
chk   III-power III "system power sensor" sh -c 'grep -l . /sys/class/hwmon/hwmon*/power*_input | head -1'
chk   III-bat III "battery" sh -c 'cat /sys/class/power_supply/*/type | grep -x Battery'
chk   III-batcap III "battery capacity %" sh -c 'cat /sys/class/power_supply/macsmc-battery/capacity'
chk   III-chglimit III "charge limit control" sh -c 'ls /sys/class/power_supply/macsmc-battery/charge_control_end_threshold'
chk   III-cycle III "battery cycle count" sh -c 'cat /sys/class/power_supply/macsmc-battery/cycle_count'
chk   III-ac III "AC adapter" sh -c 'grep -l Mains /sys/class/power_supply/*/type'
info  III-sleep III "sleep states" sh -c 'cat /sys/power/state; cat /sys/power/mem_sleep'
chk   III-hib III "hibernation (swap >= RAM)" sh -c 'grep -qw disk /sys/power/state && swapon --show=SIZE --noheadings --bytes | awk -v m=$(awk "/MemTotal/{print \$2*1024}" /proc/meminfo) "{s+=\$1} END{exit !(s>=m)}"'
cfg   ENERGY_MODEL III
cfg   APPLE_PMGR_PWRSTATE III

# IV: interrupts, timers, scheduling
chk   IV-aic IV "AIC interrupt controller" sh -c 'grep -m1 -o "AIC[^ ]*" /proc/interrupts'
info  IV-clksrc IV "clocksource" cat /sys/devices/system/clocksource/clocksource0/current_clocksource
chk   IV-rtc IV "RTC" sh -c 'cat /sys/class/rtc/rtc0/name'
chk   IV-scx IV "sched_ext available" has /sys/kernel/sched_ext/state
chk   IV-eas IV "EAS (energy-aware scheduling)" sh -c 'cat /proc/sys/kernel/sched_energy_aware'
info  IV-preempt IV "preemption model" sh -c 'cat /sys/kernel/debug/sched/preempt 2>/dev/null || uname -v'
cfg   NO_HZ_FULL IV
cfg   PREEMPT_DYNAMIC IV
cfg   SCHED_CLASS_EXT IV
chk   IV-rtkit IV "rtkit-daemon" systemctl is-active rtkit-daemon

# V: memory
info  V-mem V "MemTotal" grep MemTotal /proc/meminfo
chk   V-iommu V "IOMMU (DART) instances" count "ls /sys/class/iommu"
chk   V-mglru V "MGLRU enabled" sh -c 'v=$(cat /sys/kernel/mm/lru_gen/enabled) && [ "$v" != 0x0000 ] && echo $v'
chk   V-zram V "zram swap" sh -c 'swapon --show=NAME --noheadings | grep zram'
chk   V-ksm V "KSM available" has /sys/kernel/mm/ksm/run
chk   V-thp V "THP" cat /sys/kernel/mm/transparent_hugepage/enabled
chk   V-mthp V "mTHP sizes" count "ls -d /sys/kernel/mm/transparent_hugepage/hugepages-*"
chk   V-cma V "CMA" sh -c 'grep CmaTotal /proc/meminfo | grep -v " 0 kB"'
chk   V-edac V "EDAC memory controller" count "ls /sys/devices/system/edac/mc/ 2>/dev/null | grep mc"
cfg   MEMORY_FAILURE V
cfg   ARM64_MPAM V

# VI: storage
info  VI-nvme VI "NVMe model" sh -c 'cat /sys/class/nvme/nvme0/model'
info  VI-rootfs VI "root filesystem" findmnt -no FSTYPE,OPTIONS /
chk   VI-trim VI "periodic TRIM" systemctl is-enabled fstrim.timer
chk   VI-iouring VI "io_uring enabled" sh -c '[ "$(cat /proc/sys/kernel/io_uring_disabled)" = 0 ] && echo enabled'
cfg   FS_VERITY VI
cfg   EROFS_FS VI
cfg   XFS_FS VI
cfg   BLK_CGROUP_IOLATENCY VI
cfg   BLK_INLINE_ENCRYPTION VI
chk   VI-luks VI "encrypted root" sh -c 'lsblk -no TYPE | grep -x crypt'

# VII: PCIe, USB, Thunderbolt, Type-C
chk   VII-pci VII "PCIe devices" count "ls /sys/bus/pci/devices"
chk   VII-tb VII "Thunderbolt/USB4 domains" count "ls -d /sys/bus/thunderbolt/devices/domain*"
chk   VII-typec VII "Type-C ports" count "ls -d /sys/class/typec/port*"
chk   VII-pd VII "USB PD partner info" count "ls -d /sys/class/typec/port*-partner"
chk   VII-usb VII "USB host controllers" count "ls -d /sys/bus/usb/devices/usb*"
chk   VII-boltd VII "boltd" systemctl is-active bolt

# VIII: display
chk   VIII-drm VIII "DRM cards" count "ls -d /sys/class/drm/card[0-9]"
info  VIII-conn VIII "connected connectors" sh -c 'for c in /sys/class/drm/card*-*/status; do grep -q "^connected" $c && basename $(dirname $c); done | tr "\n" " "'
info  VIII-mode VIII "internal panel modes" sh -c 'cat /sys/class/drm/card*-eDP-*/modes | sort -u | head -3 | tr "\n" " "'
chk   VIII-bl VIII "backlight control" sh -c 'cat /sys/class/backlight/*/max_brightness'
chk   VIII-simpledrm VIII "boot framebuffer handed over (no simpledrm left)" sh -c '! grep -q simpledrm /proc/fb'

# IX: GPU, media, ANE
chk   IX-gpu IX "GPU render node" sh -c 'ls /dev/dri/renderD*'
info  IX-gpudrv IX "GPU kernel driver" sh -c 'basename $(readlink /sys/class/drm/renderD128/device/driver)'
chk   IX-vk IX "Vulkan device" sh -c 'vulkaninfo --summary | grep -m1 -E "apiVersion|deviceName"'
chk   IX-gl IX "OpenGL (EGL, surfaceless)" sh -c 'EGL_PLATFORM=surfaceless eglinfo -B -p surfaceless 2>/dev/null | grep -m1 -E "OpenGL (core profile )?renderer"'
chk   IX-cl IX "OpenCL (rusticl)" sh -c 'clinfo -l | grep -m1 Device'
chk   IX-v4l2 IX "V4L2 video devices" count "ls /dev/video*"
chk   IX-accel IX "compute accelerator (ANE)" sh -c 'for d in /sys/class/accel/*; do basename $(readlink $d/device/driver); done | grep .'
info  IX-mesa IX "Mesa" sh -c 'rpm -qa "mesa-aurora-dri-drivers*"'

# X: audio
chk   X-cards X "ALSA cards" sh -c 'grep -cE "^ *[0-9]+ \[" /proc/asound/cards'
info  X-cardnames X "ALSA card names" sh -c 'grep -o "\[.*\]" /proc/asound/cards | tr "\n" " "'
chk   X-ssd X "speaker protection daemon" sh -c 'systemctl is-active speakerguardd-v2 || systemctl is-active speakersafetyd'
chk   X-pw X "PipeWire running" pgrep -x pipewire

# XI: input, wireless, security, camera, sensors
chk   XI-kbd XI "internal keyboard" sh -c 'grep -B4 -i "kbd" /proc/bus/input/devices | grep -m1 -i "Name=.*\(apple\|internal\|spi\)"'
chk   XI-tp XI "trackpad" sh -c 'grep -m1 -iE "Name=.*(trackpad|touchpad|multi-touch)" /proc/bus/input/devices'
chk   XI-kbdbl XI "keyboard backlight" sh -c 'ls -d /sys/class/leds/*kbd_backlight*'
chk   XI-wifi XI "Wi-Fi interface" sh -c 'ls /sys/class/ieee80211'
chk   XI-wifi7 XI "Wi-Fi 7 (EHT) link in use" sh -c 'for i in $(iw dev | awk "/Interface/{print \$2}"); do iw dev $i link | grep -m1 -o "[0-9]*MHz EHT-MCS [0-9]*"; done | grep .'
chk   XI-wifi7cap XI "EHT advertised to cfg80211 (iw phy)" sh -c 'iw phy | grep -m1 "EHT"'
chk   XI-bt XI "Bluetooth controller" sh -c 'ls /sys/class/bluetooth | grep -m1 hci'
chk   XI-fp XI "fingerprint reader (Touch ID)" sh -c 'fprintd-list root 2>&1 | grep -m1 -E "found [1-9]"'
chk   XI-cam XI "camera via libcamera/V4L2" sh -c 'cam -l 2>/dev/null | grep -m1 ":" || v4l2-ctl --list-devices | grep -m1 -i isp'
chk   XI-iio XI "IIO sensors (ALS/IMU/lid)" count "ls -d /sys/bus/iio/devices/iio:device*"
chk   XI-sd XI "SD card reader" sh -c 'ls -d /sys/class/mmc_host/mmc*'
chk   XI-tpm XI "keystore / TPM-like device" sh -c 'ls /dev/tpm* /dev/sep* 2>/dev/null | head -1'
chk   XI-lid XI "lid switch" sh -c 'grep -m1 -i "Name=.*lid" /proc/bus/input/devices'

# XII: toolchain, kernel ops, networking, containers, security
info  XII-cc XII "kernel compiler" sh -c 'cut -d"(" -f3- /proc/version | cut -d")" -f1'
cfg   LTO_CLANG_THIN XII
cfg   KEXEC_FILE XII
cfg   CRASH_DUMP XII
cfg   PSTORE_RAM XII
cfg   LIVEPATCH XII
cfg   BPF_JIT XII
cfg   DEBUG_INFO_BTF XII
cfg   XDP_SOCKETS XII
cfg   NET_SCH_CAKE XII
cfg   SECURITY_LANDLOCK XII
cfg   SECCOMP_FILTER XII
chk   XII-kdump XII "kdump service" systemctl is-active kdump
chk   XII-pstore XII "pstore backend" sh -c 'b=$(cat /sys/module/pstore/parameters/backend); [ "$b" != "(null)" ] && echo $b'
chk   XII-psi XII "PSI" cat /proc/pressure/cpu
chk   XII-oomd XII "systemd-oomd" systemctl is-active systemd-oomd
cfg   TCP_CONG_BBR XII
info  XII-cc-tcp XII "TCP congestion control in use" cat /proc/sys/net/ipv4/tcp_congestion_control
chk   XII-lsm XII "Landlock in active LSMs" sh -c 'grep -w landlock /sys/kernel/security/lsm'
chk   XII-selinux XII "SELinux enforcing" sh -c '[ "$(getenforce)" = Enforcing ] && echo Enforcing'
chk   XII-ctr XII "container runtime" sh -c 'podman --version || docker --version'
chk   XII-kpatch XII "kpatch tool" sh -c 'command -v kpatch'
chk   XII-ptp XII "PTP hardware clock" count "ls /dev/ptp*"
chk   XII-kvm XII "KVM virtualisation" has /dev/kvm
info  XII-vkext XII "Vulkan extension count" sh -c 'vulkaninfo 2>/dev/null | grep -oE "VK_[A-Z]+_[a-z0-9_]+" | sort -u | wc -l'
for f in aes pmull sha2 sha3 sha512 crc32 atomics; do chk "II-hwcap-$f" II "hwcap $f" hwcap "$f"; done
cfg   CRYPTO_AES_ARM64_CE_BLK II
cfg   ARM64_TLB_RANGE V
cfg   LRU_GEN_WALKS_MMU V
cfg   IOSCHED_BFQ VI
cfg   KASAN XII
cfg   UBSAN XII
cfg   KSTACK_ERASE XII
info  I-boottime I "boot time" sh -c 'systemd-analyze | head -1'
chk   III-pmic III "SPMI PMIC devices" count "ls /sys/bus/spmi/devices"
