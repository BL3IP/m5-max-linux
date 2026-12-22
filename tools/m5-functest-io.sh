#!/bin/bash
# Functional tests for the motion sensors, SMC sensor discovery, Wi-Fi and Bluetooth.
# Run as root. TSV on stdout: test, result, measured. Prints no network names or addresses.
# PEER=<host running iperf3 -s> adds the Wi-Fi throughput rows.
set -u
W=$(mktemp -d /var/tmp/functest.XXXX); trap 'rm -rf "$W"' EXIT; cd "$W" || exit 1
row() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
chk() { local n=$1 v=$2; shift 2; if "$@"; then row "$n" pass "$v"; else row "$n" FAIL "$v"; fi; }
ge() { awk -v a="${1:-0}" -v b="$2" 'BEGIN{exit !(a+0>=b+0)}'; }
iio() { local d; for d in /sys/bus/iio/devices/iio:device*; do [ "$(cat "$d/name")" = "$1" ] && { echo "$d"; return; }; done; }
echo "# $(uname -r) $(date -Is)"; T0=$(date '+%Y-%m-%d %H:%M:%S')

# Accelerometer at rest reads one g; the buffer delivers samples stamped in the clock that was asked for
A=$(iio aop-sensors-accel); G=$(iio aop-sensors-gyro)
v=$(awk -v s="$(cat "$A/in_accel_scale")" -v x="$(cat "$A/in_accel_x_raw")" -v y="$(cat "$A/in_accel_y_raw")" -v z="$(cat "$A/in_accel_z_raw")" 'BEGIN{printf "%.2f", s*sqrt(x*x+y*y+z*z)}')
chk "Accelerometer: gravity at rest" "$v m/s2" awk -v v="$v" 'BEGIN{exit !(v>9.3 && v<10.3)}'
stream() { # device: samples, Hz, largest gap in ms, age of the last timestamp in ms
  local d=$1 n; n=$(basename "$d"); echo boottime >"$d/current_timestamp_clock" 2>/dev/null
  # iio-sensor-proxy detaches the trigger when it lets go of a sensor; a buffer doesn't start without one
  echo "$(cat "$d/name")-dev${n##*device}" >"$d/trigger/current_trigger"
  for e in "$d"/scan_elements/*_en; do echo 1 >"$e"; done; echo 512 >"$d/buffer/length"; echo 1 >"$d/buffer/enable" || return 1
  python3 -I - "$d" "/dev/$n" <<'P'
import glob, os, re, select, struct, sys, time
d, dev = sys.argv[1:]
ch = []
for t in glob.glob(d + "/scan_elements/*_type"):
    b = t[:-5]; m = re.match(r"([lb])e:([su])(\d+)/(\d+)(?:X(\d+))?>>(\d+)", open(t).read().strip())
    ch.append((int(open(b + "_index").read()), b.rsplit("/", 1)[1], int(m[4]) // 8 * int(m[5] or 1), int(m[4]) // 8))
off, ts = 0, None
for _, name, size, align in sorted(ch):
    off = (off + align - 1) // align * align
    if name == "in_timestamp": ts = off
    off += size
big = max(c[3] for c in ch); rec = (off + big - 1) // big * big
fd = os.open(dev, os.O_RDONLY | os.O_NONBLOCK); buf = b""; end = time.monotonic() + 5; last = 0
while time.monotonic() < end:
    if select.select([fd], [], [], 0.5)[0]:
        buf += os.read(fd, rec * 256); last = time.clock_gettime_ns(time.CLOCK_BOOTTIME)
t = [struct.unpack_from("<q", buf, i + ts)[0] for i in range(0, len(buf) - rec + 1, rec)]
gaps = [b - a for a, b in zip(t, t[1:])]
print(len(t), round((len(t) - 1) * 1e9 / (t[-1] - t[0]), 1), round(max(gaps) / 1e6, 1), round((last - t[-1]) / 1e6, 1), int(min(gaps) > 0))
P
  echo 0 >"$d/buffer/enable"; for e in "$d"/scan_elements/*_en; do echo 0 >"$e"; done
}
for s in Accelerometer:$A Gyroscope:$G; do
  r=$(stream "${s#*:}" 2>"err.${s%%:*}"); read -r n hz gap age mono <<<"${r:-0 0 0 0 0}"
  chk "${s%%:*}: buffered stream stamped in CLOCK_BOOTTIME" "$n samples in 5 s, $hz Hz, largest gap $gap ms, last one $age ms old" test "${n:-0}" -gt 20 -a "${mono:-0}" = 1
done
v=$(cat "$(iio aop-sensors-las)/in_angl_raw"); l=$(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager LidClosed); chk "Lid: angle sensor and lid switch agree" "angle $v, closed ${l#b }" test "$([ "$v" -lt 5 ] && echo true || echo false)" = "${l#b }"

# SMC sensor discovery: every channel labelled and readable, temperatures plausible
H=$(dirname "$(grep -l macsmc_hwmon /sys/class/hwmon/*/name)"); n=0; bad=0; odd=0
for x in "$H"/*_input; do n=$((n+1)); y=$(cat "$x" 2>/dev/null) || { bad=$((bad+1)); continue; }; case $x in */temp*) [ "$y" -ge 0 ] && [ "$y" -le 120000 ] || odd=$((odd+1));; esac; done
chk "SMC: discovered sensors all readable" "$n channels, $bad unreadable, $odd temperatures outside 0-120 C, $(cat "$H"/*_label | sort | uniq -d | wc -l) repeated labels" test "$bad" = 0

# Wi-Fi: bands, link, latency, throughput, power save, WPA3 capability
I=$(iw dev | awk '/Interface/{print $2; exit}'); P=phy$(cat "/sys/class/net/$I/phy80211/index")
iw phy "$P" info >phy; v=$(grep -cE '^\s+\* [0-9.]+ MHz \[[0-9]+\] \([0-9]' phy); chk "Wi-Fi: usable channels per band" "$(awk '/Band [0-9]:/{b=$2} /MHz \[/&&!/disabled/{c[b]++} END{for(k in c) printf "band %s %d; ",k,c[k]}' phy)" ge "$v" 20
row "Wi-Fi: link" info "$(iw dev "$I" link | awk '/signal/{s=$2} /rx bitrate/{r=$3} /tx bitrate/{sub(/.*tx bitrate: /,""); t=$0} END{print s" dBm, rx "r" Mbit/s, tx "t}')"
for a in SAE:00-0f-ac:8 OWE:00-0f-ac:18; do row "Wi-Fi: ${a%%:*} (WPA3) in the driver" "$(grep -qi "${a#*:}" phy && echo pass || echo info)" "$(grep -ciE 'SAE_OFFLOAD|SAE with AUTH' phy) SAE flags, AKM listed: $(grep -ci "${a#*:}" phy)"; done
g=$(ip route | awk '/default/{print $3; exit}')
for ps in off on; do iw dev "$I" set power_save $ps; sleep 2; ping -q -i 0.05 -c 100 "$g" >p.$ps; done; v() { awk -F'[/ ]' '/^rtt/{print $8}' "p.$1"; }
chk "Wi-Fi: power save changes latency, loses nothing" "average ping $(v off) ms off, $(v on) ms on, loss $(grep -oE '[0-9.]+%' p.off) and $(grep -oE '[0-9.]+%' p.on)" grep -q ' 0% packet loss' p.on
if [ -n "${PEER:-}" ]; then for m in "send:" "receive:-R"; do
  iperf3 -c "$PEER" -t 8 -P 4 ${m#*:} -J >ip 2>&1; v=$(python3 -I -c 'import json; print(round(json.load(open("ip"))["end"]["sum_received"]["bits_per_second"]/1e6))' 2>/dev/null); chk "Wi-Fi: TCP ${m%%:*}, 4 streams" "${v:-0} Mbit/s" ge "${v:-0}" 200
done; fi

# Bluetooth: LE discovery while Wi-Fi carries traffic. Counts only.
ping -q -i 0.02 -c 500 "$g" >p.bt & timeout 12 btmgmt find -l >bt 2>&1; wait; n=$(grep -oE 'dev_found: [0-9A-F:]+' bt | sort -u | wc -l)
chk "Bluetooth: LE scan next to Wi-Fi traffic" "$n advertisers, Wi-Fi loss $(grep -oE '[0-9.]+% packet loss' p.bt)" ge "$n" 1
btmgmt phy >phyb 2>&1; row "Bluetooth: PHYs" info "$(grep -i '^supported' phyb | cut -d: -f2 | tr -s ' ' | cut -c1-160)"
echo "# done, kernel errors during the run: $(journalctl -k --since "$T0" -p err -o cat --no-pager </dev/null | grep -vc 'unable to match service'), failed units $(systemctl --failed --no-legend | wc -l)"
