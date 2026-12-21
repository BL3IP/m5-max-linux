#!/bin/bash
# Build the M5 Max (J714c) bring-up kernel, DTB and test initramfs on Fedora.
set -euo pipefail

ROOT=~/m5-bringup
SRC=$ROOT/linux
OUT=$ROOT/kbuild
STAGE=$ROOT/builds/linux-m5
DTS_DIR=$SRC/arch/arm64/boot/dts/apple
MK="make -C $SRC O=$OUT ARCH=arm64 LLVM=1 -j$(nproc)"

mkdir -p "$OUT" "$STAGE"

echo "== [1/5] install DTS"
cp "$ROOT/scripts/t6050-j714c.dts" "$DTS_DIR/"
grep -q "t6050-j714c.dtb" "$DTS_DIR/Makefile" ||
	echo 'dtb-$(CONFIG_ARCH_APPLE) += t6050-j714c.dtb' >>"$DTS_DIR/Makefile"

echo "== [2/5] configure (defconfig + full asahi.config, Rust + modules)"
if [ ! -f "$OUT/.config" ]; then
	$MK defconfig asahi.config
	if ! $MK rustavailable; then echo "RUST_UNAVAILABLE"; exit 3; fi
	"$SRC/scripts/config" --file "$OUT/.config" \
		-e RUST -e MODULES -e ARM64_16K_PAGES \
		-e SERIAL_SAMSUNG -e SERIAL_SAMSUNG_CONSOLE \
		-e FB_SIMPLE -e DRM_SIMPLEDRM -e FRAMEBUFFER_CONSOLE \
		-e DEVTMPFS -e DEVTMPFS_MOUNT -e BLK_DEV_INITRD \
		-d DEBUG_INFO_BTF
	$MK olddefconfig
fi

echo "== [3/5] build Image.gz + dtb"
$MK Image.gz modules apple/t6050-j714c.dtb
$MK INSTALL_MOD_PATH="$STAGE/modroot" INSTALL_MOD_STRIP=1 modules_install

echo "== [4/5] build nolibc init + initramfs"
NOLIBC=$OUT/nolibc-sysroot
mkdir -p "$NOLIBC"
make -C "$SRC/tools/include/nolibc" ARCH=arm64 OUTPUT="$NOLIBC/" headers >/dev/null
$MK headers_install INSTALL_HDR_PATH="$NOLIBC/sysroot" >/dev/null
aarch64-linux-gnu-gcc -Os -static -nostdlib -fno-asynchronous-unwind-tables \
	-fno-stack-protector -include "$NOLIBC/sysroot/include/nolibc.h" -I "$NOLIBC/sysroot/include" \
	"$ROOT/scripts/m5init.c" -o "$STAGE/init" -lgcc
cat >"$STAGE/initramfs.list" <<EOF
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
dir /proc 0755 0 0
dir /sys 0755 0 0
file /init $STAGE/init 0755 0 0
EOF
"$OUT/usr/gen_init_cpio" "$STAGE/initramfs.list" | gzip -9 >"$STAGE/initramfs.cpio.gz"

echo "== [5/5] stage artifacts"
cp "$OUT/arch/arm64/boot/Image.gz" "$OUT/System.map" "$STAGE/"
cp "$OUT/arch/arm64/boot/dts/apple/t6050-j714c.dtb" "$STAGE/"
ls -la "$STAGE"
echo "BUILD_OK $(date)"
