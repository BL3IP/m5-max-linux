#!/bin/bash
# Build scx_m5 inside a kernel source tree (tested with 7.4): ./build.sh /path/to/linux
# Needs clang, make, libelf and zlib headers. Runs on any kernel with CONFIG_SCHED_CLASS_EXT=y.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tools=${1:?usage: ./build.sh /path/to/linux}/tools/sched_ext
cp "$here"/scx_m5.bpf.c "$here"/scx_m5.c "$here"/scx_m5.h "$tools/"
make -C "$tools" c-sched-targets=scx_m5
install -m 755 "$tools/build/bin/scx_m5" "$here/scx_m5"
echo "Install it: sudo install -m 755 scx_m5 /usr/local/libexec/ && sudo install -m 644 scx-m5.service /etc/systemd/system/"
