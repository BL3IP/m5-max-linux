#!/bin/bash
# Boot the staged M5 Max Linux kernel under the m1n1 hypervisor.
# Guest console (virtual UART) is captured from /dev/ttyACM1 into logs/.
# Usage: m5_run_guest.sh [dtb] [extra bootargs...]
set -euo pipefail

ROOT=~/m5-bringup
STAGE=$ROOT/builds/linux-m5
PC=$ROOT/m1n1/proxyclient
DTB=${1:-$STAGE/t6050-j714c.dtb}
shift || true
EXTRA="$*"
TS=$(date +%Y%m%d-%H%M%S)
LOG=$ROOT/logs/guest-$TS
IMG=$STAGE/m1n1-linux-$TS.bin

BOOTARGS="earlycon console=ttySAC0,115200 maxcpus=1 pd_ignore_unused clk_ignore_unused \
loglevel=8 ignore_loglevel initcall_debug=0 rdinit=/init $EXTRA"

for f in "$ROOT/m1n1/build/m1n1.bin" "$DTB" "$STAGE/Image.gz" "$STAGE/initramfs.cpio.gz" "$STAGE/System.map"; do
	[ -f "$f" ] || { echo "missing $f"; exit 1; }
done

echo "== building guest image $IMG"
cp "$ROOT/m1n1/build/m1n1.bin" "$IMG"
echo "chosen.bootargs=$BOOTARGS" >>"$IMG"
cat "$DTB" "$STAGE/Image.gz" >>"$IMG"
python3 - "$STAGE/initramfs.cpio.gz" >>"$IMG" <<'EOF'
import os, sys
size = os.path.getsize(sys.argv[1])
os.write(sys.stdout.fileno(), b"m1n1_initramfs" + size.to_bytes(4, "little"))
EOF
cat "$STAGE/initramfs.cpio.gz" >>"$IMG"

echo "== capturing guest console from /dev/ttyACM1 -> $LOG.console"
stty -F /dev/ttyACM1 raw -echo 115200
cat /dev/ttyACM1 >"$LOG.console" &
CAT=$!
trap 'kill $CAT 2>/dev/null || true' EXIT

echo "== starting hypervisor (log: $LOG.hv)"
cd "$PC"
M1N1DEVICE=/dev/ttyACM0 python3 -u tools/run_guest.py \
	-c "load_system_map('$STAGE/System.map')" \
	-r "$IMG" 2>&1 | tee "$LOG.hv"
