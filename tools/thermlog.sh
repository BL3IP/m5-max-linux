#!/bin/bash
# Sample SoC temp, fans, power and clocks every 5 s during an N-second all-core load.
dur=${1:-180}; out=${2:-/dev/stdout}
H=$(grep -l macsmc_hwmon /sys/class/hwmon/*/name | xargs dirname)
z=$(grep -l macsmc_soc_die /sys/class/thermal/thermal_zone*/type | xargs dirname)
key() { for f in $H/temp*_label $H/power*_label; do [ "$(cat $f)" = "$1" ] && { cat ${f%_label}_input; return; }; done; echo NA; }
{
echo "# $(uname -r) profile=$(cat /sys/class/platform-profile/platform-profile-0/profile) fan_control=$(cat /sys/module/macsmc_hwmon/parameters/fan_control 2>/dev/null)"
echo "t_s,soc_C,zone_C,fan1_rpm,fan1_target,fan2_rpm,fan2_target,sys_W,mfreq_MHz,pfreq_MHz,cool_p,cool_m0"
# stress-ng aborts at once if its temp path (default: the current directory) is not writable.
stress-ng --cpu 18 --cpu-method matrixprod --temp-path "${TMPDIR:-/tmp}" --timeout ${dur}s >/dev/null 2>&1 &
load=$!
s=$(date +%s)
for i in $(seq 0 5 $((dur+60))); do
  t=$(( $(date +%s) - s ))
  [ "$i" = 5 ] && ! kill -0 $load 2>/dev/null && { echo "thermlog: stress-ng exited early" >&2; exit 1; }
  echo "$t,$(( $(key "SoC Temperature") / 1000 )),$(( $(cat $z/temp) / 1000 )),$(cat $H/fan1_input),$(cat $H/fan1_target),$(cat $H/fan2_input),$(cat $H/fan2_target),$(awk "BEGIN{printf \"%.1f\", $(key "Total System Power")/1e6}"),$(( $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq)/1000 )),$(( $(cat /sys/devices/system/cpu/cpu12/cpufreq/scaling_cur_freq)/1000 )),$(cat /sys/class/thermal/cooling_device2/cur_state),$(cat /sys/class/thermal/cooling_device0/cur_state)"
  sleep 5
done
wait
} > $out
