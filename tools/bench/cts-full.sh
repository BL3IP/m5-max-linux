#!/bin/bash
# Full vulkan-cts-1.4.7.1 mustpass as 16 interleaved slices (deqp-runner --fraction 16 --fraction-start N).
# Re-running skips slices that already finished (meta.txt ends in DONE).
set -u
for s in $(seq 1 16); do
  d=/var/tmp/cts/runs/full-s$s
  if [ -f $d/meta.txt ] && tail -1 $d/meta.txt | grep -q DONE; then continue; fi
  rm -rf $d
  bash /var/tmp/cts/cts-run.sh full-s$s 16 2 $s
  echo "$(date -Is) slice $s: $(cut -d, -f2 $d/results.csv | sort | uniq -c | tr -s ' \n' ' ')" >> /var/tmp/cts/runs/full-progress.log
done
echo "$(date -Is) ALL_SLICES_DONE" >> /var/tmp/cts/runs/full-progress.log
