#!/usr/bin/env bash
# setup_m5_host.sh - Stage 1 host bootstrap for the M5 Max bring-up (Fedora 45, x86_64 RTX laptop).
# Idempotent: every step checks its own result and is skipped once done. Safe to re-run.
# Log: ~/m5-bringup/logs/setup_m5_host-<timestamp>.log   Lock: ~/m5-bringup/build-manifest.lock
set -Eeuo pipefail

ROOT="$HOME/m5-bringup"
SRC_PREFIX=/usr/local
RUST_TOOLCHAIN=stable
mkdir -p "$ROOT/logs"
LOG="$ROOT/logs/setup_m5_host-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG") 2>&1
trap 'echo "!! FAILED at line $LINENO: $BASH_COMMAND"' ERR

step() { echo; echo "==== [$(date +%H:%M:%S)] $*"; }
[ "$(id -u)" -ne 0 ] || { echo "Run as your normal user (uses sudo itself)."; exit 1; }
sudo -n true 2>/dev/null || { echo "Needs passwordless sudo."; exit 1; }

# ---------- 1. Remote access + base tooling ----------
step "1. Tailscale SSH, Node.js, tmux, Claude Code"
sudo dnf install -y -q tailscale nodejs npm tmux git curl jq rsync
sudo systemctl enable --now tailscaled
tailscale status >/dev/null 2>&1 || echo "NOTE: tailscale not logged in - run: sudo tailscale up --ssh"
if ! command -v claude >/dev/null && [ ! -x "$HOME/.local/bin/claude" ]; then
  curl -fsSL https://claude.ai/install.sh | bash
fi
"$HOME/.local/bin/claude" --version || true

# ---------- 2. Cross-build, kernel, debug & RE dependencies ----------
step "2. Cross toolchains + build/debug dependencies"
PKGS=(
  gcc-aarch64-linux-gnu gcc-c++-aarch64-linux-gnu binutils-aarch64-linux-gnu
  clang lld llvm llvm-devel llvm-bolt
  meson ninja-build cmake make bison flex bc cpio dtc openssl-devel openssl
  elfutils-libelf-devel ncurses-devel dwarves perl rsync xz zstd
  gdb crash bpftrace v4l-utils
  python3 python3-pip python3-devel python3-construct python3-pyserial python3-pyusb
  libusb1-devel autoconf automake libtool pkgconf-pkg-config
  libcurl-devel libzip-devel readline-devel systemd-devel
  minicom picocom usbutils
)
sudo dnf install -y -q --skip-unavailable "${PKGS[@]}"
MISSING=()
for p in "${PKGS[@]}"; do rpm -q "$p" >/dev/null 2>&1 || MISSING+=("$p"); done
[ ${#MISSING[@]} -eq 0 ] && echo "all packages present" || echo "NOT AVAILABLE on this Fedora: ${MISSING[*]}"
# Fedora's gdb is built with all targets (= gdb-multiarch); expose the familiar name.
command -v gdb-multiarch >/dev/null || sudo ln -sf "$(command -v gdb)" /usr/local/bin/gdb-multiarch

# Apple DFU/restore stack from upstream git (Fedora packages lag new SoCs).
step "2b. libplist -> libimobiledevice-glue -> libusbmuxd -> libtatsu -> libimobiledevice -> libirecovery -> idevicerestore (+ usbmuxd)"
LIBIMD="$ROOT/builds/libimobiledevice"
mkdir -p "$LIBIMD"
export PKG_CONFIG_PATH="$SRC_PREFIX/lib/pkgconfig:$SRC_PREFIX/lib64/pkgconfig:${PKG_CONFIG_PATH:-}"
build_ac() { # name repo-url extra-configure-args...
  local name=$1 url=$2; shift 2
  local d="$LIBIMD/$name"
  [ -d "$d/.git" ] || git clone -q "$url" "$d"
  git -C "$d" pull -q --ff-only || true
  local rev; rev=$(git -C "$d" rev-parse HEAD)
  if [ "$(cat "$d/.m5-built" 2>/dev/null)" = "$rev" ]; then echo "$name up to date ($rev)"; return; fi
  ( cd "$d" && ./autogen.sh --prefix="$SRC_PREFIX" "$@" >/dev/null && make -s -j"$(nproc)" >/dev/null && sudo make -s install >/dev/null )
  echo "$rev" > "$d/.m5-built"; echo "$name built ($rev)"
}
build_ac libplist                https://github.com/libimobiledevice/libplist.git --without-cython
build_ac libimobiledevice-glue   https://github.com/libimobiledevice/libimobiledevice-glue.git
build_ac libusbmuxd              https://github.com/libimobiledevice/libusbmuxd.git
build_ac libtatsu                https://github.com/libimobiledevice/libtatsu.git
build_ac libimobiledevice        https://github.com/libimobiledevice/libimobiledevice.git --without-cython
build_ac libirecovery            https://github.com/libimobiledevice/libirecovery.git
build_ac usbmuxd                 https://github.com/libimobiledevice/usbmuxd.git
build_ac idevicerestore          https://github.com/libimobiledevice/idevicerestore.git
echo "$SRC_PREFIX/lib" | sudo tee /etc/ld.so.conf.d/m5-local.conf >/dev/null
echo "$SRC_PREFIX/lib64" | sudo tee -a /etc/ld.so.conf.d/m5-local.conf >/dev/null
sudo ldconfig
"$SRC_PREFIX/bin/idevicerestore" --help >/dev/null 2>&1 && echo "idevicerestore OK" || echo "WARN: idevicerestore did not run"
# kpatch / kpatch-build are not packaged for Fedora: build from upstream.
KP="$ROOT/builds/kpatch"
[ -d "$KP/.git" ] || git clone -q https://github.com/dynup/kpatch.git "$KP"
git -C "$KP" pull -q --ff-only || true
if [ "$(cat "$KP/.m5-built" 2>/dev/null)" != "$(git -C "$KP" rev-parse HEAD)" ]; then
  make -s -C "$KP" -j"$(nproc)" >/dev/null && sudo make -s -C "$KP" install >/dev/null
  git -C "$KP" rev-parse HEAD > "$KP/.m5-built"
fi
echo "kpatch $(kpatch version 2>/dev/null || echo missing)"
# macvdmtool is macOS-only (drives the Mac's own ACE PD controller). On a Linux host the
# equivalent VDM trigger is a Central Scrutinizer / Pico-based vdmtool board - recorded, not built.
echo "macvdmtool: macOS-only; use Central Scrutinizer / Pico vdmtool for Link A on Linux" > "$ROOT/builds/MACVDMTOOL_NOTE.txt"

# ---------- 3. Rust (pinned) ----------
step "3. Rustup + aarch64 targets + rust-src + bindgen-cli"
if [ ! -x "$HOME/.cargo/bin/rustup" ]; then
  curl -fsSL https://sh.rustup.rs | sh -s -- -y --no-modify-path --default-toolchain "$RUST_TOOLCHAIN" --profile minimal
fi
export PATH="$HOME/.cargo/bin:$PATH"
grep -q '.cargo/bin' "$HOME/.bashrc" || echo 'export PATH="$HOME/.cargo/bin:$PATH"' >> "$HOME/.bashrc"
rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal -c rust-src -c rustfmt -c clippy \
  -t aarch64-unknown-none -t aarch64-unknown-none-softfloat -t aarch64-unknown-linux-gnu
command -v bindgen >/dev/null || cargo install --locked bindgen-cli
RUSTC_VER=$(rustc --version | awk '{print $2}')
printf '[toolchain]\nchannel = "%s"\ncomponents = ["rust-src","rustfmt","clippy"]\ntargets = ["aarch64-unknown-none","aarch64-unknown-none-softfloat","aarch64-unknown-linux-gnu"]\nprofile = "minimal"\n' \
  "$RUSTC_VER" > "$ROOT/rust-toolchain.toml"
echo "pinned rust $RUSTC_VER in $ROOT/rust-toolchain.toml"

# ---------- 4. udev rules for Apple DFU / Recovery / m1n1 / 1.8V UART ----------
step "4. udev rules"
RULES=/etc/udev/rules.d/99-apple-m1n1-debug.rules
sudo tee "$RULES" >/dev/null <<'EOF'
# Apple DFU mode
SUBSYSTEM=="usb", ATTR{idVendor}=="05ac", ATTR{idProduct}=="1227", MODE="0660", GROUP="dialout", TAG+="uaccess", SYMLINK+="apple-dfu-%n"
# Apple Recovery mode
SUBSYSTEM=="usb", ATTR{idVendor}=="05ac", ATTR{idProduct}=="1281", MODE="0660", GROUP="dialout", TAG+="uaccess", SYMLINK+="apple-recovery-%n"
# m1n1 USB gadget serial (proxy + console)
SUBSYSTEM=="usb", ATTR{idVendor}=="1209", ATTR{idProduct}=="316d", MODE="0660", GROUP="dialout", TAG+="uaccess"
SUBSYSTEM=="tty", ATTRS{idVendor}=="1209", ATTRS{idProduct}=="316d", MODE="0660", GROUP="dialout", TAG+="uaccess", SYMLINK+="m1n1-%E{ID_USB_INTERFACE_NUM}"
# 1.8V USB-UART adapters: FTDI FT232H, Silicon Labs CP2102N
SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6014", MODE="0660", GROUP="dialout", TAG+="uaccess", SYMLINK+="m5-uart-ft232h"
SUBSYSTEM=="tty", ATTRS{idVendor}=="10c4", ATTRS{idProduct}=="ea60", MODE="0660", GROUP="dialout", TAG+="uaccess", SYMLINK+="m5-uart-cp2102n"
EOF
sudo udevadm control --reload-rules && sudo udevadm trigger
id -nG | grep -qw dialout || sudo usermod -aG dialout "$USER"
echo "rules: $RULES"

# ---------- 5. Source trees + workspace layout ----------
step "5. Asahi / Mesa sources + workspace directories"
mkdir -p "$ROOT"/{traces,adt,syscfg,nor_backup,vendorfw,ipsw_cache,vmcores,builds,tests,scripts,docs}
clone() { # dir url [extra git args]
  local name=$1 d="$ROOT/$1" url=$2; shift 2
  if [ -d "$d/.git" ]; then git -C "$d" fetch -q --all --prune || echo "WARN: fetch $name failed"
  else git clone -q --filter=blob:none "$@" "$url" "$d"; fi
  echo "$name: $(git -C "$d" rev-parse --abbrev-ref HEAD) @ $(git -C "$d" rev-parse --short HEAD)"
}
clone m1n1            https://github.com/AsahiLinux/m1n1.git --recursive
clone u-boot          https://github.com/AsahiLinux/u-boot.git
clone speakersafetyd  https://github.com/AsahiLinux/speakersafetyd.git
clone mesa            https://gitlab.freedesktop.org/mesa/mesa.git
clone linux           https://github.com/AsahiLinux/linux.git
git -C "$ROOT/m1n1" submodule update -q --init --recursive
# m1n1 proxyclient Python environment
if [ ! -x "$ROOT/.venv/bin/python" ]; then python3 -m venv "$ROOT/.venv"; fi
"$ROOT/.venv/bin/pip" install -q --upgrade pip construct pyserial pyusb

# ---------- 6. Reproducibility lock ----------
step "6. build-manifest.lock"
{
  echo "# generated $(date -Is) on $(hostname) - $(. /etc/os-release; echo "$PRETTY_NAME") kernel $(uname -r)"
  echo "[toolchain]"
  for t in aarch64-linux-gnu-gcc clang ld.lld llvm-bolt meson ninja dtc gdb crash bpftrace rustc cargo bindgen python3 node; do
    v=$(command -v "$t" >/dev/null && { "$t" --version 2>&1 || true; } | grep -m1 -v '^\s*$' || echo "missing"); echo "$t = \"$v\""
  done
  echo "[rpm]"; { rpm -q "${PKGS[@]}" 2>/dev/null || true; } | grep -v 'not installed' | sort || true
  echo "[git]"
  for d in m1n1 u-boot speakersafetyd mesa linux; do echo "$d = \"$(git -C "$ROOT/$d" rev-parse HEAD)\""; done
  for d in "$LIBIMD"/*/; do echo "$(basename "$d") = \"$(git -C "$d" rev-parse HEAD)\""; done
} > "$ROOT/build-manifest.lock"
echo "lock: $ROOT/build-manifest.lock"

step "DONE - Stage 1 host bootstrap complete. Log: $LOG"
[ ${#MISSING[@]} -eq 0 ] || echo "Packages unavailable on Fedora (see above): ${MISSING[*]}"
id -nG | grep -qw dialout || echo "NOTE: log out/in once for the dialout group to apply."
