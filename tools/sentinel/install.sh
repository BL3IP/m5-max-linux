#!/bin/bash
# Install m5-sentinel, or remove it: sudo ./install.sh [remove]
set -euo pipefail
cd "$(dirname "$0")"
units=/etc/systemd/system
if [ "${1:-}" = remove ]; then
	systemctl disable --now m5-sentinel.service || true
	rm -rf $units/m5-sentinel.service /usr/local/libexec/m5-sentinel /usr/local/bin/m5-sentinel /var/lib/m5-sentinel
	systemctl daemon-reload
	exit
fi
install -D -m 755 m5-sentinel.py /usr/local/libexec/m5-sentinel
ln -sfn /usr/local/libexec/m5-sentinel /usr/local/bin/m5-sentinel
install -m 644 m5-sentinel.service $units/
if command -v restorecon >/dev/null; then restorecon -R /usr/local/libexec/m5-sentinel $units/m5-sentinel.*; fi
systemctl daemon-reload
systemctl enable m5-sentinel.service
systemctl restart m5-sentinel.service
sleep 5; m5-sentinel status || true
