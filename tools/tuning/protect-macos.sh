#!/bin/bash
# Make the partitions of macOS read-only for Linux, from now on and after every start.
#
#   sudo ./protect-macos.sh           write and apply the rule
#   sudo ./protect-macos.sh remove    take it away; the partitions are writeable at once
#
# Left writeable on purpose:
#   - iBootSystemContainer, where the Secure Enclave driver stores its records
#   - the small APFS container that starts this Linux, which its updates change
# This guards against a wrong dd or mkfs on a partition, not against root: whole-disk writes to
# /dev/nvme0n1 still work, and so does "blockdev --setrw".
set -euo pipefail
rule=/etc/udev/rules.d/99-protect-macos-apfs.rules
apfs=7c3457ef-0000-11aa-aa11-00306543ecac
recovery=52637672-7900-11aa-aa11-00306543ecac
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }

protected() { sed -n 's/.*ID_PART_ENTRY_UUID}=="\([^"]*\)".*/\1/p' "$rule" 2>/dev/null || true; }

if [ "${1:-}" = remove ]; then
	for id in $(protected); do blockdev --setrw "/dev/disk/by-partuuid/$id"; done
	rm -f "$rule"
	udevadm control --reload
	echo "Removed."
	exit
fi

# The volume group of the running system tells its container apart from the others.
starts_this_linux() {
	python3 -I - "$1" <<'PY'
import sys
sys.path.insert(0, "/usr/lib/aurora-wifi-firmware")
from asahi_firmware import apfs_ro
own = open("/proc/device-tree/chosen/apfs-preboot-uuid").read().strip("\0\n").lower()
groups = [v.group.lower() for v in apfs_ro.Container(sys.argv[1]).volumes()]
print("yes" if own in groups else "no")
PY
}

lines=() own=0
while read -r path type id; do
	case $type in
		"$recovery") ;;
		"$apfs")
			answer=$(starts_this_linux "$path")		# an error stops the script: never guess here
			if [ "$answer" = yes ]; then own=$((own + 1)); echo "$path starts this Linux: stays writeable"; continue; fi ;;
		*) continue ;;
	esac
	lines+=("ACTION!=\"remove\", SUBSYSTEM==\"block\", ENV{ID_PART_ENTRY_UUID}==\"$id\", RUN+=\"/usr/sbin/blockdev --setro \$devnode\"")
	echo "$path: read-only"
done < <(lsblk -nrpo PATH,PARTTYPE,PARTUUID)
[ "$own" = 1 ] || { echo "found $own containers that start this Linux, expected 1; nothing changed" >&2; exit 1; }
[ "${#lines[@]}" -gt 0 ] || { echo "no macOS partition found; nothing changed" >&2; exit 1; }

{ echo "# Written by protect-macos.sh: partitions of macOS and its recovery system"; printf '%s\n' "${lines[@]}"; } >"$rule"
if command -v restorecon >/dev/null; then restorecon "$rule"; fi
udevadm control --reload
udevadm trigger --settle --subsystem-match=block --action=change
for id in $(protected); do
	[ "$(blockdev --getro "/dev/disk/by-partuuid/$id")" = 1 ] || { echo "$id is still writeable" >&2; exit 1; }
done
echo "Done: ${#lines[@]} partitions are read-only."
