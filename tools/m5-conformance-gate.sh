#!/bin/bash
# Conformance gate: run it before a new kernel or Mesa goes into daily use.
#
#   sudo tools/m5-conformance-gate.sh --save      remember today's results as the baseline
#   sudo tools/m5-conformance-gate.sh             exit 0 if nothing got worse, 1 if something did
#
#   KSELFTEST=/var/tmp/kselftest   installed kernel self-tests. In a kernel tree:
#       make -C tools/testing/selftests TARGETS="arm64 futex membarrier seccomp timers" install INSTALL_PATH=...
#   CTS=/var/tmp/cts               built by tools/bench/cts-build.sh, for Vulkan
#   CTS_FRACTION=2000              one of this many Vulkan tests
#   BASELINE=/var/lib/m5-gate/baseline.tsv
#
# A part whose files are missing counts as "missing", never as passed. If the baseline has it, that
# is a failure. The camera is left out: run v4l2-compliance on apple-isp yourself if you want that.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
BASELINE=${BASELINE:-/var/lib/m5-gate/baseline.tsv}
CTS=${CTS:-/var/tmp/cts}
CTS_FRACTION=${CTS_FRACTION:-2000}
user=${SUDO_USER:-$USER}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
results=$work/results.tsv
: >"$results"
start=$(date '+%Y-%m-%d %H:%M:%S')
row() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" | tee -a "$results"; }	# name, pass|fail|missing|number, detail

video_nodes() {
	local node name out
	for node in /sys/class/video4linux/video*; do
		name=$(cat "$node/name")
		case $name in apple-isp) continue ;; esac
		out=$(timeout 120 v4l2-compliance -d "/dev/${node##*/}" 2>&1 | grep '^Total for' | tail -1)
		# two engines have the same name: tell them apart by their address
		name="v4l2-compliance $name $(basename "$(readlink -f "$node/device")")"
		if [ -z "$out" ]; then row "$name" missing "no result"; continue; fi
		row "$name" "$(sed -E 's/.*Failed: ([0-9]+).*/\1/' <<<"$out" | grep -qx 0 && echo pass || echo fail)" "${out#Total for }"
	done
}

# Runs an installed set of kernel self-tests and takes the results from its TAP lines.
kernel_tests() {
	local line name
	[ -x "${KSELFTEST:-}/run_kselftest.sh" ] || { row "kselftest" missing "set KSELFTEST"; return; }
	while read -r line; do
		name="kselftest $(sed -E 's/^(not )?ok [0-9]+ selftests: ([^ ]+): ([^ ]+).*/\2 \3/' <<<"$line")"
		case $line in
			*"# SKIP"*) ;;	# the CPU or the kernel lacks the feature
			"ok "*) row "$name" pass "" ;;
			*) row "$name" fail "${line##*# }" ;;
		esac
	done < <(cd "$KSELFTEST" && ./run_kselftest.sh --override-timeout 600 2>/dev/null | grep -E '^(not )?ok [0-9]+ selftests: ')
	grep -q '^kselftest' "$results" || row "kselftest" missing "no results"
}

vulkan() {
	local out bad
	[ -x "$CTS/build/external/vulkancts/modules/vulkan/deqp-vk" ] || { row "Vulkan CTS" missing "no deqp-vk in $CTS"; return; }
	busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t 60000000
	rm -rf "$CTS/runs/gate"
	sudo -H -u "$user" bash "$here/bench/cts-run.sh" gate "$CTS_FRACTION" 2
	busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RuntimeWatchdogUSec t 0
	out=$CTS/runs/gate/results.csv
	[ -s "$out" ] || { row "Vulkan CTS" missing "no results"; return; }
	row "Vulkan CTS tests run" "$(grep -c '' "$out")" "1 of $CTS_FRACTION"
	while IFS=, read -r bad code _; do row "Vulkan CTS $bad" fail "$code"; done < <(grep -E ',(Fail|Crash|Timeout|Missing|UnexpectedImprovement)' "$out")
}

# vkmark needs a desktop: give it one without a screen.
speed() {
	local score uid
	uid=$(id -u "$user")
	score=$(sudo -u "$user" env XDG_RUNTIME_DIR="/run/user/$uid" timeout 150 dbus-run-session -- bash -c '
		mutter --headless --wayland --no-x11 --virtual-monitor 1920x1080@60 --wayland-display m5-gate >/dev/null 2>&1 &
		sleep 4
		WAYLAND_DISPLAY=m5-gate vkmark --winsys wayland -p immediate -b shading:duration=5 -b texture:duration=5 -b effect2d:duration=5
		kill %1' 2>/dev/null | grep -oE 'vkmark Score: [0-9]+' | grep -oE '[0-9]+')
	if [ -n "$score" ]; then row "vkmark score" "$score" "may fall by 10%"; else row "vkmark score" missing "no score"; fi
}

kernel_log() {
	local lines
	lines=$(journalctl -k --since "$start" --no-pager -o cat | grep -E 'WARNING:|BUG:|Oops|Internal error|soft lockup|rcu.*stall|translation fault|TLB.*timed out|GPU.*(fault|hang)|hung_task' | sort | uniq -c)
	[ -z "$lines" ] && row "kernel log" pass "no fault, warning or hang" || row "kernel log" fail "$(head -1 <<<"$lines" | cut -c1-150)"
}

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
echo "# $(uname -r) $(rpm -q mesa-aurora-vulkan-drivers 2>/dev/null) $(date -Is)"
video_nodes
kernel_tests
vulkan
speed
kernel_log

if [ "${1:-}" = --save ]; then
	install -D -m 644 "$results" "$BASELINE"
	echo "saved: $(grep -c '' "$BASELINE") results, $(cut -f2 "$BASELINE" | grep -c fail) of them known failures"
	exit 0
fi
[ -s "$BASELINE" ] || { echo "no baseline: run it with --save on a system that you trust" >&2; exit 2; }
verdict=$(awk -F'\t' '
	NR == FNR { old[$1] = $2; next }
	{ seen[$1] = 1 }
	$2 == "fail" && old[$1] != "fail" { print "WORSE: " $1 " (" $3 ")"; bad++ }
	$2 == "missing" && old[$1] != "missing" { print "WORSE: " $1 " did not run (" $3 ")"; bad++ }
	$2 ~ /^[0-9]+$/ && $2 < old[$1] * 0.9 { print "WORSE: " $1 " " $2 ", was " old[$1]; bad++ }
	$2 == "pass" && old[$1] == "fail" { print "better: " $1 }
	END {
		for (n in old) if (!(n in seen) && old[n] == "pass") { print "WORSE: " n " is gone"; bad++ }
		print bad ? "GATE CLOSED: " bad " results got worse" : "GATE OPEN: nothing got worse"
		exit bad > 0
	}' "$BASELINE" "$results")
code=$?
echo "$verdict"
python3 -I - "$code" "$(tail -1 <<<"$verdict")" >/var/lib/m5-gate/last-gate.json <<'EOF'	# for m5-certify-all.py
import json, os, sys, time
print(json.dumps({"kernel": os.uname().release, "date": time.strftime("%F %T"), "exit": int(sys.argv[1]), "verdict": sys.argv[2]}))
EOF
exit "$code"
