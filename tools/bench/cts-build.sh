#!/bin/bash
# Build Khronos VK-GL-CTS (deqp-vk only) and deqp-runner on the M5.
# Output: /var/tmp/cts/{VK-GL-CTS,build}, ~/.cargo/bin/deqp-runner, log /var/tmp/cts/build.log
set -euo pipefail
TAG=vulkan-cts-1.4.7.1
W=/var/tmp/cts
mkdir -p $W && cd $W
exec > >(tee -a $W/build.log) 2>&1
echo "== $(date -Is) start $TAG"
if [ ! -d VK-GL-CTS ]; then
	git clone -q --depth 1 --branch $TAG https://github.com/KhronosGroup/VK-GL-CTS.git
fi
cd VK-GL-CTS
echo "== $(date -Is) CTS commit $(git rev-parse HEAD)"
python3 external/fetch_sources.py --protocol https 2>&1 | tail -5
cmake -S . -B $W/build -G Ninja -DCMAKE_BUILD_TYPE=Release -DDEQP_TARGET=default >/dev/null
echo "== $(date -Is) configure done"
ninja -C $W/build -j 18 deqp-vk 2>&1 | tail -3
ls -la $W/build/external/vulkancts/modules/vulkan/deqp-vk
echo "== $(date -Is) deqp-vk built"
cargo install --quiet --locked deqp-runner 2>&1 | tail -3
~/.cargo/bin/deqp-runner --version
echo "== $(date -Is) BUILD_DONE"
