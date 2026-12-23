#!/bin/bash
# Install m5-events, or remove it: sudo ./install.sh [remove]
set -euo pipefail
cd "$(dirname "$0")"
unit=/etc/systemd/system/m5-events.service
if [ "${1:-}" = remove ]; then
	systemctl disable --now m5-events.service || true
	rm -rf $unit /usr/local/libexec/m5-events /usr/local/libexec/m5-events.bpf.o /usr/local/bin/m5-events /var/lib/m5-events
	systemctl daemon-reload
	exit
fi
install -D -m 755 m5-events.py /usr/local/libexec/m5-events
ln -sfn /usr/local/libexec/m5-events /usr/local/bin/m5-events
install -m 644 m5-events.service $unit
# With clang, bpftool and libbpf-devel it can also name programs that end at once.
if command -v clang >/dev/null && command -v bpftool >/dev/null && [ -f /usr/include/bpf/bpf_helpers.h ]; then
	build=$(mktemp -d)
	bpftool btf dump file /sys/kernel/btf/vmlinux format c >"$build/vmlinux.h"
	clang -O2 -g -target bpf -D__TARGET_ARCH_"$(uname -m | sed 's/aarch64/arm64/;s/x86_64/x86/')" -I"$build" -c exited.bpf.c -o "$build/o"
	install -m 644 "$build/o" /usr/local/libexec/m5-events.bpf.o
	rm -r "$build"
fi
if command -v restorecon >/dev/null; then restorecon /usr/local/libexec/m5-events $unit; fi
systemctl daemon-reload
systemctl enable m5-events.service
systemctl restart m5-events.service
sleep 2; systemctl --no-pager --lines=3 status m5-events.service
