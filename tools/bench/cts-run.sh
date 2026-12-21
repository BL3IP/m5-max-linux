#!/bin/bash
# Vulkan CTS (vulkan-cts-1.4.7.1 mustpass) on the M5 via deqp-runner.
# usage: cts-run.sh NAME FRACTION JOBS [FRACTION_START] [INCLUDE_REGEX]
# Guarded: at most -j 2 (linux#3621), sleep inhibited, ray_query.stress run single-threaded (mesa#543),
# WSI skipped (headless). The systemd runtime watchdog must already be armed.
set -u
NAME=$1; FRACTION=$2; JOBS=$3; START=${4:-1}; INCLUDE=${5:-}
[ "$JOBS" -le 2 ] || { echo "refusing -j $JOBS (> 2, linux#3621)"; exit 2; }
[ "$(systemctl show -p RuntimeWatchdogUSec --value)" != "0" ] || { echo "runtime watchdog not armed"; exit 2; }
CTS=/var/tmp/cts; MP=$CTS/VK-GL-CTS/external/vulkancts/mustpass/main; BIN=$CTS/build/external/vulkancts/modules/vulkan
OUT=$CTS/runs/$NAME; mkdir -p $OUT
printf '%s\n' 'dEQP-VK\.wsi\..*' > $OUT/skips.txt
printf '%s\n' 'dEQP-VK\.ray_query\.stress\..*' > $OUT/single-thread.txt
inc=(); [ -n "$INCLUDE" ] && inc=(--include-tests "$INCLUDE")
caselists=(); for f in $(cat $MP/vk-default.txt); do caselists+=(--caselist $MP/$f); done
{
  echo "== $(date -Is) start name=$NAME fraction=$FRACTION start=$START jobs=$JOBS kernel=$(uname -r)"
  rpm -q mesa-aurora-vulkan-drivers mesa-aurora-dri-drivers 2>/dev/null
  vulkaninfo --summary 2>/dev/null | grep -E "deviceName|driverInfo|apiVersion|conformanceVersion" | head -4
} > $OUT/meta.txt
since=$(date '+%Y-%m-%d %H:%M:%S')
cd $BIN
sudo systemd-inhibit --what=sleep:idle:handle-lid-switch --who=vk-cts --why="Vulkan CTS run" \
  sudo -u "$USER" "$HOME/.cargo/bin/deqp-runner" run --deqp $BIN/deqp-vk "${caselists[@]}" --output $OUT \
    --jobs $JOBS --fraction $FRACTION --fraction-start $START --timeout 120 \
    --skips $OUT/skips.txt --single-thread $OUT/single-thread.txt --summary-limit 0 "${inc[@]}" \
    -- --deqp-log-images=disable --deqp-log-shader-sources=disable > $OUT/runner.log 2>&1
echo "== $(date -Is) exit=$?" >> $OUT/meta.txt
sudo journalctl -k --since "$since" --no-pager -q > $OUT/kernel.log
echo "DONE" >> $OUT/meta.txt
