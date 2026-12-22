#!/bin/bash
# Functional tests (not just "is it there") for kernel, CPU, memory, KVM and network features.
# Run as root. TSV on stdout: test, result, measured. Changes are undone at the end of each test.
#   PEER=<host running "iperf3 -s">  adds the network tests
set -u
W=$(mktemp -d /var/tmp/functest.XXXX); trap 'rm -rf "$W"' EXIT; cd "$W" || exit 1
row() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
chk() { local n=$1 v=$2; shift 2; if "$@"; then row "$n" pass "$v"; else row "$n" FAIL "$v"; fi; }
ge() { awk -v a="${1:-0}" -v b="$2" 'BEGIN{exit !(a+0>=b+0)}'; }
echo "# $(uname -r) $(date -Is)"

# Secure Enclave random numbers: rate and FIPS 140-2 blocks
s=$(date +%s.%N); dd if=/dev/hwrng of=rnd bs=4096 count=256 iflag=fullblock status=none; e=$(date +%s.%N)
z=$(xz -9 -c rnd | wc -c); chk "hwrng: 1 MiB from $(cat /sys/class/misc/hw_random/rng_current), incompressible" "$(echo "1024/($e-$s)" | bc) KiB/s, xz size $z of 1048576" ge "$z" 1048576

# CPU clock: time from idle to full speed on one core of each cluster, and IPC
# (cycles of each 2 ms interval over the time the counter ran in it)
for c in 0 6 12; do
  max=$(cat /sys/devices/system/cpu/cpu$c/cpufreq/cpuinfo_max_freq); sleep 1
  r=$(taskset -c $c perf stat -x, -e cycles -I 2 -- stress-ng --cpu 1 --cpu-method loop -t 1 2>&1 >/dev/null | awk -F, -v m="$((max/1000))" '$2+0>0 && $5>500000{f=$2*1000/$5; if(!t && f>0.9*m) t=$1*1000; s[++n]=f} END{asort(s); printf "%.1f %.0f", (t?t:-1), s[int(n*0.9)]}')
  if ge "${r% *}" 0 && ge $((max/1000*103/100)) "${r#* }"; then x=pass; else x=FAIL; fi
  row "cpufreq: cpu$c from idle to 90% of its maximum clock" $x "after ${r% *} ms, 90th percentile ${r#* } MHz of $((max/1000)) MHz"
done
v=$(perf stat -x, -e instructions,cycles -a -- stress-ng --cpu 18 --cpu-method matrixprod -t 3 2>&1 | awk -F, '$3~/instructions/{i=$1} $3~/cycles/{c=$1} END{printf "%.2f", i/c}'); chk "PMU: instructions per cycle, all cores" "$v" ge "$v" 0.5
mkdir -p /sys/fs/cgroup/ftest; echo $$ >/sys/fs/cgroup/ftest/cgroup.procs; v=$(perf stat -x, -a -e instructions -G ftest -- taskset -c 3 stress-ng --cpu 1 -t 2 2>&1 | awk -F, '/instructions/{print $1; exit}'); echo $$ >/sys/fs/cgroup/cgroup.procs; rmdir /sys/fs/cgroup/ftest 2>/dev/null; chk "PMU: counters for one cgroup only" "$v instructions" ge "$v" 1000000
perf record -q -a -g -o p.data -- stress-ng --syscall 4 -t 3 >/dev/null 2>&1; v=$(perf script -i p.data 2>/dev/null | grep -c '^[^ ].*cycles'); k=$(perf report -i p.data --stdio 2>/dev/null | grep -c '\[k\]'); chk "PMU: kernel and user call graphs" "$v samples, $k kernel symbols" ge "$k" 20

# Memory: bandwidth, huge pages after fragmentation, readahead, reclaim, pressure and OOM in one cgroup
v=$(stress-ng --stream 18 --stream-l3-size 64M -t 8 --metrics 2>&1 | grep -oE 'memory rate: [0-9.]+ MB read/sec, [0-9.]+ MB write/sec' | awk '{r+=$3; w+=$6} END{printf "%.0f", (r+w)/1000}'); chk "memory bandwidth, 18 threads" "$v GB/s read+write" ge "$v" 200
o=$(cat /proc/sys/vm/nr_hugepages); sync; echo 1 >/proc/sys/vm/compact_memory; echo $((o+64)) >/proc/sys/vm/nr_hugepages; v=$(cat /proc/sys/vm/nr_hugepages); echo "$o" >/proc/sys/vm/nr_hugepages; chk "compaction: 64 huge pages of $(awk '/Hugepagesize/{print $2/1024}' /proc/meminfo) MB after uptime $(awk '{printf "%.1f", $1/3600}' /proc/uptime) h" "$((v-o)) of 64" ge "$((v-o))" 64
dd if=/dev/zero of=ra bs=1M count=4096 status=none; sync; D=$(lsblk -ndo pkname "$(findmnt -no SOURCE -T . | sed 's/\[.*//')"); Q=/sys/block/$D/queue/read_ahead_kb; o=$(cat "$Q"); rs=""; for k in 128 2048; do echo $k >"$Q"; echo 3 >/proc/sys/vm/drop_caches; rs="$rs $k KB: $(dd if=ra of=/dev/null bs=1M 2>&1 | grep -oE '[0-9.]+ [GM]B/s')"; done; echo "$o" >"$Q"; row "readahead: buffered sequential read" info "$rs"; rm ra
mkdir f; python3 -I -c 'import os
for i in range(300000):
    if i % 1000 == 0: os.mkdir(f"f/{i//1000}")
    os.close(os.open(f"f/{i//1000}/{i}", os.O_CREAT|os.O_WRONLY))'; find f -type f -size +0 >/dev/null; a=$(awk '/SReclaimable/{print $2}' /proc/meminfo); echo 2 >/proc/sys/vm/drop_caches; b=$(awk '/SReclaimable/{print $2}' /proc/meminfo); chk "dentry and inode reclaim, 300,000 files" "$((a/1024)) to $((b/1024)) MB" ge "$((a-b))" 100000; rm -rf f
j=$(date '+%Y-%m-%d %H:%M:%S'); systemd-run -q --wait -p MemoryMax=256M -p MemorySwapMax=0 --unit=ft-oom stress-ng --vm 2 --vm-bytes 1G --vm-keep -t 10 --oomable >/dev/null 2>&1; v=$(journalctl -k --since "$j" -o cat --no-pager </dev/null | grep -c 'Memory cgroup out of memory'); systemctl reset-failed ft-oom 2>/dev/null; chk "OOM stays inside its cgroup" "$v kills in the unit, system $(systemctl is-system-running)" ge "$v" 1
systemd-run -q --wait -p MemoryHigh=200M --unit=ft-psi sh -c 'stress-ng --vm 2 --vm-bytes 400M -t 6 >/dev/null 2>&1; cat /sys/fs/cgroup/system.slice/ft-psi.service/memory.pressure >'"$W"'/psi'; v=$(awk -F'total=' '/some/{print $2}' psi); chk "PSI: memory pressure of one service" "$v us stalled" ge "$v" 1000; systemctl reset-failed ft-psi 2>/dev/null

# Scheduling latency under full load
if command -v cyclictest >/dev/null; then stress-ng --cpu 18 -t 22 >/dev/null 2>&1 & v=$(cyclictest -q -m -p 90 -t 18 -a -i 1000 -D 20 | awk -F'Max:' '{if($2+0>m)m=$2+0; split($1,q,"Avg:"); a+=q[2]; n++} END{printf "%d %.0f", m, a/n}'); wait; chk "wake-up latency, SCHED_FIFO, all cores loaded, 20 s" "max ${v% *} us, mean ${v#* } us" ge 2000 "${v% *}"; fi

# KVM: boot this kernel as a guest
if command -v qemu-system-aarch64 >/dev/null; then
  printf '#!/bin/busybox sh\n/bin/busybox mount -t proc proc /proc\necho "GUEST $(/bin/busybox uname -r) cpus $(/bin/busybox grep -c ^processor /proc/cpuinfo) sme $(/bin/busybox grep -c " sme" /proc/cpuinfo)"\n/bin/busybox poweroff -f\n' >init; chmod +x init
  if B=$(command -v busybox); then mkdir -p r/bin r/proc; cp "$B" r/bin/busybox; cp init r/init; (cd r && find . | cpio -o -H newc --quiet | gzip >../i.gz)
    s=$(date +%s.%N); timeout 40 qemu-system-aarch64 -accel kvm -cpu host -M virt,gic-version=3 -smp 4 -m 1G -nographic -no-reboot -kernel "/boot/vmlinuz-$(uname -r)" -initrd i.gz -append "console=ttyAMA0 panic=-1" >g.log 2>&1; e=$(date +%s.%N)
    v=$(grep -a -o 'GUEST.*' g.log | tr -d '\r' | head -1); chk "KVM: 4-CPU guest boots and powers off" "${v:-$(tail -c 150 g.log | tr '\n' ' ')} in $(echo "$e-$s" | bc | cut -c1-4) s" test -n "$v"; fi; fi

# Network over the current link
if [ -n "${PEER:-}" ]; then
  o=$(sysctl -n net.ipv4.tcp_congestion_control); modprobe tcp_bbr
  for c in "$o" bbr; do v=$(iperf3 -c "$PEER" -C "$c" -t 8 -P 4 -J | python3 -I -c 'import json,sys; e=json.load(sys.stdin)["end"]; print(round(e["sum_received"]["bits_per_second"]/1e6), e["sum_sent"].get("retransmits"))'); chk "TCP $c, 4 streams" "${v% *} Mbit/s, ${v#* } retransmits" ge "${v% *}" 100; done
  for g in "" --gsro; do v=$(perf stat -x, -a -e cycles -o c.txt -- iperf3 -c "$PEER" -u -b 1200M -l 1200 -t 6 $g -J | python3 -I -c 'import json,sys; e=json.load(sys.stdin)["end"]["sum"]; print(round(e["bits_per_second"]/1e6), round(e["lost_percent"],2))'); row "UDP 1200-byte packets ${g:-without GSO/GRO}" info "${v% *} Mbit/s sent, ${v#* }% lost, $(awk -F, '/cycles/{printf "%.1f", $1/1e9}' c.txt) G cycles"; done
fi
echo "# done, system $(systemctl is-system-running), failed units $(systemctl --failed --no-legend | wc -l)"
