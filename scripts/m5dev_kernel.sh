#!/bin/bash
# Build an aurora-silicon/linux kernel with the M5's own running config and stage it on the M5
# as a NON-default, one-shot GRUB/BLS entry. The installed kernel and Aurora's stage2
# (update-aura) are never touched, so a bad build falls back on the next reboot.
#
#   m5dev_kernel.sh build    [ref]   build on this host (default ref: origin/main)
#   m5dev_kernel.sh deploy           copy to the M5, make initramfs, add a BLS entry
#   m5dev_kernel.sh boot             one-shot reboot into the dev kernel (grub2-reboot)
#   m5dev_kernel.sh remove   [krel]  delete a dev kernel from the M5
#
# KCONFIG=running (default) starts from the M5's running kernel config;
# KCONFIG=<name>_defconfig (e.g. aurora_defconfig) starts from that in-tree defconfig,
# KCONFIG=/path/file from that file.
# KFRAG=/path/<name>.config merges a config fragment on top and fails the build if
# Kconfig drops any option it asks for.
# SRC (kernel tree), KOUT (build folder) and STAGE (result) can be set too; FETCH=no stays offline.
set -euo pipefail

M5=${M5:?set M5=user@host of the target Mac (SSH key login)}
ROOT=~/m5-bringup
SRC=${SRC:-$ROOT/upstream/aurora-linux-wt}
KOUT=${KOUT:-$ROOT/kbuild-m5dev}
STAGE=${STAGE:-$ROOT/builds/m5dev}
MK="make -C $SRC O=$KOUT ARCH=arm64 LLVM=1 -j$(nproc)"
log() { echo "== $(date +%H:%M:%S) $*"; }

build() {
	local ref=${1:-origin/main}
	[ "${FETCH:-yes}" = no ] || git -C "$SRC" fetch -q origin
	git -C "$SRC" checkout -q --detach "$ref"
	local rev; rev=$(git -C "$SRC" rev-parse --short=12 HEAD)
	mkdir -p "$KOUT"
	local kc=${KCONFIG:-running} tag=""
	if [ -f "$kc" ]; then
		log "config: file $kc"
		cp "$kc" "$KOUT/.config"
	elif [ "$kc" = running ]; then
		log "config: M5 running config"
		ssh -o BatchMode=yes "$M5" 'cat /boot/config-$(uname -r)' >"$KOUT/.config"
	else
		log "config: $kc"
		$MK "$kc" >/dev/null
		tag="${kc%_defconfig}-"
	fi
	if [ -n "${KFRAG:-}" ]; then
		log "fragment: $KFRAG"
		"$SRC/scripts/kconfig/merge_config.sh" -m -O "$KOUT" "$KOUT/.config" "$KFRAG" >/dev/null
		local frag; frag=$(basename "$KFRAG"); tag="$tag${frag%.config}-"
	fi
	log "LOCALVERSION=-m5dev-$tag$rev"
	"$SRC/scripts/config" --file "$KOUT/.config" \
		--set-str LOCALVERSION "-m5dev-$tag$rev" -d LOCALVERSION_AUTO \
		-d MODULE_SIG_FORCE -d MODULE_SIG_ALL --set-str MODULE_SIG_KEY "" \
		--set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS ""
	$MK olddefconfig >/dev/null
	if [ -n "${KFRAG:-}" ]; then
		local dropped; dropped=$(grep -E '^(CONFIG_|# CONFIG_)' "$KFRAG" | grep -vxFf "$KOUT/.config" || true)
		[ -z "$dropped" ] || { echo "Kconfig dropped requested options:"; echo "$dropped"; exit 1; }
	fi
	log "build Image modules dtbs @ $rev"
	$MK Image modules apple/t6050-j714c.dtb >"$KOUT/build.log" 2>&1 || {
		tail -30 "$KOUT/build.log"; exit 1; }
	local krel; krel=$($MK -s kernelrelease)
	rm -rf "$STAGE" && mkdir -p "$STAGE/root/boot/dtb-$krel/apple"
	$MK INSTALL_MOD_PATH="$STAGE/root/usr" INSTALL_MOD_STRIP=1 modules_install >/dev/null
	rm -f "$STAGE/root/usr/lib/modules/$krel/build"
	cp "$KOUT/arch/arm64/boot/Image" "$STAGE/root/boot/vmlinuz-$krel"
	cp "$KOUT/.config" "$STAGE/root/boot/config-$krel"
	cp "$KOUT/System.map" "$STAGE/root/boot/System.map-$krel"
	cp "$KOUT/arch/arm64/boot/dts/apple/t6050-j714c.dtb" "$STAGE/root/boot/dtb-$krel/apple/"
	echo "$krel" >"$STAGE/KREL"
	tar -C "$STAGE/root" -czf "$STAGE/m5dev-$krel.tgz" .
	(cd "$STAGE" && sha256sum "m5dev-$krel.tgz" root/boot/vmlinuz-"$krel" >SHA256SUMS)
	log "BUILD_OK $krel"; cat "$STAGE/SHA256SUMS"
}

# The boot loader confines kernel code to a window (128 MB on the M5 Max), which holds the whole image
# and the code of every loaded module. A kernel that is too big starts without some of its drivers,
# possibly without Wi-Fi. Compare it with the window of the Mac and the modules loaded there now.
fits_window() {
	local krel=$1 window image code=0 m f n
	window=$(ssh -o BatchMode=yes "$M5" 'f=/proc/device-tree/chosen/aurora,ctxr-exec-window; [ ! -e $f ] || od -An -tu4 --endian=big -j8 $f' | awk '{print $1 * 4294967296 + $2}')
	[ -n "$window" ] || { log "no code window on this Mac"; return 0; }
	image=$(awk '$3 == "_text" {a = strtonum("0x" $1)} $3 == "_end" {b = strtonum("0x" $1)} END {printf "%d", b - a}' "$STAGE/root/boot/System.map-$krel")
	for m in $(ssh -o BatchMode=yes "$M5" cat /proc/modules | cut -d' ' -f1); do
		f=$(find "$STAGE/root/usr/lib/modules/$krel" -name "${m//_/[-_]}.ko*" -print -quit)
		[ -n "$f" ] || continue
		n=$( (case "$f" in *.zst) zstd -dcq "$f";; *.xz) xz -dc "$f";; *) cat "$f";; esac) >/tmp/m5dev-ko.$$; llvm-readelf -SW /tmp/m5dev-ko.$$ | awk '/ [A-Z]*AX[A-Za-z]* /{sub(/^ *\[ *[0-9]+\] */, ""); s += strtonum("0x" $5)} END {print int((s + 16383) / 16384) * 16384}')
		code=$((code + n))
	done
	rm -f /tmp/m5dev-ko.$$
	[ "$code" -gt $((8 << 20)) ] || { echo "found only $code bytes of module code, so this check is broken"; return 1; }
	log "code window: $((window >> 20)) MB, image $((image >> 20)) MB, modules $((code >> 20)) MB"
	[ $((image + code + (8 << 20))) -le "$window" ] || { echo "too big for the code window (8 MB kept free): leave out some debug options"; return 1; }
}

deploy() {
	local krel; krel=$(cat "$STAGE/KREL")
	fits_window "$krel" || exit 1
	scp -q "$STAGE/m5dev-$krel.tgz" "$M5:/tmp/"
	ssh -o BatchMode=yes "$M5" "sudo bash -s" "$krel" <<'EOF'
set -euo pipefail
krel=$1
tar -C / --no-same-owner -xzf /tmp/m5dev-$krel.tgz ./boot ./usr
rm -f /tmp/m5dev-$krel.tgz
depmod -a "$krel"
# dracut directly (not kernel-install), so update-aura's hook does not run.
dracut -q --force --kver "$krel" "/boot/initramfs-$krel.img"
mid=$(cat /etc/machine-id)
def=$(ls /boot/loader/entries/*"$(uname -r)".conf | head -1)
opts=$(grep '^options' "$def" | cut -d' ' -f2-)
cat >"/boot/loader/entries/$mid-$krel.conf" <<BLS
title M5 dev kernel ($krel)
version $krel
linux /vmlinuz-$krel
initrd /initramfs-$krel.img
options $opts
grub_users \$grub_users
grub_arg --unrestricted
grub_class kernel
BLS
# Keep the installed kernel the saved default.
grub2-editenv - list | grep '^saved_entry'
echo "DEPLOYED $krel"
EOF
}

boot() {
	local krel; krel=$(cat "$STAGE/KREL")
	# The entries directory is root-only, so the glob must expand in a root shell.
	ssh -o BatchMode=yes "$M5" "sudo sh -c 'id=\$(basename /boot/loader/entries/*-$krel.conf .conf); [ -f \"/boot/loader/entries/\$id.conf\" ] && grub2-reboot \"\$id\" && grub2-editenv - list' && sudo systemctl reboot" || true
	log "rebooting into $krel once; waiting"
	for _ in $(seq 1 40); do
		sleep 15
		if r=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$M5" uname -r 2>/dev/null); then
			log "UP: $r"; [ "$r" = "$krel" ] && log "DEV_KERNEL_BOOTED" || log "FELL_BACK"
			return 0
		fi
	done
	log "TIMEOUT: M5 not back; power-cycle it and it will boot the default kernel"
	return 1
}

remove() {
	local krel=${1:-$(cat "$STAGE/KREL")}
	case "$krel" in *-m5dev-*) ;; *) echo "refusing: $krel is not a dev kernel"; exit 1;; esac
	# The entries directory is root-only, so the glob must expand in a root shell.
	ssh -o BatchMode=yes "$M5" "sudo sh -c 'rm -rf /boot/vmlinuz-$krel /boot/initramfs-$krel.img /boot/initramfs-${krel}kdump.img /boot/config-$krel /boot/System.map-$krel /boot/dtb-$krel /usr/lib/modules/$krel /boot/loader/entries/*-$krel.conf' && ! sudo sh -c 'ls /boot/loader/entries/*-$krel.conf' >/dev/null 2>&1 && echo REMOVED $krel"
}

cmd=${1:-}; shift || true
case "$cmd" in
	build|deploy|boot|remove) "$cmd" "$@" ;;
	*) sed -n 2,10p "$0"; exit 1 ;;
esac
