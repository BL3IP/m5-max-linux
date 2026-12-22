#!/bin/bash
# Log fan speed, fan target and SoC temperature every 0.25 s while a command runs (plus a cool-down).
#   fanlog.sh OUT.csv COOLDOWN_SECONDS COMMAND [ARG...]
set -u
out=$1; cool=$2; shift 2
H=$(dirname "$(grep -l macsmc_hwmon /sys/class/hwmon/*/name)")
Z=$(dirname "$(grep -l '^macsmc_soc_die$' /sys/class/thermal/thermal_zone*/type)")
C=$(grep -l '^macsmc-fans$' /sys/class/thermal/cooling_device*/type 2>/dev/null | head -1)
P=$(for l in "$H"/power*_label; do [ "$(cat "$l")" = "Total System Power" ] && echo "${l%_label}_input"; done)
"$@" & load=$!
{
echo "# $(uname -r) profile=$(cat /sys/class/platform-profile/platform-profile-0/profile 2>/dev/null)"
echo "t_s,soc_C,fan1_rpm,fan1_target,fan2_rpm,fan2_target,cooling_state,sys_W,running"
s=$(date +%s.%N); end=
while :; do
  if kill -0 $load 2>/dev/null; then r=1; else r=0; : "${end:=$(date +%s)}"; [ $(( $(date +%s) - end )) -ge "$cool" ] && break; fi
  read -r T <"$Z/temp"; read -r a <"$H/fan1_input"; read -r at <"$H/fan1_target"; read -r b <"$H/fan2_input"; read -r bt <"$H/fan2_target"; read -r w <"$P"
  st=NA; [ -n "$C" ] && read -r st <"${C%type}cur_state"
  printf '%.2f,%.1f,%s,%s,%s,%s,%s,%.1f,%s\n' "$(echo "$(date +%s.%N) - $s" | bc)" "$(echo "$T/1000" | bc -l)" "$a" "$at" "$b" "$bt" "$st" "$(echo "$w/1000000" | bc -l)" "$r"
  sleep 0.22
done
} >"$out"
