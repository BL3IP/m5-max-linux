#!/bin/bash
# Compare the running system with the settings of this folder; exit 1 if one differs.
set -u
bad=0
check() { # name, wanted, found
	if [ "$2" = "$3" ]; then echo "ok    $1 = $3"; else echo "WRONG $1 = $3, wanted $2"; bad=1; fi
}
picked() { grep -oP '\[\K[^]]+' "$1"; }
thp=/sys/kernel/mm/transparent_hugepage
check bpf_jit_harden 1 "$(cat /proc/sys/net/core/bpf_jit_harden 2>/dev/null || sudo -n cat /proc/sys/net/core/bpf_jit_harden)"
check ptrace_scope 1 "$(cat /proc/sys/kernel/yama/ptrace_scope)"
check page-cluster 0 "$(cat /proc/sys/vm/page-cluster)"
check defrag defer+madvise "$(picked $thp/defrag)"
check khugepaged_ms 10000 "$(cat $thp/khugepaged/scan_sleep_millisecs)"
check shmem within_size "$(picked $thp/shmem_enabled)"
check shmem_2M within_size "$(picked $thp/hugepages-2048kB/shmem_enabled)"
check workqueue_cpus 00fff "$(cat /sys/devices/virtual/workqueue/cpumask)"
for p in /sys/devices/system/cpu/cpufreq/policy*; do check "$(basename "$p")_busy_boost_us" 250 "$(cat "$p/schedutil/busy_boost_us" 2>/dev/null)"; done
check dev_shm huge=within_size "$(grep ' /dev/shm ' /proc/mounts | grep -o 'huge=[a-z_]*')"
for q in /sys/block/nvme*/queue/scheduler; do check "$(echo "$q" | cut -d/ -f4)" none "$(picked "$q")"; done
for q in /sys/block/nvme*/queue/read_ahead_kb; do check "$(echo "$q" | cut -d/ -f4)_readahead" 2048 "$(cat "$q")"; done
check zram_algorithm zstd "$(picked /sys/block/zram0/comp_algorithm)"
check zram_size 34359738368 "$(cat /sys/block/zram0/disksize)"
for s in tailscaled NetworkManager wpa_supplicant systemd-logind speakerguardd-v2 m5-sentinel; do
	pid=$(systemctl show -p MainPID --value "$s.service")
	if [ "$pid" -gt 0 ]; then check "oom_$s" -900 "$(cat "/proc/$pid/oom_score_adj")"; fi
done
rule=/etc/udev/rules.d/99-protect-macos-apfs.rules
if [ -r "$rule" ]; then
	for id in $(sed -n 's/.*ID_PART_ENTRY_UUID}=="\([^"]*\)".*/\1/p' "$rule"); do
		dev=$(basename "$(readlink -f "/dev/disk/by-partuuid/$id")")
		check "readonly_$dev" 1 "$(cat "/sys/class/block/$dev/ro")"
	done
fi
for q in /sys/block/sd*/queue/scheduler /sys/block/mmcblk*/queue/scheduler; do
	[ -e "$q" ] && check "$(echo "$q" | cut -d/ -f4)" bfq "$(picked "$q")"
done
check memlock unlimited "$(ulimit -l)"
check rtprio 85 "$(ulimit -r)"
exit $bad
