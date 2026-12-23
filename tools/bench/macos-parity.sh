#!/bin/bash
# The macOS side of m5-parity-bench.py: run it once in macOS on the same Mac, idle and on the adapter.
# It needs the command line tools (xcode-select --install) and Homebrew's ffmpeg and iperf3.
# Writes macos-27.2.json (the name follows the macOS version) next to this script. About 10 minutes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ "$(uname)" = Darwin ] || { echo "this one is for macOS" >&2; exit 2; }
version=$(sw_vers -productVersion)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
cpus=$(sysctl -n hw.ncpu)
rows=$work/rows
say() { echo "  $1: $2 $3" >&2; printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$rows"; }
middle() { sort -g | sed -n 2p; }
three() { local i; for i in 1 2 3; do sleep 15; "$@"; done | middle; }	# median of three, with a pause to cool down

# Idle first, for m5-silicon-audit.py: close other programs, and don't touch the Mac for a minute.
if sudo -n true 2>/dev/null || sudo true; then
	echo "  idle: hands off for 90 seconds" >&2
	sleep 60
	sudo powermetrics -n 1 -i 30000 --samplers cpu_power,gpu_power,ane_power,interrupts >"$work/idle" 2>/dev/null || true
fi

cc -O3 -mcpu=native "$here/parity.c" -o "$work/parity"
git clone -q https://github.com/eembc/coremark "$work/coremark"
git -C "$work/coremark" checkout -q 1f483d5b8316753a742cbf5590caf5bd0a4e4777
port=("$work"/coremark/core_*.c "$work/coremark/posix/core_portme.c" -I"$work/coremark" -I"$work/coremark/posix" -DFLAGS_STR='"-O3"' -DITERATIONS=0 -O3 -mcpu=native)
cc "${port[@]}" -o "$work/coremark1"
cc "${port[@]}" -DMULTITHREAD="$cpus" -DUSE_PTHREAD -o "$work/coremark$cpus"
score() { "$1" | awk -F: '/Iterations\/Sec/{print $2+0}'; }

say "CoreMark, one P core" "$(three score "$work/coremark1")" /s
say "CoreMark, 18 threads" "$(three score "$work/coremark$cpus")" /s
say "sleep to full clock" "$(three "$work/parity" ramp)" us
say "light work to full clock" "$(three "$work/parity" ramp-light)" us
say "memory triad" "$(three "$work/parity" triad)" GB/s
say "system call" "$(three "$work/parity" syscall)" ns
say "pipe round trip" "$(three "$work/parity" pipe)" us
say "SSD write" "$(three "$work/parity" write "$work/file")" GB/s
say "SSD read" "$(three "$work/parity" read "$work/file")" GB/s
rm -f "$work/file"

if command -v iperf3 >/dev/null; then
	loopback() { iperf3 -s -1 -D -p 5997; sleep 1; iperf3 -c 127.0.0.1 -p 5997 -t 3 -J | python3 -c 'import json,sys; print(json.load(sys.stdin)["end"]["sum_received"]["bits_per_second"]/1e9)'; }
	say "network loopback" "$(three loopback)" Gbit/s
fi
if command -v ffmpeg >/dev/null; then
	ff=(ffmpeg -hide_banner -nostdin -y -loglevel error)
	"${ff[@]}" -f lavfi -i "testsrc2=s=3840x2160:r=30,noise=alls=8:allf=t,format=yuv420p" -t 5 "$work/in.y4m"
	timed() { local start; start=$(python3 -c 'import time; print(time.time())'); "${@:2}"; python3 -c "import time; print($1/(time.time()-$start))"; }
	say "HEVC encode 4K" "$(three timed 150 "${ff[@]}" -i "$work/in.y4m" -c:v hevc_videotoolbox -b:v 40M -tag:v hvc1 "$work/out.mov")" fps
	say "HEVC decode 4K" "$(three timed 600 "${ff[@]}" -hwaccel videotoolbox -hwaccel_output_format videotoolbox_vld -stream_loop 3 -i "$work/out.mov" -f null -)" fps
fi
# vkpeak runs on macOS through MoltenVK: put the binary of its macOS release next to this script
if [ -x "$here/vkpeak" ]; then
	"$here/vkpeak" 0 >"$work/vkpeak" 2>/dev/null
	best() { awk -v w="$1" '$1 ~ "^"w"-(scalar|vec4)$" && $3 > m {m = $3} END {print m}' "$work/vkpeak"; }
	say "GPU float, 32 bit" "$(best fp32)" GFLOPS
	say "GPU float, 16 bit" "$(best fp16)" GFLOPS
fi

python3 - "$rows" "$version" "$(sw_vers -buildVersion)" "$work/idle" >"$here/macos-$version.json" <<'EOP'
import json, os, re, sys, time
rows = [line.rstrip("\n").split("\t") for line in open(sys.argv[1])]
text = open(sys.argv[4]).read() if os.path.exists(sys.argv[4]) else ""
number = lambda pattern: next(iter(map(float, re.findall(pattern, text))), None)
# powermetrics names a CPU "CPU 7 idle residency:  98.10%" (awake but idle) and "down residency" (power off)
sleep = {int(n): float(v) for n, v in re.findall(r"^CPU (\d+) idle residency:\s+([\d.]+)%", text, re.M)}
for n, v in re.findall(r"^CPU (\d+) down residency:\s+([\d.]+)%", text, re.M):
    sleep[int(n)] = sleep.get(int(n), 0) + float(v)
groups = {f"CPU {a}-{a + 5}": [sleep[c] for c in range(a, a + 6) if c in sleep] for a in range(0, max(sleep, default=-1) + 1, 6)}
milliwatts = number(r"Combined Power.*?:\s+([\d.]+) mW")
busy = number(r"GPU idle residency:\s+([\d.]+)%")
idle = {"asleep %": {k: round(sum(v) / len(v), 1) for k, v in groups.items() if v},
        "numbers": {"CPU, GPU and ANE power W": milliwatts and round(milliwatts / 1000, 3), "GPU busy %": None if busy is None else round(100 - busy, 2)}}
print(json.dumps({"system": f"macOS {sys.argv[2]} ({sys.argv[3]})", "date": time.strftime("%F %T"), "idle": idle if text else {},
                  "results": {n: {"value": round(float(v), 3), "unit": u} for n, v, u in rows if v}}, indent=1))
EOP
echo "wrote $here/macos-$version.json"
