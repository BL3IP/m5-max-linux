#!/bin/bash
# Build the M5 Max (J714c) boot chain from Aurora Silicon sources on Fedora:
#   aura Stage 1 + ESP Stage 2 (pinned tag), aurora-silicon/linux kernel + J714c DTB + modules.
# Every artifact is staged with its source revision and SHA-256 for provenance/rollback.
set -euo pipefail

ROOT=~/m5-bringup
UP=$ROOT/upstream
AURA_TAG=${AURA_TAG:-v1.0.0b23}
LINUX_REF=${LINUX_REF:-origin/main}
OUT=$ROOT/builds/aurora-$(date +%Y%m%d)
KOUT=$ROOT/kbuild-aurora
mkdir -p "$OUT"

log() { echo "== $(date +%H:%M:%S) $*"; }

# ---------- aura ----------
log "aura: checkout $AURA_TAG"
cd "$UP/aura"
git fetch -q --tags origin
git checkout -q "$AURA_TAG"
rustup target add aarch64-unknown-none-softfloat >/dev/null 2>&1 || true
AURA_REV=$(git describe --tags --always)

build_aura() { # $1 = output name, rest = make flags
	local name=$1; shift
	log "aura: build $name ($*)"
	make -s clean >/dev/null 2>&1 || true
	make -j"$(nproc)" USE_CLANG=1 BUILDSTD=1 "$@" >"$OUT/$name.build.log" 2>&1
	cp build/aura.bin "$OUT/$name.bin"
}
build_aura aura-stage1 RELEASE=1 CHAINLOADING=1 BUILTIN_LOGO=aurora
build_aura aura-stage2 RELEASE=1 CHAINLOADING=1 ESP_STAGE2=1 BUILTIN_LOGO=aurora
build_aura aura-dev CHAINLOADING=1
cp -r proxyclient "$OUT/aura-proxyclient"

# ---------- kernel ----------
log "linux: checkout $LINUX_REF"
cd "$UP/aurora-linux"
git fetch -q origin
WT=$UP/aurora-linux-wt
if [ ! -d "$WT" ]; then
	git worktree add -q --detach "$WT" "$LINUX_REF"
else
	git -C "$WT" checkout -q --detach "$LINUX_REF"
fi
LINUX_REV=$(git -C "$WT" rev-parse --short=12 HEAD)
mkdir -p "$KOUT"
MK="make -C $WT O=$KOUT ARCH=arm64 LLVM=1 -j$(nproc)"
log "linux: configure aurora_defconfig @ $LINUX_REV"
$MK aurora_defconfig >/dev/null
$MK rustavailable >/dev/null
log "linux: build Image.gz modules dtb"
$MK Image.gz modules apple/t6050-j714c.dtb >"$OUT/linux.build.log" 2>&1
KREL=$($MK -s kernelrelease)
$MK INSTALL_MOD_PATH="$OUT/modroot" INSTALL_MOD_STRIP=1 modules_install >/dev/null
cp "$KOUT/arch/arm64/boot/Image.gz" "$KOUT/System.map" "$KOUT/.config" "$OUT/"
cp "$KOUT/arch/arm64/boot/dts/apple/t6050-j714c.dtb" "$OUT/"

# ---------- provenance ----------
{
	echo "built: $(date -Is) on $(hostname)"
	echo "aura: $AURA_REV"
	echo "linux: $LINUX_REV ($KREL)"
	(cd "$OUT" && sha256sum ./*.bin Image.gz t6050-j714c.dtb)
} >"$OUT/MANIFEST.txt"
cat "$OUT/MANIFEST.txt"
log "BUILD_AURORA_OK"
