#!/bin/bash
# Install the M5 Max settings, or remove them: sudo ./install.sh [remove]
set -euo pipefail
cd "$(dirname "$0")"
declare -A dest=(
	[99-m5-tuning.conf]=/etc/sysctl.d
	[m5-mm.conf]=/etc/tmpfiles.d
	[m5-cpufreq.conf]=/etc/tmpfiles.d
	[60-ioschedulers.rules]=/etc/udev/rules.d
	[m5-shm.service]=/etc/systemd/system
	[btrfs-scrub-root.service]=/etc/systemd/system
	[btrfs-scrub-root.timer]=/etc/systemd/system
	[m5-limits.conf]=/etc/systemd/system/user@.service.d
	[99-m5-realtime.conf]=/etc/security/limits.d
	[zram-generator.conf]=/etc/systemd
)
# The services that keep the Mac reachable, its speakers safe and its logins working
shielded=(tailscaled NetworkManager wpa_supplicant systemd-logind speakerguardd-v2 m5-sentinel)
if [ "${1:-}" = remove ]; then
	systemctl disable m5-shm.service || true
	systemctl disable --now btrfs-scrub-root.timer || true
	for f in "${!dest[@]}"; do rm -f "${dest[$f]}/$f"; done
	for s in "${shielded[@]}"; do rm -f "/etc/systemd/system/$s.service.d/m5-oom.conf"; done
	systemctl daemon-reload
	echo "Removed. The old values are back after a restart."
	exit
fi
grep -qz 'apple,t6050' /proc/device-tree/compatible || { echo "These values are for the M5 Max (T6050)." >&2; exit 1; }
for f in "${!dest[@]}"; do
	install -D -m 644 "$f" "${dest[$f]}/$f"
	if command -v restorecon >/dev/null; then restorecon "${dest[$f]}/$f"; fi
done
for s in "${shielded[@]}"; do
	systemctl cat "$s.service" >/dev/null 2>&1 || continue
	install -D -m 644 m5-oom.conf "/etc/systemd/system/$s.service.d/m5-oom.conf"
	if command -v restorecon >/dev/null; then restorecon -R "/etc/systemd/system/$s.service.d"; fi
	# a restart would cut connections, so set it for the running process directly
	pid=$(systemctl show -p MainPID --value "$s.service")
	if [ "$pid" -gt 0 ]; then echo -900 >"/proc/$pid/oom_score_adj"; fi
done
systemctl daemon-reload
systemctl enable --now m5-shm.service
if [ "$(findmnt -no FSTYPE /)" = btrfs ]; then systemctl enable --now btrfs-scrub-root.timer; fi
sysctl -q -p /etc/sysctl.d/99-m5-tuning.conf
systemd-tmpfiles --create /etc/tmpfiles.d/m5-mm.conf /etc/tmpfiles.d/m5-cpufreq.conf
udevadm control --reload
udevadm trigger --subsystem-match=block --action=change
echo "Installed. The limits apply from the next login, the compressed swap from the next start."
