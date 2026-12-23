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
check dev_shm huge=within_size "$(grep ' /dev/shm ' /proc/mounts | grep -o 'huge=[a-z_]*')"
for q in /sys/block/nvme*/queue/scheduler; do check "$(echo "$q" | cut -d/ -f4)" none "$(picked "$q")"; done
for q in /sys/block/sd*/queue/scheduler /sys/block/mmcblk*/queue/scheduler; do
	[ -e "$q" ] && check "$(echo "$q" | cut -d/ -f4)" bfq "$(picked "$q")"
done
check memlock unlimited "$(ulimit -l)"
check rtprio 85 "$(ulimit -r)"
exit $bad
