#!/bin/bash
# Deep-sleep (or s2idle) cycle test for an Aurora Linux Mac, run as root on the Mac.
#
#   m5-sleep-cycles.sh [cycles] [mode] [seconds]    defaults: 1 mem 20
#
# Each cycle: rtcwake on the PMU RTC (rtc1) puts the Mac to sleep for <seconds>,
# then the script checks that it came back whole: Wi-Fi link, NVMe O_DIRECT read,
# DART count, failed units, the internal panel (woken through Mutter), Bluetooth,
# USB and audio devices, and new kernel errors. It prints one TSV row per cycle and
# stops at the first cycle that fails a check.
#
# Not stop conditions, reported in their own columns:
#  - tb: a Thunderbolt networking peer (thunderbolt0) that answered before the run
#    and no longer does. After a deep sleep the host-to-host link does not train
#    again (aurora-silicon/linux#2726), so this column only means something until
#    it first reads "lost".
#  - dpms_err: "AFK ... unable to match service" errors, which the internal DCP logs
#    on every panel power-on, with or without a sleep. Run it detached so a dropped SSH session cannot
# stop it:  sudo systemd-run --unit=m5-sleep -p StandardOutput=file:/var/tmp/m5-sleep.tsv \
#               /path/m5-sleep-cycles.sh 20 mem 20
set -u
CYCLES=${1:-1}
MODE=${2:-mem}
SECS=${3:-20}
RTC=${RTC:-rtc1}
WIFI=${WIFI:-$(ls /sys/class/ieee80211/*/device/net 2>/dev/null | head -1)}
DISK=${DISK:-/dev/nvme0n1}

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
case $MODE in mem|freeze) ;; *) echo "mode is mem or freeze" >&2; exit 2 ;; esac

count_darts() { ls /sys/bus/platform/drivers/apple-dart/ | grep -c iommu; }
panel() {
	local c
	for c in /sys/class/drm/card*-eDP-*; do
		[ -e "$c" ] && { echo "$(cat "$c/status")/$(cat "$c/dpms")"; return; }
	done
	echo none
}
bt_powered() { bluetoothctl show 2>/dev/null | awk '/Powered:/{print $2; exit}'; }
wifi_up() { iw dev "$WIFI" link 2>/dev/null | grep -q '^Connected'; }
usb_count() { ls /sys/bus/usb/devices | wc -l; }
# The peer's IPv6 link-local address, learnt from an all-nodes ping on thunderbolt0.
tb_peer() {
	ping -6 -c2 -W1 "ff02::1%thunderbolt0" >/dev/null 2>&1
	ip -6 neigh show dev thunderbolt0 2>/dev/null | awk '$1 ~ /^fe80:/ {print $1; exit}'
}
tb_state() {
	[ -n "$TB_PEER" ] || { echo none; return; }
	ping -6 -c1 -W2 "$TB_PEER%thunderbolt0" >/dev/null 2>&1 && echo ok || echo lost
}

# Ask the greeter's or the user's Mutter to turn the panels on, then report the eDP state.
panel_wake() {
	local u uid c
	u=$(loginctl list-sessions --no-legend | awk '$4 == "seat0" {print $3; exit}')
	if [ -n "$u" ]; then
		uid=$(id -u "$u")
		sudo -u "$u" env DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
			busctl --user set-property org.gnome.Mutter.DisplayConfig \
			/org/gnome/Mutter/DisplayConfig org.gnome.Mutter.DisplayConfig PowerSaveMode i 0 \
			2>/dev/null
	fi
	for c in 1 2 3 4 5 6 7 8 9 10; do
		[ "$(panel)" = connected/On ] && break
		sleep 1
	done
	panel
}

DARTS0=$(count_darts)
USB0=$(usb_count)
CARDS0=$(grep -c . /proc/asound/cards)
BT0=$(bt_powered)
TB_PEER=$(tb_peer)
TB0=$(tb_state)
echo "# $(uname -r) mode=$MODE sleep=${SECS}s rtc=$RTC wifi=$WIFI baseline darts=$DARTS0 usb=$USB0 sound=$CARDS0 bt=$BT0 tb=$TB0 panel=$(panel)"
printf 'cycle\trc\tslept_s\tresume_ms\ttotal_ms\twifi_s\tusb_s\tnvme_MBps\tdarts\tfailed_units\tpanel\tbt\ttb\tsound\tdpms_err\tnew_kerr\tverdict\n'

for ((i = 1; i <= CYCLES; i++)); do
	sync
	journalctl --flush 2>/dev/null
	cursor=$(journalctl -k -n0 --show-cursor -o cat 2>/dev/null | sed -n 's/^-- cursor: //p')
	t0=$(date +%s.%N)
	rtcwake -d "$RTC" -m "$MODE" -s "$SECS" >/dev/null 2>&1
	rc=$?
	t1=$(date +%s.%N)
	slept=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}')

	# The monotonic clock stops while asleep, so these are the kernel's own suspend and resume times:
	# resume_ms runs from "Enabling non-boot CPUs" to "PM: suspend exit", total_ms from
	# "PM: suspend entry" to "PM: suspend exit".
	klog=$(journalctl -k --after-cursor="$cursor" -o short-monotonic --no-pager 2>/dev/null)
	read -r resume_ms total_ms < <(echo "$klog" | awk '
		function ts(   s) { s = $0; sub(/^\[ */, "", s); sub(/\].*/, "", s); return s + 0 }
		/PM: suspend entry/ && !b { b = ts() }
		/Enabling non-boot CPUs/ && !s { s = ts() }
		/PM: suspend exit/ { e = ts() }
		END {
			if (s && e) printf "%d ", (e - s) * 1000; else printf "? "
			if (b && e) printf "%d\n", (e - b) * 1000; else printf "?\n"
		}')

	w=0
	until wifi_up || [ $w -ge 60 ]; do sleep 1; w=$((w + 1)); done
	wifi_s=$w
	wifi_up || wifi_s="down"

	u=0
	until [ "$(usb_count)" = "$USB0" ] || [ $u -ge 30 ]; do sleep 1; u=$((u + 1)); done
	usb_s=$u
	[ "$(usb_count)" = "$USB0" ] || usb_s="$(usb_count)/$USB0"

	nvme=$(dd if="$DISK" of=/dev/null bs=4M count=64 iflag=direct 2>&1 | awk '/copied/{for(i=1;i<=NF;i++) if ($i ~ /^[GM]B\/s$/) {v=$(i-1); if ($i=="GB/s") v*=1000; printf "%d", v}}')
	[ -n "$nvme" ] || nvme="err"

	darts=$(count_darts)
	failed=$(systemctl --failed --no-legend | wc -l)
	pnl=$(panel_wake)
	bt=$(bt_powered)
	tb=$(tb_state)
	cards=$(grep -c . /proc/asound/cards)
	errs=$(journalctl -k -p err --after-cursor="$cursor" -o cat --no-pager 2>/dev/null)
	dpms_err=$(echo "$errs" | grep -c 'unable to match service')
	kerr=$(echo "$errs" | grep -v 'unable to match service' | grep -c .)

	verdict=ok
	[ "$rc" = 0 ] || verdict="rtcwake-rc"
	[ "$wifi_s" = down ] && verdict="wifi"
	[ "$nvme" = err ] && verdict="nvme"
	[ "$darts" = "$DARTS0" ] || verdict="darts"
	[ "$failed" = 0 ] || verdict="failed-units"
	[ "$pnl" = connected/On ] || verdict="panel"
	[ "$bt" = "$BT0" ] || verdict="bluetooth"
	[ "$usb_s" -eq "$usb_s" ] 2>/dev/null || verdict="usb"
	[ "$cards" = "$CARDS0" ] || verdict="sound"
	[ "$kerr" = 0 ] || verdict="kernel-errors"

	printf '%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$i" "$rc" "$slept" "$resume_ms" "$total_ms" "$wifi_s" "$usb_s" "$nvme" "$darts" "$failed" "$pnl" "$bt" "$tb" \
		"$cards" "$dpms_err" "$kerr" "$verdict"
	if [ "$verdict" != ok ]; then
		echo "# stopped: cycle $i failed ($verdict)"
		echo "$errs" | grep -v 'unable to match service' | sed 's/^/# err: /' | tail -20
		journalctl -k -p warning --after-cursor="$cursor" -o cat --no-pager 2>/dev/null | sed 's/^/# k: /' | tail -40
		exit 1
	fi
	sleep 5
done
echo "# suspend_stats success=$(cat /sys/power/suspend_stats/success) fail=$(cat /sys/power/suspend_stats/fail)"
