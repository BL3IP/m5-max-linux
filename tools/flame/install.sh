#!/bin/bash
# Install m5-flame, or remove it: sudo ./install.sh [remove]
set -euo pipefail
cd "$(dirname "$0")"
unit=/etc/systemd/system/m5-flame.service
if [ "${1:-}" = remove ]; then
	systemctl disable --now m5-flame.service || true
	rm -rf $unit /usr/local/libexec/m5-flame /usr/local/bin/m5-flame /var/lib/m5-flame
	systemctl daemon-reload
	exit
fi
command -v perf >/dev/null || { echo "perf is missing: dnf install perf" >&2; exit 1; }
install -D -m 755 m5-flame.py /usr/local/libexec/m5-flame
ln -sfn /usr/local/libexec/m5-flame /usr/local/bin/m5-flame
install -m 644 m5-flame.service $unit
if command -v restorecon >/dev/null; then restorecon /usr/local/libexec/m5-flame $unit; fi
install -d -m 2750 -g wheel /var/lib/m5-flame	# administrators may read the recordings, manual ones too
systemctl daemon-reload
systemctl enable m5-flame.service
systemctl restart m5-flame.service
sleep 1; systemctl is-active m5-flame.service
