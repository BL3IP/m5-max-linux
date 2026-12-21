#!/bin/bash
# Boot a modified device tree on an Aurora Linux Mac through aura-try, with automatic rollback.
# Run on the Mac itself, as root.
#
# Aurora composes Stage 2 (aura + DTB + U-Boot) from the running kernel's DTBs in
# /usr/lib/modules/<krel>/dtb, and refuses when /boot/dtb-<krel> differs from them.
# This script swaps one board DTB in both places and lets update-aura arm a trial:
# the next boot tries the new Stage 2 once, aurora-stage2-commit makes it permanent
# after a good boot, and a boot that fails falls back to the kept image.
#
#   m5_dtb_trial.sh stage   <board.dtb>   back up the installed DTB, install this one, arm a trial
#   m5_dtb_trial.sh restore               put the backed-up DTB back and arm a trial of it
#   m5_dtb_trial.sh status                show DTB hashes and the trial/commit state
set -euo pipefail

KREL=$(uname -r)
BOARD=$(tr '\0' '\n' </proc/device-tree/compatible | head -1 | cut -d, -f2)   # e.g. j714c
SOC=$(tr '\0' '\n' </proc/device-tree/compatible | sed -n 2p | cut -d, -f2)  # e.g. t6050
NAME="$SOC-$BOARD.dtb"
SRC=/usr/lib/modules/$KREL/dtb/apple/$NAME
BOOT=/boot/dtb-$KREL/apple/$NAME
BACKUP=/var/lib/m5-dtb-trial/$KREL-$NAME.orig

die() { echo "m5_dtb_trial: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
[ -f "$SRC" ] && [ -f "$BOOT" ] || die "no $NAME for $KREL"

install_dtb() {
	install -m 0644 "$1" "$SRC"
	install -m 0644 "$1" "$BOOT"
	sync
	update-aura
}

case "${1:-}" in
stage)
	new=${2:?usage: stage <board.dtb>}
	command -v fdtdump >/dev/null && { fdtdump "$new" >/dev/null 2>&1 || die "$new is not a valid DTB"; }
	cmp -s "$SRC" "$BOOT" || die "$SRC and $BOOT already differ; fix that first"
	mkdir -p "$(dirname "$BACKUP")"
	[ -f "$BACKUP" ] || cp -p "$SRC" "$BACKUP"
	install_dtb "$new"
	echo "trial armed; reboot to try it (backup: $BACKUP)"
	;;
restore)
	[ -f "$BACKUP" ] || die "no backup at $BACKUP"
	install_dtb "$BACKUP"
	echo "original DTB re-armed as a trial; reboot to return to it"
	;;
status)
	sha256sum "$SRC" "$BOOT" /sys/firmware/fdt ${BACKUP:+$(ls "$BACKUP" 2>/dev/null)} | cut -c1-16,65-
	echo "this boot's trial: $(tr -d '\0' </proc/device-tree/chosen/aurora,trial 2>/dev/null || echo none)"
	systemctl --no-pager -o cat -n 3 status aurora-stage2-commit 2>/dev/null | tail -3 || true
	;;
*)
	sed -n 2,14p "$0"; exit 1 ;;
esac
