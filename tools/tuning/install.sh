#!/bin/bash
# Install the M5 Max settings, or remove them: sudo ./install.sh [remove]
set -euo pipefail
cd "$(dirname "$0")"
declare -A dest=(
	[99-m5-tuning.conf]=/etc/sysctl.d
	[m5-mm.conf]=/etc/tmpfiles.d
	[60-ioschedulers.rules]=/etc/udev/rules.d
	[m5-shm.service]=/etc/systemd/system
	[m5-limits.conf]=/etc/systemd/system/user@.service.d
	[99-m5-realtime.conf]=/etc/security/limits.d
)
if [ "${1:-}" = remove ]; then
	systemctl disable m5-shm.service || true
	for f in "${!dest[@]}"; do rm -f "${dest[$f]}/$f"; done
	systemctl daemon-reload
	echo "Removed. The old values are back after a restart."
	exit
fi
grep -qz 'apple,t6050' /proc/device-tree/compatible || { echo "These values are for the M5 Max (T6050)." >&2; exit 1; }
for f in "${!dest[@]}"; do
	install -D -m 644 "$f" "${dest[$f]}/$f"
	if command -v restorecon >/dev/null; then restorecon "${dest[$f]}/$f"; fi
done
systemctl daemon-reload
systemctl enable --now m5-shm.service
sysctl -q -p /etc/sysctl.d/99-m5-tuning.conf
systemd-tmpfiles --create /etc/tmpfiles.d/m5-mm.conf
udevadm control --reload
udevadm trigger --subsystem-match=block --action=change
echo "Installed. The limits apply from the next login."
