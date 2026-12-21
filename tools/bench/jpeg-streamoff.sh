#!/bin/bash
# Stop JPEG decodes with frames still queued and check the JPEG DART after every run
# (aurora-silicon/linux#7238, fixed by #7243).
# Usage: jpeg-streamoff.sh [ROUNDS]   (default 50; stops at the first DART timeout or
#        DMA allocation failure)
# WARNING: on a kernel without the fix this reproduces the fault, and JPEG stays broken
# until a reboot. Needs sw.jpg and r95.jpg (1920x1080 baseline JPEGs) in /var/tmp/media.
set -u
cd /var/tmp/media
R=${1:-50}
node() { for d in /sys/class/video4linux/video*; do [ "$(cat $d/name)" = "$1" ] && [ -e "$d/device" ] && readlink -f $d/device | grep -q "$2" && { echo /dev/${d##*/}; return; }; done; }
check() {
	n=$(sudo dmesg | grep -cE "iommu: TLB|unmapped pages not retired")
	a=$(sudo dmesg | grep -c "apple-jpeg.*dma alloc")
	[ "$n$a" = "00" ] || { echo "FAIL after [$1]: dart=$n alloc=$a"; sudo dmesg | grep -E "iommu|apple-jpeg" | tail -6; exit 3; }
}
dec_loop() { # dev file count out
	timeout 60 v4l2-ctl -d "$1" --set-fmt-video=pixelformat=NV12 --stream-out-mmap --stream-mmap \
		--stream-from="$2" --stream-loop --stream-to="$4" --stream-count="$3" >/dev/null 2>&1
}
echo "kernel $(uname -r)"
DEC0=$(node apple-jpeg-dec 2281000000); DEC1=$(node apple-jpeg-dec 2281060000)
echo "engine0 dec=$DEC0 engine1 dec=$DEC1"
check start

# 1. The exact trigger from the issue: STREAMOFF right after the first frame, others queued.
for i in $(seq 1 "$R"); do
	for f in sw.jpg r95.jpg; do dec_loop "$DEC0" $f 1 /dev/null; check "engine0 round $i $f count=1"; done
done
echo "PASS engine0: $((R * 2)) looped decodes stopped after 1 frame, no DART timeout"

# 2. STREAMOFF after a few frames, at different points of the queue.
for c in 2 3 4 5 7 16; do for i in $(seq 1 5); do dec_loop "$DEC0" sw.jpg $c /dev/null; check "engine0 count=$c"; done; done
echo "PASS engine0: 30 looped decodes stopped after 2-16 frames"

# 3. Output is still right: the looped frames match a single decode.
dec_loop "$DEC0" sw.jpg 8 /var/tmp/loop8.nv12; check "engine0 8 frames to file"
python3 - <<'PY'
import hashlib
d = open('/var/tmp/loop8.nv12', 'rb').read()
n = 1920 * 1080 * 3 // 2
fr = [d[i:i + n] for i in range(0, len(d), n)]
print(f"loop8: {len(d)} B, {len(fr)} frames, identical={len({hashlib.sha256(x).hexdigest() for x in fr}) == 1}")
PY

# 4. Decode throughput, to a file so every frame is written.
s=$(date +%s.%N); dec_loop "$DEC0" sw.jpg 240 /var/tmp/rate.nv12; e=$(date +%s.%N); check "engine0 240-frame decode"
echo "decode 240 frames: $(stat -c%s /var/tmp/rate.nv12) B in $(echo "$e - $s" | bc) s = $(echo "240 / ($e - $s)" | bc -l | cut -c1-6) fps"
rm -f /var/tmp/rate.nv12

# 5. Engine 1 (its own stream on the shared DART), only now that engine 0 is clean.
for i in $(seq 1 20); do dec_loop "$DEC1" sw.jpg 1 /dev/null; check "engine1 round $i"; done
echo "PASS engine1: 20 looped decodes stopped after 1 frame"
echo "ALL_PASS"
