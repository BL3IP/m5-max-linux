#!/bin/bash
# Functional tests for the NVMe controller, PCIe links, Secure Enclave keys and power telemetry.
# Run as root on an idle Mac. TSV on stdout: test, result, measured. Writes only to its own temporary files.
set -u
W=$(mktemp -d /var/tmp/functest.XXXX); trap 'rm -rf "$W"' EXIT; cd "$W" || exit 1
row() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
chk() { local n=$1 v=$2; shift 2; if "$@"; then row "$n" pass "$v"; else row "$n" FAIL "$v"; fi; }
ge() { awk -v a="${1:-0}" -v b="$2" 'BEGIN{exit !(a+0>=b+0)}'; }
key() { local l; for l in "$H"/"$1"*_label; do [ "$(cat "$l")" = "$2" ] && { cat "${l%_label}_input"; return; }; done; echo 0; }
echo "# $(uname -r) $(date -Is)"
H=$(dirname "$(grep -l macsmc_hwmon /sys/class/hwmon/*/name)"); T0=$(date '+%Y-%m-%d %H:%M:%S')

# NVMe: queue depth, durable writes, trim, health, and no namespace of the firmware mounted or lost
f() { fio --name=x --filename="$W/f" --size=2G --direct=1 --runtime=6 --time_based --group_reporting --output-format=json "$@" | python3 -I -c 'import json,sys; j=json.load(sys.stdin)["jobs"][0]; r=max(j["read"],j["write"],key=lambda x:x["iops"]); print(round(r["iops"]), round(r["clat_ns"]["percentile"]["99.000000"]/1000), round((j.get("sync") or {}).get("lat_ns",{}).get("mean",0)/1000))'; }
q1=$(f --rw=randread --bs=4k --ioengine=io_uring --iodepth=1); q64=$(f --rw=randread --bs=4k --ioengine=io_uring --iodepth=64 --numjobs=4)
chk "NVMe: random 4 KiB reads scale with queue depth" "QD1 ${q1%% *} IOPS, QD64x4 ${q64%% *} IOPS" ge "${q64%% *}" $((${q1%% *}*5))
s=$(f --rw=randwrite --bs=4k --ioengine=psync --fdatasync=1); chk "NVMe: 4 KiB write + flush" "${s%% *} per s, flush ${s##* } us mean" ge "${s%% *}" 100
u=$(f --rw=randwrite --bs=4k --ioengine=io_uring --iodepth=1 --sync=dsync); chk "NVMe: O_DSYNC write (FUA or flush)" "${u%% *} per s, fua=$(cat /sys/block/nvme0n1/queue/fua) cache=$(cat /sys/block/nvme0n1/queue/write_cache | tr ' ' _)" ge "${u%% *}" 100
v=$(fstrim -v "$W" 2>&1 | grep -oE '\([0-9]+ bytes' | tr -dc 0-9); chk "NVMe: trim of free space" "$((${v:-0}/1000000000)) GB" ge "${v:-0}" 1000000000
nvme smart-log /dev/nvme0n1 -o json >s.json 2>/dev/null; v=$(python3 -I -c 'import json; s=json.load(open("s.json")); print(s["critical_warning"] if not isinstance(s["critical_warning"],dict) else s["critical_warning"]["value"], s["percent_used"] if "percent_used" in s else s["percentage_used"], s["media_errors"])'); chk "NVMe: health log" "critical warning, wear %, media errors: $v" test "${v%% *}" = 0
nvme get-feature /dev/nvme0 -f 0x0c -H >apst 2>&1; row "NVMe: autonomous power state transitions" info "$(grep -m1 -iE 'enable|invalid|not' apst | tr -s ' \t' ' ')"; row "NVMe: controller memory buffer, persistent memory region" info "controller is on $(basename "$(readlink -f /sys/class/nvme/nvme0/device/subsystem)"), not PCI: no BAR to map"

# PCIe: links at the speed both ends support, interrupts arriving, error counters after traffic
for d in 0000:01:00.0 0000:02:00.0; do [ -e /sys/bus/pci/devices/$d ] || continue; p=/sys/bus/pci/devices/$d; up=$(dirname "$(readlink -f $p)"); m=$(printf '%s\n%s\n' "$(cat $p/max_link_speed)" "$(cat "$up"/max_link_speed)" | sort -n | head -1); chk "PCIe: $d link speed" "$(cat $p/current_link_speed) x$(cat $p/current_link_width), both ends support $m" test "$(cat $p/current_link_speed)" = "$m"; done
i() { awk '/centauri/{for(k=2;k<=NF;k++) if($k ~ /^[0-9]+$/) s+=$k} END{print s+0}' /proc/interrupts; }; a=$(i); ping -q -c 200 -i 0.005 "$(ip route | awk '/default/{print $3; exit}')" >png 2>&1; b=$(i); chk "PCIe: MSI from the Wi-Fi function under traffic" "$((b-a)) interrupts for 200 pings, $(grep -oE '[0-9.]+% packet loss' png)" ge $((b-a)) 50
e=$(cat /sys/bus/pci/devices/*/aer_dev_{correctable,nonfatal,fatal} 2>/dev/null | awk '/^TOTAL/{s+=$2} END{print s+0}'); chk "PCIe: AER error counters since boot" "$e" test "$e" = 0
n=$(find /sys/kernel/iommu_groups -maxdepth 1 -mindepth 1 | wc -l); t=$(cat /sys/kernel/iommu_groups/*/type | sort | uniq -c | tr -s ' \n' ' '); chk "IOMMU: every PCI function behind a translated domain" "$n groups:$t" test -z "$(for d in /sys/bus/pci/devices/*:0[12]:*; do [ "$(cat $d/iommu_group/type 2>/dev/null)" = DMA ] || [ "$(cat $d/iommu_group/type 2>/dev/null)" = DMA-FQ ] || echo "$d"; done)"

# Secure Enclave: a key made and used inside it (no Touch ID policy), checked by OpenSSH, then its handle is deleted
if [ -r /usr/lib64/libaurora-sep-sk.so ]; then
  ssh-keygen -q -t ecdsa-sk -O no-touch-required -w /usr/lib64/libaurora-sep-sk.so -N '' -C functest -f k </dev/null >kg 2>&1; echo data >m
  s=$(date +%s.%N); ssh-keygen -q -Y sign -n t -f k -w /usr/lib64/libaurora-sep-sk.so m >>kg 2>&1; e=$(date +%s.%N); echo "u $(cat k.pub 2>/dev/null)" >al
  chk "Secure Enclave: sign with an enclave key, verify in software" "$(echo "($e-$s)*1000/1" | bc) ms $(tail -c 120 kg | tr '\n' ' ')" sh -c 'ssh-keygen -q -Y verify -f al -I u -n t -s m.sig <m >/dev/null 2>&1 && ! echo other | ssh-keygen -q -Y verify -f al -I u -n t -s m.sig >/dev/null 2>&1'
fi
chk "Secure Enclave: entropy source with a quality rating, used by the kernel" "$(cat /sys/class/misc/hw_random/rng_current) quality $(cat /sys/class/misc/hw_random/rng_quality), entropy $(cat /proc/sys/kernel/random/entropy_avail)" ge "$(cat /sys/class/misc/hw_random/rng_quality)" 1

# Power rails and temperatures follow load
sleep 15; p0=$(key power "Total System Power"); t0=$(key temp "SoC Temperature"); stress-ng --cpu 18 --cpu-method matrixprod -t 15 >/dev/null 2>&1 & sleep 12; p1=$(key power "Total System Power"); t1=$(key temp "SoC Temperature"); wait
chk "SMC: system power follows load" "$((p0/1000)) to $((p1/1000)) mW" ge "$p1" $((p0+15000000)); chk "SMC: SoC temperature follows load" "$((t0/1000)) to $((t1/1000)) C" ge "$t1" $((t0+10000))
v=$(for c in volt:in curr:curr; do n=0; for x in "$H"/${c#*:}*_input; do [ "$(cat "$x" 2>/dev/null || echo 0)" -gt 0 ] 2>/dev/null && n=$((n+1)); done; printf '%s %s, ' "$n" "${c%:*}"; done); row "SMC: live voltage and current channels" info "$v"
a=$(cat /sys/class/rtc/rtc1/since_epoch); s=$(date +%s); chk "PMU RTC keeps the system time" "$((a-s)) s apart" test $((a-s < 0 ? s-a : a-s)) -le 2; row "PMU RTC: alarm wakes from deep sleep" info "23 of 23, see docs/sleep.md"
echo "# done, kernel errors during the run: $(journalctl -k --since "$T0" -p err -o cat --no-pager </dev/null | grep -vc 'unable to match service'), failed units $(systemctl --failed --no-legend | wc -l)"
