#!/bin/bash
# Functional tests, second set: crypto, containers, flash and NVRAM, BPF, audit, seccomp, file systems, idle and
# scheduling, GPU, browser, V4L2 conformance. One TSV line per test (test, result, measured); results are pass, FAIL, info, skip.
#   sudo DESK=<desktop user> UNPACKED=<folder> bash m5-functest-extra.sh [test...]     without names: all of them
# UNPACKED holds test-only packages, unpacked with rpm2cpio instead of installed: qemu-user-static-x86 in qemu/, duperemove and
# google-crc32c in dupe/, wireguard-tools in wg/, v4l-utils-devel-tools in v4l/, chromium-headless and -common in chr/,
# alsa-lib-devel in alsa/. Tests whose tool is missing are skipped or say so.
# Every test undoes what it changes. Not run: the camera, the JPEG engines, anything audible, suspend, a restart.
set -u; export LC_ALL=C
[ "$(id -u)" = 0 ] || exit 1
P=${UNPACKED:-/var/tmp/unpacked}; W=$(mktemp -d /var/tmp/r2.XXXX); trap 'cd /; rm -rf --one-file-system "$W"' EXIT; trap 'exit 130' INT TERM; chmod 755 "$W"; cd "$W" || exit 1
row() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
chk() { local n=$1 v=$2; shift 2; if "$@"; then row "$n" pass "$v"; else row "$n" FAIL "$v"; fi; }
ge() { awk -v a="${1:-0}" -v b="$2" 'BEGIN{exit !(a+0>=b+0)}'; }
le() { awk -v a="${1:-x}" -v b="$2" 'BEGIN{exit !(a ~ /^[-0-9.]/ && a+0<=b+0)}'; }
calc() { awk "BEGIN{printf \"%.${2:-1}f\", $1}"; }
UNDO=(); later() { UNDO+=("$*"); }
undo() { local i; for ((i=${#UNDO[@]}-1; i>=0; i--)); do eval "${UNDO[i]}" >/dev/null 2>&1; done; UNDO=(); }
WIFI=$(iw dev 2>/dev/null | awk '/Interface/{print $2; exit}')
cpu() { awk '/^cpu /{i=$5+$6; t=0; for(k=2;k<=9;k++) t+=$k; print t-i, t}' /proc/stat; }

t_xts() { # 13: AES-XTS on one fast core; dm-crypt against the raw SSD
  local v i a b c0 c1 raw enc
  v=$(for i in 1 2 3; do taskset -c 12 cryptsetup benchmark -c aes-xts -s 512 2>/dev/null | awk '/aes-xts/{print $3, $5}'; done | sort -n | sed -n 2p)
  row "AES-XTS 512-bit on one P core" info "$v MiB/s (median of 3; mark 5 GB/s = 4768 MiB/s)"
  modprobe null_blk nr_devices=0 || return; later "modprobe -r null_blk"
  local d=/sys/kernel/config/nullb/bt; mkdir $d && later "rmdir $d"; echo 65536 >$d/size; echo 4096 >$d/blocksize; echo 0 >$d/memory_backed; echo 18 >$d/submit_queues; echo 1 >$d/power; later "echo 0 >$d/power"; sleep 1
  local n=/dev/bt; [ -b $n ] || n=/dev/$(ls -t /sys/block | grep -m1 nullb); [ -b "$n" ] || { row "dm-crypt" FAIL "no null device"; return; }; head -c 64 /dev/urandom >k
  cryptsetup open --type plain --cipher aes-xts-plain64 --key-size 512 --key-file k --sector-size 4096 --perf-no_read_workqueue --perf-no_write_workqueue "$n" btcrypt && later "cryptsetup close btcrypt" || return
  f() { fio --name=x --filename="$1" --readonly --rw=read --bs=1M --iodepth=32 --numjobs="$2" --direct=1 --ioengine=io_uring --runtime=6 --time_based --group_reporting --offset_increment=1G --output-format=json 2>/dev/null | python3 -I -c 'import json,sys; print("%.1f"%(json.load(sys.stdin)["jobs"][0]["read"]["bw_bytes"]/1e9))'; }
  raw=$(f /dev/nvme0n1p8 4); read -r a b < <(cpu); enc=$(f /dev/mapper/btcrypt 4); read -r c0 c1 < <(cpu)
  chk "dm-crypt AES-XTS reads as fast as the SSD delivers" "SSD $raw GB/s, dm-crypt $enc GB/s with $(calc "($c0-$a)/($c1-$b)*100" 0)% of 18 CPUs" ge "$enc" "$raw"; }

t_amd64() { # 23
  local q; q=$(find $P/qemu -name 'qemu-x86_64-static' | head -1); [ -n "$q" ] || { row amd64 skip "no emulator"; return; }
  printf '%s' ":bt-qemu:M::\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\x3e\\x00:\\xff\\xff\\xff\\xff\\xff\\xfe\\xfe\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:$q:FC" >/proc/sys/fs/binfmt_misc/register && later "echo -1 >/proc/sys/fs/binfmt_misc/bt-qemu"
  chcon -t bin_t "$q"; local v; v=$(timeout 100 podman run --rm --platform linux/amd64 docker.io/library/busybox:latest sh -c 'uname -m; echo $((6*7)); seq 1 100000 | md5sum | cut -c1-8' 2>p.err | paste -sd' ' -); chk "container: x86-64 program with a static emulator" "${v:-$(tail -1 p.err | cut -c1-90)}" test "$v" = "x86_64 42 $(seq 1 100000 | md5sum | cut -c1-8)"; podman rmi -f docker.io/library/busybox:latest >/dev/null 2>&1; }

t_flash() { # 150 152 153 276
  local m n t w=; for m in /sys/class/mtd/mtd[0-9]; do t=$(cat "$m/type"); n=$(cat "$m/name"); [ "$t" = nor ] && [ $(($(cat "$m/flags") & 0x400)) != 0 ] && w="$w $n"; done
  chk "only the NVRAM partition of the flash chip can be written" "writeable flash partitions:$w; others are RAM copies: $(grep -l ram /sys/class/mtd/mtd[0-9]/type | wc -l)" test "$w" = " nvram"
  chk "memory map: entries" "$(grep -c . /proc/iomem) lines, reserved $(grep -ci reserved /proc/iomem), RAM $(grep -c 'System RAM' /proc/iomem)" test "$(grep -ci 'reserved\|System RAM' /proc/iomem)" -lt 128
  umask 077; dd if=/dev/mtd3ro of=nv bs=64K status=none; python3 -I - nv <<'E'
import struct,sys,zlib
d=open(sys.argv[1],'rb').read(); B=[]; step=0x10000
for o in range(0,len(d),step):
    if d[o:o+4] in (b'3VVN',b'NVV3'):
        n,size,gen=struct.unpack_from('<III',d,o); st,fl,ver,_=d[o+12:o+16]; ss,cs=struct.unpack_from('<II',d,o+16)
        p=o+24; good=bad=0
        while p+36<=o+size and d[p:p+2]==b'\xaa\x55':
            state=d[p+2]; attr,nl,dl=struct.unpack_from('<III',d,p+4); crc,=struct.unpack_from('<I',d,p+32)
            data=d[p+36+nl:p+36+nl+dl]
            if state==0x7f: good,bad=(good+1,bad) if zlib.crc32(data)==crc else (good,bad+1)
            p+=36+nl+dl
        B.append((gen,o,ver,good,bad))
B.sort(); g=[b[0] for b in B]
print("NVRAM banks\t%s\t%d banks, version %s, generations rise by %s, newest: %s live variables with a right checksum, %s wrong"%("pass" if len(g)>1 and g[-1]-g[-2]==1 and B[-1][4]==0 and B[-1][3]>0 else "FAIL" if B else "skip",len(B),{b[2] for b in B},sorted({b-a for a,b in zip(g,g[1:])}),B[-1][3] if B else 0,B[-1][4] if B else 0))
E
  shred -u nv; }

t_seed() { # 147
  row "EFI random seed table" info "$(journalctl -k -b -o cat --no-pager | grep -q 'efi:.*RNG=' && echo present || echo absent); seeds in the device tree: $(ls /sys/firmware/devicetree/base/chosen | grep -cE 'rng-seed|kaslr-seed')"
  chk "random pool ready before user space" "crng at $(journalctl -k -b -o short-monotonic --no-pager | grep -m1 'crng init done' | grep -oE '[0-9]+\.[0-9]+' | head -1) s, first program at $(journalctl -k -b -o short-monotonic --no-pager | grep -m1 'Run /init' | grep -oE '[0-9]+\.[0-9]+' | head -1) s" sh -c 'journalctl -k -b -o cat --no-pager | awk "/crng init done/{a=NR} /Run .init/{b=NR} END{exit !(a && b && a<b)}"'; }

t_spectre() { # 79 233
  local o; o=$(sysctl -n kernel.unprivileged_bpf_disabled); row "vulnerabilities as shipped" info "$(grep -l '^Vulnerable' /sys/devices/system/cpu/vulnerabilities/* | xargs -n1 basename | paste -sd' ' -); unprivileged_bpf_disabled $o"
  [ "$o" = 0 ] && sysctl -q kernel.unprivileged_bpf_disabled=2 && later "sysctl -q kernel.unprivileged_bpf_disabled=0"; row "with unprivileged BPF off" info "spectre_v2: $(cat /sys/devices/system/cpu/vulnerabilities/spectre_v2); still open: $(grep -l '^Vulnerable' /sys/devices/system/cpu/vulnerabilities/* | xargs -r -n1 basename | paste -sd' ' -)"; }

t_bt() { # 246
  local a; a=$(timeout 5 btmgmt info </dev/null 2>/dev/null | grep -oE 'addr [0-9A-F:]+' | head -1 | cut -d' ' -f2)
  local v; v=$(python3 -I - "$a" <<'E'
import sys,os
a=bytes.fromhex(sys.argv[1].replace(':','')); hit=set()
for r,_,f in os.walk('/sys/firmware/devicetree/base'):
    if 'local-bd-address' in f:
        b=open(r+'/local-bd-address','rb').read(); hit.add('equal' if b[::-1]==a or b==a else 'different')
print(' '.join(sorted(hit)) or 'none')
E
); chk "Bluetooth address comes from the device tree" "${v:-?}" test "$v" = equal; }

t_gpuacct() { # 252 258
  local v; systemd-run -q --unit=bt-vk --collect vkmark --winsys headless -s 1280x720 -b clear:duration=9 2>/dev/null; sleep 1
  v=$(timeout 20 bpftrace -e 'tracepoint:aurora:aurora_kick { @[cgroup] = count(); } interval:s:4 { exit(); }' 2>g.err | grep -oE '@\[[0-9]+\]: [0-9]+' | tr -d '@[]' | sort -t' ' -k2 -rn | head -1); local id=${v%%:*} n=${v##* } c; c=$(stat -c %i /sys/fs/cgroup/system.slice/bt-vk.service 2>/dev/null); systemctl stop bt-vk 2>/dev/null
  chk "GPU submissions counted per cgroup" "$n in 4 s, cgroup $([ "$id" = "$c" ] && echo "is the test unit" || echo "is another one")" test "$id" = "$c" -a "${n:-0}" -gt 100
  i() { awk '/2302600000.mailbox-recv/{for(k=2;k<=19;k++) s+=$k} END{print s+0}' /proc/interrupts; }; local a b f; a=$(i); f=$(vkmark --winsys headless -s 1280x720 -b clear:duration=5 2>/dev/null | grep -oE 'FPS: [0-9]+' | head -1 | tr -dc 0-9); b=$(i); row "GPU interrupts per frame" info "$(calc "($b-$a)/(5*$f)" 2) at $f frames per s"; }

t_lsm() { # 324
  local c=/sys/fs/cgroup/bt-lsm a b x; mkdir $c && later "rmdir $c"; mkdir -p mnt mnt2; bpftool btf dump file /sys/kernel/btf/vmlinux format c >vmlinux.h
  cat >l.c <<C
#include "vmlinux.h"
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>
char LICENSE[] SEC("license") = "GPL";
#define IN (bpf_get_current_cgroup_id() == $(stat -c %i $c)ULL)
SEC("lsm/sb_mount") int BPF_PROG(m1, const char *d, const struct path *p, const char *t, unsigned long f, void *x, int ret) { return ret ? ret : IN ? -1 : 0; }
SEC("lsm/move_mount") int BPF_PROG(m2, const struct path *f, const struct path *t, int ret) { return ret ? ret : IN ? -1 : 0; }
SEC("lsm/bprm_check_security") int BPF_PROG(m3, struct linux_binprm *b, int ret) { char n[24]; if (ret || !IN) return ret; bpf_probe_read_kernel_str(n, sizeof n, b->filename); return __builtin_memcmp(n, "/usr/bin/false", 14) ? 0 : -1; }
C
  clang -O2 -g -target bpf -D__TARGET_ARCH_arm64 -I. -c l.c -o l.o 2>l.err || { row "BPF LSM" FAIL "$(grep -m1 error l.err)"; return; }
  mkdir -p /sys/fs/bpf/bt; later "rm -rf /sys/fs/bpf/bt"; bpftool prog loadall l.o /sys/fs/bpf/bt/l autoattach 2>l.err || { row "BPF LSM" FAIL "$(tail -1 l.err)"; return; }
  t() { mount -t tmpfs none "$W/mnt" 2>/dev/null && { umount "$W/mnt"; echo allowed; } || echo refused; mount --bind /etc "$W/mnt2" 2>/dev/null && { umount "$W/mnt2"; echo allowed; } || echo refused; /usr/bin/false 2>/dev/null; [ $? = 126 ] && echo refused || echo allowed; }
  a=$( (echo $BASHPID >$c/cgroup.procs; t) | paste -sd' ' -); b=$(t | paste -sd' ' -)
  chk "BPF LSM refuses mounts, bind mounts and one program in one cgroup only" "inside $a, outside $b" test "$a|$b" = "refused refused refused|allowed allowed allowed"; }

t_devices() { # 324: device access of a container, with and without SELinux in the way
  local o v m; m=$(python3 -I -c 'import os; s=os.stat("/dev/nvme0n1"); print(os.major(s.st_rdev), os.minor(s.st_rdev))')
  for o in "" "--security-opt label=disable"; do v=$(podman run --rm $o --cap-add MKNOD registry.fedoraproject.org/fedora-minimal:latest sh -c "mknod /tmp/d b $m && test -b /tmp/d && echo made; dd if=/tmp/d of=/dev/null bs=4096 count=1 2>&1 | head -1" 2>&1 | paste -sd' ' -); chk "container cannot open the SSD through its own device node${o:+ (SELinux off for it)}" "$(cut -c1-110 <<<"$v")" grep -qE 'denied|not permitted' <<<"$v"; done; }

t_caps() { # 423
  cat >c.c <<'C'
#include <errno.h>
#include <linux/bpf.h>
#include <linux/perf_event.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>
int main(void) {
	struct bpf_insn in[] = { { .code = BPF_ALU64 | BPF_MOV | BPF_K, .dst_reg = 0, .imm = 0 }, { .code = BPF_JMP | BPF_EXIT } };
	union bpf_attr a; memset(&a, 0, sizeof a); a.prog_type = BPF_PROG_TYPE_TRACEPOINT; a.insns = (unsigned long)in; a.insn_cnt = 2; a.license = (unsigned long)"GPL";
	int p = syscall(SYS_bpf, BPF_PROG_LOAD, &a, sizeof a), e = p < 0 ? errno : 0; struct perf_event_attr t = { .type = PERF_TYPE_SOFTWARE, .size = sizeof t, .config = PERF_COUNT_SW_CPU_CLOCK };
	int f = syscall(SYS_perf_event_open, &t, -1, 0, -1, 0), g = f < 0 ? errno : 0; printf("%d %d %d\n", (int)getuid(), e, g); return 0; }
C
  gcc -O1 -o /usr/local/bin/bt-caps c.c && later "rm -f /usr/local/bin/bt-caps" || return; restorecon /usr/local/bin/bt-caps 2>/dev/null
  local a b; a=$(systemd-run -q --pipe --wait -p User=nobody -p "AmbientCapabilities=CAP_BPF CAP_PERFMON" -p "CapabilityBoundingSet=CAP_BPF CAP_PERFMON" -p NoNewPrivileges=yes /usr/local/bin/bt-caps); b=$(systemd-run -q --pipe --wait -p User=nobody -p CapabilityBoundingSet= /usr/local/bin/bt-caps)
  chk "service with only CAP_BPF and CAP_PERFMON loads a tracing program and samples all CPUs" "with (uid, load, sample): $a; without: $b" test "${a#* }" = "0 0" -a "${b#* }" != "0 0"; }

t_tel() { local v; v=$(nvme id-ctrl /dev/nvme0 -o json 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["lpa"])'); if [ $((${v:-0} & 8)) = 0 ]; then row "NVMe telemetry log" info "controller does not offer it (log page attributes $v, bit 3 clear); not requested"; else row "NVMe telemetry log" info "offered, attributes $v"; fi
  row "NVMe log pages offered" info "$(nvme supported-log-pages /dev/nvme0 2>&1 | grep -ciE '^\s*(LID|0x)')"; }   # 424

t_iter() { # 291
  bpftool btf dump file /sys/kernel/btf/vmlinux format c >vmlinux.h; printf '%s\n' '#include "vmlinux.h"' '#include <bpf/bpf_helpers.h>' '#include <bpf/bpf_tracing.h>' 'char LICENSE[] SEC("license") = "GPL";' 'SEC("iter/task") int tasks(struct bpf_iter__task *c) { struct task_struct *t = c->task; if (t) BPF_SEQ_PRINTF(c->meta->seq, "%d %d\n", t->pid, t->tgid); return 0; }' >i.c
  clang -O2 -g -target bpf -D__TARGET_ARCH_arm64 -I. -c i.c -o i.o 2>i.err || { row "BPF iterator" FAIL "$(grep -m1 error i.err)"; return; }
  mkdir -p /sys/fs/bpf/bt2; later "rm -rf /sys/fs/bpf/bt2"; bpftool iter pin i.o /sys/fs/bpf/bt2/tasks 2>i.err || { row "BPF iterator" FAIL "$(tail -1 i.err | cut -c1-150)"; return; }
  local v n a b c; a=$(date +%s%N); v=$(wc -l </sys/fs/bpf/bt2/tasks); b=$(date +%s%N); n=$(cat /proc/[0-9]*/task/*/stat 2>/dev/null | wc -l); c=$(date +%s%N); chk "BPF iterator lists the tasks" "$v against $n in /proc; $(calc "($b-$a)/1e6") ms against $(calc "($c-$b)/1e6") ms" test $((v > n ? v-n : n-v)) -le 20; }

t_cpumap() { # 295
  ip netns add r2a && later "ip netns del r2a"; ip netns add r2b && later "ip netns del r2b"; ip -n r2b link add r2h type veth peer name r2p netns r2a || return; ip -n r2b addr add 10.98.0.1/24 dev r2h; ip -n r2b link set r2h up; ip -n r2a addr add 10.98.0.2/24 dev r2p; ip -n r2a link set r2p up; nsenter --net=/run/netns/r2a ethtool -K r2p tx off >/dev/null 2>&1
  printf '%s\n' '#include "vmlinux.h"' '#include <bpf/bpf_helpers.h>' 'char LICENSE[] SEC("license") = "GPL";' 'struct { __uint(type, BPF_MAP_TYPE_CPUMAP); __uint(max_entries, 18); __type(key, __u32); __type(value, struct bpf_cpumap_val); } cpus SEC(".maps");' 'SEC("xdp") int tocpu(struct xdp_md *c) { void *d = (void *)(long)c->data, *e = (void *)(long)c->data_end; __u8 *p = d; if (d + 38 > e) return XDP_PASS; return bpf_redirect_map(&cpus, 5 + ((p[34] ^ p[35]) & 1), 0); }' >x.c
  [ -s vmlinux.h ] || bpftool btf dump file /sys/kernel/btf/vmlinux format c >vmlinux.h; clang -O2 -g -target bpf -D__TARGET_ARCH_arm64 -I. -c x.c -o x.o 2>x.err || { row cpumap FAIL "$(grep -m1 error x.err)"; return; }
  mkdir -p /sys/fs/bpf/bt3; later "rm -rf /sys/fs/bpf/bt3"; bpftool prog load x.o /sys/fs/bpf/bt3/p pinmaps /sys/fs/bpf/bt3 2>x.err || { row cpumap FAIL "$(tail -1 x.err)"; return; }
  local q; for q in 5 6; do bpftool map update pinned /sys/fs/bpf/bt3/cpus key $q 0 0 0 value 0 8 0 0 0 0 0 0; done; nsenter --net=/run/netns/r2b ip link set r2h xdpdrv pinned /sys/fs/bpf/bt3/p || { row cpumap FAIL "attach"; return; }
  ip netns exec r2b iperf3 -s -D -1 -p 5209 >/dev/null; sleep 0.5
  timeout 8 bpftrace -e 'tracepoint:xdp:xdp_cpumap_kthread { @[cpu] = sum(args.processed); } interval:s:6 { exit(); }' >x.txt 2>/dev/null & sleep 2; ip netns exec r2a iperf3 -c 10.98.0.1 -p 5209 -P 8 -t 3 >ip.txt 2>&1; wait $!
  chk "XDP spreads flows over the chosen CPUs 5 and 6" "$(grep -oE '@\[[0-9]+\]: [0-9]+' x.txt | paste -sd' ' -), $(awk '/SUM.*receiver/{print $6,$7}' ip.txt)" test "$(grep -oE '@\[[0-9]+\]' x.txt | sort | paste -sd' ' -)" = "@[5] @[6]" -a "$(awk '/SUM.*receiver/{print int($6)}' ip.txt | grep . || echo 0)" -ge 1; }

t_audit() { # 283 448
  auditctl -l | grep -q 'never,task' && auditctl -d never,task >/dev/null && later "auditctl -a never,task"; auditctl -a always,exit -F arch=b64 -S execve -F path=/usr/bin/true -k bt-exec >/dev/null 2>&1 && later "auditctl -d always,exit -F arch=b64 -S execve -F path=/usr/bin/true -k bt-exec"; mkdir -p wd; auditctl -w "$W/wd" -p wa -k bt-file >/dev/null 2>&1 && later "auditctl -W $W/wd -p wa -k bt-file"
  systemd-run -q --wait /usr/bin/true; systemd-run -q --wait /usr/bin/touch "$W/wd/x"; sleep 2; local a b; a=$(ausearch --input-logs -k bt-exec --start recent 2>/dev/null | grep -c '^type=SYSCALL'); b=$(ausearch --input-logs -k bt-file --start recent 2>/dev/null | grep -c '^type=SYSCALL.*touch'); chk "audit records a program start and a file change" "$a and $b" test "$a" -ge 1 -a "$b" -ge 1; }

t_seccomp() { # 127
  cat >s.c <<'C'
#define _GNU_SOURCE
#include <errno.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static double run(void) { double b = 1e9; for (int r = 0; r < 5; r++) { int n = 2000000; double s = now(); for (int i = 0; i < n; i++) syscall(SYS_getppid); double x = (now() - s) / n * 1e9; if (x < b) b = x; } return b; }
int main(int c, char **v) {
	int k = atoi(v[1]); cpu_set_t s; CPU_ZERO(&s); CPU_SET(12, &s); sched_setaffinity(0, sizeof s, &s); double x = run(); struct sock_filter f[1002]; f[0] = (struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 0);
	for (int i = 0; i < k; i++) { f[1 + 2 * i] = (struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 1000 + i, 0, 1); f[2 + 2 * i] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM); }
	f[1 + 2 * k] = (struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW); struct sock_fprog p = { 2 + 2 * k, f }; prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &p)) return 1; printf("%.1f %.1f\n", x, run()); return 0; }
C
  gcc -O2 -o s s.c || return; local a b; a=$(./s 1); b=$(./s 200); row "getppid on a P core: no filter, 1 rule; no filter, 200 rules" info "$a; $b ns"; read -r x y <<<"$b"; chk "seccomp filter with 200 rules adds below 30 ns" "$(calc "$y-$x") ns (1 rule: $(calc "${a#* }-${a% *}") ns)" le "$(calc "$y-$x")" 30; }

t_smc() { local o w r; o=$(timeout 45 bpftrace -e 'kprobe:apple_smc_write, kprobe:apple_smc_write_atomic, kprobe:apple_smc_write_noirq { @w = count(); } kprobe:apple_smc_read { @r = count(); } interval:s:30 { exit(); }' 2>&1); w=$(grep -oE '@w: [0-9]+' <<<"$o" | tr -dc 0-9); r=$(grep -oE '@r: [0-9]+' <<<"$o" | tr -dc 0-9); chk "power controller in 30 s of idle: writes below 5 per second" "${w:-0} writes, ${r:-0} reads" test "${r:-0}" -gt 0 -a "${w:-0}" -le 150; }   # 276

t_regs() { local o; o=$(bpftrace -e 'BEGIN { $c = (struct cpuinfo_arm64 *)percpu_kaddr("cpu_data", 12); if ($c != 0) { printf("%lx %lx %lx %lx %lx\n", $c->reg_id_aa64dfr0, $c->reg_id_aa64pfr0, $c->reg_id_aa64pfr1, $c->reg_id_aa64mmfr1, $c->reg_id_aa64isar2); } exit(); }' 2>&1 | grep -E '^[0-9a-f]+ [0-9a-f]+ ' ); python3 -I - $o <<'E'
import sys
d,p0,p1,m1,i2=[int(x,16) for x in sys.argv[1:]]; f=lambda v,b:v>>b&15
print("CPU features as the hardware reports them\tinfo\tBRBE %d, SPE %d, SSBS %d, MTE %d, MTE_frac %d, CSV2 %d, CSV3 %d, MPAM %d, ECBHB %d, CLRBHB %d"%(f(d,52),f(d,32),f(p1,4),f(p1,8),f(p1,40),f(p0,56),f(p0,60),f(p0,40),f(m1,60),f(i2,28)))
E
}

DESK=${DESK:-nobody}
pwu() { runuser -u "$DESK" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$DESK")" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u "$DESK")/bus" "$@"; }

t_wg() { # 13: WireGuard between two network namespaces
  local wg a b n; wg=$(find $P/wg -name wg -type f | head -1); [ -n "$wg" ] || { row wireguard skip "no wg tool"; return; }
  for n in wa wb; do ip netns add $n && later "ip netns del $n"; done; ip -n wa link add v0 type veth peer name v0 netns wb; ip -n wa addr add 10.97.0.1/24 dev v0; ip -n wb addr add 10.97.0.2/24 dev v0; umask 077
  for n in wa wb; do ip -n $n link set v0 up; ip -n $n link set lo up; "$wg" genkey >$n.key; "$wg" pubkey <$n.key >$n.pub; ip -n $n link add wg0 type wireguard || return; done
  ip netns exec wa "$wg" set wg0 listen-port 5555 private-key wa.key peer "$(cat wb.pub)" allowed-ips 10.96.0.2/32 endpoint 10.97.0.2:5555; ip netns exec wb "$wg" set wg0 listen-port 5555 private-key wb.key peer "$(cat wa.pub)" allowed-ips 10.96.0.1/32 endpoint 10.97.0.1:5555
  ip -n wa addr add 10.96.0.1/24 dev wg0; ip -n wb addr add 10.96.0.2/24 dev wg0; for n in wa wb; do ip -n $n link set wg0 up; done; ip netns exec wb iperf3 -s -D -1 >/dev/null; sleep 0.5; read -r a b < <(cpu)
  local v; v=$(ip netns exec wa iperf3 -c 10.96.0.2 -t 6 -P 4 | awk '/SUM.*receiver/{print $6}'); local c d; read -r c d < <(cpu); chk "WireGuard tunnel faster than a 10 Gbit/s line" "${v:-0} Gbit/s, sending and receiving together $(calc "($c-$a)/($d-$b)*100" 0)% of 18 CPUs" ge "${v:-0}" 10; }

t_rnd() { # 175: page size and random access, 8 and 64 GB
  cat >rnd.c <<'C'
#define _GNU_SOURCE
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
int main(int c, char **v) { cpu_set_t p; CPU_ZERO(&p); CPU_SET(12, &p); sched_setaffinity(0, sizeof p, &p); size_t z = strtoul(v[1], 0, 0) << 30, h = 32ul << 20; char *a = mmap(0, z + h, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); a = (char *)(((uintptr_t)a + h - 1) & ~(h - 1)); madvise(a, z, atoi(v[2]) ? MADV_HUGEPAGE : MADV_NOHUGEPAGE); memset(a, 0, z);
	uint64_t x = 88172645463325252ull, s = 0; double t = now(); int n = 20000000; for (int i = 0; i < n; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; s = a[(x + s) & (z - 1)]; } printf("%.1f\n", (now() - t) / n * 1e9); return (int)s; }
C
  gcc -O2 -o rnd rnd.c || return; local d=/sys/kernel/mm/transparent_hugepage f o g a b c; for f in $d/hugepages-*/enabled; do o=$(grep -oE '\[[a-z]+\]' "$f" | tr -d '[]'); later "echo $o >$f"; done
  for g in 8 64; do [ "$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)" -gt $((g + 20)) ] || continue; a=$(./rnd $g 0); for f in $d/hugepages-*/enabled; do echo never >"$f"; done; echo always >$d/hugepages-2048kB/enabled; b=$(./rnd $g 1); echo never >$d/hugepages-2048kB/enabled; echo always >$d/hugepages-32768kB/enabled; c=$(./rnd $g 1)
    chk "random reads over $g GB: 2 MB pages at least 20% faster than 16 KB" "16 KB $a ns, 2 MB $b ns, 32 MB $c ns" ge "$(calc "$a/$b" 3)" 1.2; done; }

t_teo() { # 361
  local f=/sys/devices/system/cpu/cpuidle/current_governor o r g; o=$(cat $f); later "echo $o >$f"; m() { cyclictest -q -m -p 80 -t 18 -a -i 1000 -D 12 | awk '{for(i=1;i<=NF;i++){if($i=="Avg:")a+=$(i+1); if($i=="Max:"&&$(i+1)>m)m=$(i+1)}} END{printf "%.1f/%d", a/NR, m}'; }; local pw=; for r in $(grep -l 'Total System Power' /sys/class/hwmon/hwmon*/power*_label); do pw=${r%_label}_input; done
  local out=; for g in menu teo teo menu menu teo teo menu; do echo $g >$f; sleep 1; ( for r in $(seq 1 10); do cat "$pw"; sleep 1; done | awk '{s+=$1} END{printf "%d", s/NR/1000}' >p.$g ) & out="$out $g $(m)"; wait; out="$out $(cat p.$g)mW;"; done; row "idle governors, wake-up every 1 ms on all CPUs: average/worst us, power" info "$out (active: $o)"; }

t_wq() { # 116
  local m=0 c f=/sys/devices/virtual/workqueue/cpumask o r a= b=; for c in /sys/devices/system/cpu/cpu[0-9]*; do [ "$(cat "$c/cpu_capacity")" -lt 1024 ] && m=$((m | 1 << ${c##*cpu})); done; o=$(cat $f); later "echo $o >$f"
  lat() { cyclictest -q -m -p 80 -t 6 -a 12-17 -i 500 -D 10 | awk -F'Max:' '{if($2+0>m)m=$2+0} END{print m+0}'; }
  fio --name=w --directory="$W" --rw=randwrite --bs=16k --size=512M --numjobs=4 --iodepth=16 --ioengine=io_uring --time_based --runtime=90 --cpus_allowed=0-11 >/dev/null 2>&1 & local j=$!; sleep 3
  for r in 1 2 3; do echo "$o" >$f; a="$a $(lat)"; printf '%x' $m >$f; b="$b $(lat)"; done; kill $j 2>/dev/null; wait; local x y; x=$(tr ' ' '\n' <<<"$a" | grep . | sort -n | sed -n 2p); y=$(tr ' ' '\n' <<<"$b" | grep . | sort -n | sed -n 2p); chk "kernel work kept off the P cores: worst wake-up there is no worse" "before$a us, with the mask$b us (medians $x and $y)" le "$y" "$x"; }

t_cow() { # 387
  cat >cow.c <<'C'
#define _GNU_SOURCE
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
int main(void) { size_t z = 2ul << 30; atomic_int *g = mmap(0, 16384, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0); double *r = (double *)(g + 64); for (int p = 0; p < 18; p++) if (!fork()) { cpu_set_t s; CPU_ZERO(&s); CPU_SET(p, &s); sched_setaffinity(0, sizeof s, &s); char *a = mmap(0, z, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0); madvise(a, z, MADV_NOHUGEPAGE); memset(a, 1, z); pid_t k = fork(); if (!k) { atomic_fetch_add(g, 1); while (atomic_load(g) < 18); double t = now(); for (size_t i = 0; i < z; i += 16384) a[i] = 2; r[p] = now() - t; _exit(0); } waitpid(k, 0, 0); _exit(0); }
	while (wait(0) > 0); double m = 0; for (int i = 0; i < 18; i++) if (r[i] > m) m = r[i]; printf("%.0f %.0f\n", 18.0 * z / m / 1e9, 18.0 * z / 16384 / m); return 0; }
C
  gcc -O2 -o cow cow.c || return; local r; read -r -a r <<<"$(./cow)"; row "copy-on-write faults on all 18 CPUs" info "${r[0]} GB/s copied (that much read and written each), ${r[1]} faults per s"; }

t_dedupe() { # 412
  local d; d=$(find $P/dupe -name duperemove -type f | head -1); mkfs.xfs -V >/dev/null; truncate -s 6G x.img; mkfs.xfs -q -b size=16384 -m reflink=1 x.img && mkdir -p xm && mount -o loop x.img xm || return; later "umount $W/xm"
  head -c 1G /dev/urandom >xm/a; cp --reflink=never xm/a xm/b; sync; local a b; a=$(df --output=used -k xm | tail -1); LD_LIBRARY_PATH=$(dirname "$(find $P/dupe -name 'libcrc32c.so.1*' | head -1)") "$d" -dhr xm >dd.txt 2>&1; sync; b=$(df --output=used -k xm | tail -1); chk "duperemove on 16 KB XFS: two equal 1 GB files share their blocks" "$(((a - b) / 1024)) MB freed, files $(cmp -s xm/a xm/b && echo equal || echo differ)" test $((a - b)) -ge 1000000 -a "$(cmp -s xm/a xm/b && echo 1)" = 1
  local v; v=$(fio --name=s --filename=xm/f --size=1G --rw=randwrite --bs=16k --iodepth=32 --ioengine=io_uring --sqthread_poll=1 --direct=1 --verify=crc32c --do_verify=1 --verify_fatal=1 --output-format=json 2>f.err | python3 -I -c 'import json,sys; j=json.load(sys.stdin)["jobs"][0]; print(j["error"], round(j["write"]["iops"]), round(j["read"]["iops"]))'); umount xm; chk "io_uring with a polling thread on 16 KB XFS, data verified, file system clean" "error, write and read IOPS: $v" test "${v%% *}" = 0 -a "$(xfs_repair -n x.img >/dev/null 2>&1; echo $?)" = 0; rm -f x.img; }   # 65

t_btrfs() { # 65
  truncate -s 4G b.img; mkfs.btrfs -q -s 16384 -d dup -m dup b.img && mkdir -p bm && mount -o loop b.img bm || return; later "umount $W/bm"; head -c 256M /dev/urandom >bm/a; sync; local a b s l p; s=$(md5sum <bm/a); a=$(df --output=used -k bm | tail -1); cp --reflink=always bm/a bm/b; sync; b=$(df --output=used -k bm | tail -1); chk "btrfs 16 KB sectors: reflink copy of 256 MB" "$((b - a)) KB more" test $((b - a)) -lt 4096
  l=$(($(filefrag -v bm/a | awk '$1=="0:"{gsub(/\./,"",$4); print $4}') * $(stat -f -c %S bm))); umount bm; p=$(btrfs inspect-internal dump-tree -t chunk b.img | python3 -I -c 'import re,sys
l=int(sys.argv[1]); c=None
for x in sys.stdin:
    m=re.search(r"CHUNK_ITEM (\d+)\)",x)
    if m: c=int(m.group(1)); n=0
    m=re.search(r"length (\d+) owner",x)
    if m: n=int(m.group(1))
    m=re.search(r"stripe 0 devid \d+ offset (\d+)",x)
    if m and c is not None and c<=l<c+n: print(int(m.group(1))+l-c); break' "$l"); [ -n "$p" ] || { row "btrfs scrub" FAIL "first copy not found"; return; }
  dd if=/dev/zero of=b.img bs=16384 seek=$((p / 16384)) count=4 conv=notrunc status=none; mount -o loop b.img bm; btrfs scrub start -B bm >sc.txt 2>&1; local v; v=$(grep -iE 'corrected|error' sc.txt | tr -s ' \n' ' '); chk "btrfs scrub repairs 64 KB overwritten in one copy" "$v; data $([ "$(md5sum <bm/a)" = "$s" ] && echo same || echo changed)" test "$(md5sum <bm/a)" = "$s" -a "$(btrfs scrub start -B bm 2>&1 | grep -c 'no errors found')" = 1; umount bm; chk "btrfs check afterwards" "exit $(btrfs check b.img >/dev/null 2>&1; echo $?)" btrfs check b.img >/dev/null 2>&1; rm -f b.img; }

t_seq() { # 374
  cat >q.c <<'C'
#include <alsa/asoundlib.h>
#include <poll.h>
#include <unistd.h>
#include <math.h>
int main(void) { snd_seq_t *s; if (snd_seq_open(&s, "default", SND_SEQ_OPEN_DUPLEX, 0)) return 1; int o = snd_seq_create_simple_port(s, "o", SND_SEQ_PORT_CAP_READ, SND_SEQ_PORT_TYPE_APPLICATION), i = snd_seq_create_simple_port(s, "i", SND_SEQ_PORT_CAP_WRITE, SND_SEQ_PORT_TYPE_APPLICATION), q = snd_seq_alloc_queue(s), N = 1000; snd_seq_set_client_pool_output(s, 1500); snd_seq_set_client_pool_input(s, 1500); snd_seq_set_output_buffer_size(s, 1 << 18); snd_seq_set_input_buffer_size(s, 1 << 18);
	snd_seq_event_t e; snd_seq_start_queue(s, q, 0); snd_seq_drain_output(s); for (int k = 0; k < N; k++) { snd_seq_ev_clear(&e); snd_seq_ev_set_source(&e, o); snd_seq_ev_set_dest(&e, snd_seq_client_id(s), i); snd_seq_real_time_t t = { 1 + k * 2 / 1000, (k * 2 % 1000) * 1000000 }; snd_seq_ev_schedule_real(&e, q, 0, &t); snd_seq_ev_set_noteon(&e, 0, k & 127, 1); if (snd_seq_event_output(s, &e) < 0) return 2; }
	snd_seq_drain_output(s); alarm(8); snd_seq_nonblock(s, 1); double f = 0, w = 0, lo = 1e18; int n = 0; static double d[2000]; while (n < N) { snd_seq_event_t *p; int e2; struct pollfd pf[4]; int np = snd_seq_poll_descriptors(s, pf, 4, POLLIN); while ((e2 = snd_seq_event_input(s, &p)) == -EAGAIN) if (poll(pf, np, 3000) == 0) { printf("%d 0 9999\n", n); return 0; } if (e2 < 0) { printf("%d 0 9998\n", n); return 0; } struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); d[n] = t.tv_sec * 1e6 + t.tv_nsec / 1e3 - n * 2000.0; if (d[n] < lo) lo = d[n]; n++; } for (int k = 0; k < N; k++) { f += d[k] - lo; if (d[k] - lo > w) w = d[k] - lo; } printf("%d %.0f %.0f\n", n, f / N, w); return 0; }
C
  gcc -O2 -I$P/alsa/usr/include -o q q.c /usr/lib64/libasound.so.2 2>q.err || { row "ALSA sequencer" FAIL "$(grep -m1 error q.err)"; return; }; modprobe snd_seq; modprobe snd_hrtimer; local r; read -r -a r <<<"$(chrt -f 40 ./q)"; chk "ALSA sequencer: 1000 events, 2 ms apart, within 1 ms" "${r[0]:-0} events, late by ${r[1]:-?} us on average, ${r[2]:-?} us at worst" test "${r[0]:-0}" = 1000 -a "${r[2]:-9999}" -lt 1000; }

t_spill() { # 187
  local b n s e="AURORA_MESA_DEBUG=shaderdb AGX_MESA_DEBUG=shaderdb MESA_SHADER_CACHE_DISABLE=1"; for b in $(vkmark -l 2>/dev/null | awk '/^\[Scene\]/{print $2}'); do env $e timeout 20 vkmark --winsys headless -s 1280x720 -b "$b:duration=1" 2>&1; done | grep -aoE '[0-9]+ inst.*[0-9]+:[0-9]+ spills:fills' >sp.txt
  pwu env $e timeout 100 mutter --headless --wayland --no-x11 --virtual-monitor 1920x1080@60 -- glmark2-es2-wayland --off-screen -b :duration=1 2>&1 | grep -aoE '[0-9]+ inst.*[0-9]+:[0-9]+ spills:fills' >sg.txt
  n=$(cat sp.txt sg.txt | wc -l); s=$(cat sp.txt sg.txt | grep -vc ' 0:0 spills'); chk "vkmark and glmark2: no shader spills registers to memory" "$(wc -l <sp.txt) Vulkan and $(wc -l <sg.txt) OpenGL shaders, $s with spills" test "$n" -ge 20 -a "$s" = 0; }

t_virtual() { # 84
  local v; v=$(pwu timeout 40 mutter --headless --wayland --no-x11 --virtual-monitor 1920x1080@120 -- sh -c 's=$(date +%s.%N); vkcube --c 1200 --present_mode 2 >/dev/null 2>&1; r=$?; e=$(date +%s.%N); echo "$r $(echo "1200/($e-$s)" | bc)"' 2>vm.err | tail -1); chk "virtual 120 Hz display without a monitor" "exit code and frames per s: ${v:-none} $(tail -1 vm.err | cut -c1-90)" test "${v%% *}" = 0 -a "${v##* }" -ge 115 -a "${v##* }" -le 125; }

t_browser() { # 93
  local c d u v; d=$(find $P/chr -type d -name chromium-browser | grep lib64 | head -1); c=$d/headless_shell; chmod -R a+rX $P/chr; cat >gl.html <<'H'
<canvas id=c></canvas><p id=o></p><script>
(async()=>{let g=c.getContext("webgl2"),x=g&&g.getExtension("WEBGL_debug_renderer_info"),r=g?g.getParameter(x?x.UNMASKED_RENDERER_WEBGL:g.RENDERER):"none",w="none";
if(g){g.clearColor(0.25,0.5,0.75,1);g.clear(g.COLOR_BUFFER_BIT);let p=new Uint8Array(4);g.readPixels(0,0,1,1,g.RGBA,g.UNSIGNED_BYTE,p);r+=" pixel "+p.join(",")}
try{let a=await navigator.gpu.requestAdapter();w=a?(a.info.vendor+" "+a.info.architecture+" "+a.info.description):"no adapter"}catch(e){w=""+e}o.textContent=r+" | WebGPU: "+w})()</script>
H
  chmod 644 gl.html; u=$(runuser -u "$DESK" -- mktemp -d /var/tmp/btchrome.XXXX) || return; later "rm -rf $u"; v=$(runuser -u "$DESK" -- env HOME="$u" LD_LIBRARY_PATH="$(dirname "$(find $P/dupe -name 'libcrc32c.so.1*' | head -1)"):$d" timeout 60 "$c" --no-sandbox --user-data-dir="$u" --use-gl=angle --use-angle=vulkan --enable-features=Vulkan,WebGPU --enable-unsafe-webgpu --ignore-gpu-blocklist --allow-file-access-from-files --virtual-time-budget=8000 --dump-dom "file://$W/gl.html" 2>ch.err | grep -oE '<p id="o">[^<]*' | cut -d'>' -f2); chk "Chromium: WebGL and WebGPU on the GPU" "${v:-$(tail -1 ch.err | cut -c1-150)}" grep -qi 'M5.*WebGPU: [a-z]' <<<"$v"; }

t_v4l2() { # 128: no streaming; not the camera, not the JPEG engines
  local c d n v; c=$(find $P/v4l -name v4l2-compliance -type f); for d in /dev/video[0-9]*; do n=$(cat "/sys/class/video4linux/${d##*/}/name"); case $n in *isp*|*jpeg*) continue;; esac; timeout 60 "$c" -d "$d" >"v.$n" 2>&1; v=$(grep -E '^Total' "v.$n" | sed 's/.*: Total/Total/'); chk "v4l2-compliance $n ${d##*/}" "${v:-no answer} $(grep -E 'fail:' "v.$n" | sed 's/^[ \t]*fail: //' | cut -c1-110 | sort -u | paste -sd'; ' -)" grep -q 'Failed: 0' "v.$n"; done; }

T=("$@"); [ ${#T[@]} -gt 0 ] || T=(xts wg amd64 flash seed spectre regs bt gpuacct lsm devices caps tel iter cpumap audit seccomp smc rnd cow dedupe btrfs seq teo wq spill virtual browser v4l2)
echo "# $(uname -r) $(date -Is) extra"; T0=$(date '+%Y-%m-%d %H:%M:%S')
for t in "${T[@]}"; do ( UNDO=(); trap undo EXIT; trap 'exit 130' INT TERM; "t_$t" ); done
echo "# done, kernel errors: $(journalctl -k -p err --since "$T0" -o cat --no-pager </dev/null | grep -c .), failed units $(systemctl --failed --no-legend | wc -l)"
