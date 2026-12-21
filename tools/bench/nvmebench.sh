#!/bin/bash
# NVMe benchmark: reads on the raw namespace (read-only), writes to a NOCOW
# (uncompressed) btrfs file with incompressible data. 30 s per test after 5 s ramp.
set -e
D=/var/tmp/fio-nvme; F=$D/test.bin; DEV=/dev/nvme0n1
sudo mkdir -p $D && sudo chattr +C $D
[ -f $F ] || sudo fio --name=prep --filename=$F --size=32G --rw=write --bs=1M --iodepth=32 --ioengine=io_uring --direct=1 --refill_buffers --buffer_compress_percentage=0 --output-format=terse >/dev/null
lsattr $F | cut -c1-25
C="--ioengine=io_uring --direct=1 --time_based --runtime=30 --ramp_time=5 --group_reporting --refill_buffers --buffer_compress_percentage=0 --output-format=json"
run() { n=$1; shift; sudo fio --name=$n "$@" $C | python3 "$(dirname "$0")/fioparse.py" $n; }
T0=$(sudo nvme smart-log /dev/nvme0 | awk '/^temperature/{print $3}')
run seq-read-1M-qd32     --filename=$DEV --readonly --rw=read      --bs=1M --iodepth=32
run seq-write-1M-qd32    --filename=$F --size=32G   --rw=write     --bs=1M --iodepth=32
run rand-read-4k-qd1     --filename=$DEV --readonly --rw=randread  --bs=4k --iodepth=1
run rand-read-4k-qd32x4  --filename=$DEV --readonly --rw=randread  --bs=4k --iodepth=32 --numjobs=4
run rand-write-4k-qd1    --filename=$F --size=32G   --rw=randwrite --bs=4k --iodepth=1
run rand-write-4k-qd32x4 --filename=$F --size=32G   --rw=randwrite --bs=4k --iodepth=32 --numjobs=4
run mixed-70r-4k-qd16x4  --filename=$F --size=32G   --rw=randrw --rwmixread=70 --bs=4k --iodepth=16 --numjobs=4
run fsync-write-4k-qd1   --filename=$F --size=32G   --rw=randwrite --bs=4k --iodepth=1 --fsync=1
run fua-write-4k-qd1     --filename=$F --size=32G   --rw=randwrite --bs=4k --iodepth=1 --sync=dsync
T1=$(sudo nvme smart-log /dev/nvme0 | awk '/^temperature/{print $3}')
echo -e "temp\tstart ${T0} C\tend ${T1} C"
sudo rm -rf $D; s=$(date +%s.%N); sudo fstrim -v / ; echo -e "fstrim\t$(echo "$(date +%s.%N) - $s" | bc) s"
