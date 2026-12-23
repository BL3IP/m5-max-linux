#!/bin/bash
# Build the kernel, aura or Mesa twice and compare every file.
#
#   repro.sh kernel SOURCE CONFIG    Image, vmlinux, all modules and device trees, and an SPDX bill of materials
#   repro.sh aura   SOURCE           Stage 1 and Stage 2
#   repro.sh mesa   SOURCE           the Vulkan and OpenGL drivers; run this one on the Mac
#
# The two builds run in fresh containers without a network, with other host names, thread counts and
# start times. SOURCE is a git checkout and stays unchanged. Results: ./repro-<what>/ with one
# manifest of SHA-256 sums per build, packages.lock and, for the kernel, sbom-*.spdx.json.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
what=${1:-}; src=$(realpath "${2:-/nonexistent}")
[ -e "$src/.git" ] || { sed -n 2,13p "$0"; exit 2; }
image=m5-repro
[ "$what" = mesa ] && image=ghcr.io/aurora-silicon/mesa-ci:fedora44
out=$PWD/repro-$what
mkdir -p "$out"
[ "$what" = mesa ] || podman build -q -t m5-repro "$here" >/dev/null
podman run --rm $image sh -c "cat /packages.lock 2>/dev/null || rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH} %{SHA256HEADER}\n' | sort" >"$out/packages.lock"
epoch=$(git -C "$src" log -1 --format=%ct)

case $what in
kernel)
	config=$(realpath "$3")
	cp "$config" "$out/config"
	# a random signing key would make every build different
	"$src/scripts/config" --file "$out/config" -d LOCALVERSION_AUTO -d MODULE_SIG_ALL -d MODULE_SIG_FORCE \
		--set-str MODULE_SIG_KEY "" --set-str SYSTEM_TRUSTED_KEYS "" --set-str SYSTEM_REVOCATION_KEYS ""
	inside='cp /in/config /out/.config
		export KBUILD_BUILD_TIMESTAMP="@$SOURCE_DATE_EPOCH" KBUILD_BUILD_USER=m5 KBUILD_BUILD_HOST=repro KBUILD_BUILD_VERSION=1
		M="make -s -C /src O=/out ARCH=arm64 LLVM=1 -j$JOBS"
		$M olddefconfig && $M Image modules dtbs
		if [ "$RUN" = b ]; then $M sbom && cp /out/sbom-*.spdx.json /in/; fi
		cd /out && { sha256sum .config System.map vmlinux arch/arm64/boot/Image; find . -name "*.ko" -o -name "*.dtb" | sort | xargs sha256sum; } >/in/manifest-$RUN.txt' ;;
aura)
	mkdir -p "$out/cargo"
	flags='USE_CLANG=1 BUILDSTD=1 RELEASE=1 CHAINLOADING=1 BUILTIN_LOGO=aurora'
	# the Rust library's own crates: fetched once, then used offline
	podman run --rm --security-opt label=disable -v "$src:/src:ro" -v "$out/cargo:/cargo" -e CARGO_HOME=/cargo $image \
		bash -c "cp -r /src /work && make -C /work -j$(nproc) $flags >/dev/null 2>&1"
	inside="export CARGO_HOME=/in/cargo CARGO_NET_OFFLINE=true
		cp -r /src /work && cd /work
		for stage in 'stage1 ' 'stage2 ESP_STAGE2=1'; do
			set -- \$stage; name=\$1; shift
			make -s clean >/dev/null; make -j\$JOBS $flags \"\$@\" >/out/\$name.log 2>&1 || { tail -20 /out/\$name.log; exit 1; }
			cp build/aura.bin /out/\$name.bin; cp build/aura.elf /out/\$name.elf
		done
		cd /out && sha256sum *.bin *.elf >/in/manifest-\$RUN.txt" ;;
mesa)
	inside='export CC=clang CXX=clang++
		meson setup /out/build /src -Dgallium-drivers=aurora -Dvulkan-drivers=aurora -Dplatforms=wayland,x11 -Dbuildtype=release >/out/log
		ninja -C /out/build -j$JOBS >>/out/log || { tail -20 /out/log; exit 1; }
		DESTDIR=/out/root meson install -C /out/build >>/out/log
		cd /out/root && find . -type f | sort | xargs sha256sum >/in/manifest-$RUN.txt' ;;
*) sed -n 2,13p "$0"; exit 2 ;;
esac

for run in a b; do
	jobs=$(nproc); [ $run = b ] && jobs=$((jobs / 2 - 1))
	rm -rf "$out/build-$run"; mkdir "$out/build-$run"
	start=$(date +%s)
	podman run --rm --network none --security-opt label=disable --hostname "host-$run" -v "$src:/src:ro" -v "$out:/in" \
		-v "$out/build-$run:/out" -e JOBS=$jobs -e RUN=$run -e SOURCE_DATE_EPOCH="$epoch" $image bash -ec "$inside" >"$out/log-$run.txt" 2>&1 ||
		{ tail -20 "$out/log-$run.txt"; echo "build $run failed"; exit 1; }
	echo "build $run: $jobs threads, $(($(date +%s) - start)) s, $(wc -l <"$out/manifest-$run.txt") files"
done
if cmp -s "$out/manifest-a.txt" "$out/manifest-b.txt"; then
	echo "IDENTICAL: $what at $(git -C "$src" rev-parse --short=12 HEAD), $(wc -l <"$out/manifest-a.txt") files, manifest $(sha256sum <"$out/manifest-a.txt" | cut -c1-16)"
else
	echo "DIFFERENT:"; diff "$out/manifest-a.txt" "$out/manifest-b.txt" | sed -n 's/^< [0-9a-f]*  /  /p' | head -20; exit 1
fi
