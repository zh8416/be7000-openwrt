#!/bin/sh
# Build a detached kernel BTF for the Beam WRT Linux 7.3.8 firmware.
#
# The shipped 7.3.8 kernel was compiled with CONFIG_DEBUG_INFO_REDUCED and
# without CONFIG_DEBUG_INFO_BTF, so it has no /sys/kernel/btf/vmlinux. honk's
# CO-RE eBPF needs BTF; it accepts an external file at /usr/lib/debug/boot/
# vmlinux. We rebuild a "shadow" vmlinux from the SAME source tree and .config
# the firmware used (v1.6.8 includes CONFIG_NET_CLS_BPF=m), flip on BTF
# options, and pahole-encode a detached BTF. No change to the real kernel
# config, no change to its recomputed kmod ABI, no kmod rebuild here.
#
# Runs natively on an ARM64 host with the fork's release source tarball.
set -eu

SRC="$1"          # extracted dir containing src/linux-7.3.8
OUT="$2"          # output dir for the finished apk + index
KEY="${3:-}"      # APK signing private key (PEM); empty = unsigned
KERNEL_VERSION=7.3.8

K="$SRC/src/linux-7.3.8"
[ -f "$K/Makefile" ] && [ -f "$K/.config" ] && [ -x "$K/scripts/config" ] || {
    echo "missing kernel source/.config/scripts/config at $K" >&2; exit 1; }
command -v pahole >/dev/null || { echo "pahole not found" >&2; exit 1; }
# pahole --version prints different formats across distros (e.g. "1" on Ubuntu
# dwarves 1.25, "1.25" upstream). Check the actual capability we need instead.
pahole --help 2>&1 | grep -q -- '--btf_encode_detached' || {
    echo "pahole lacks --btf_encode_detached (need dwarves >= 1.22)" >&2; exit 1; }
echo "pahole version string: $(pahole --version 2>&1 | head -1)"

mkdir -p "$OUT"

# Point scripts/config at this kernel's .config and enable the BTF chain.
cfg="$K/scripts/config"
"$cfg" --file "$K/.config" \
    --disable DEBUG_INFO_REDUCED \
    --disable DEBUG_INFO_SPLIT \
    --disable DEBUG_INFO_NONE \
    --enable DEBUG_INFO \
    --enable DEBUG_INFO_BTF \
    --enable DEBUG_KERNEL \
    --enable BPF \
    --enable BPF_SYSCALL \
    --enable KPROBES \
    --enable KPROBE_EVENTS \
    --enable FTRACE \
    --enable PROBES \
    --enable DEBUG_FS \
    --set-str EXTRA_FIRMWARE "" \
    --set-str INITRAMFS_SOURCE ""

# Native ARM64 build; keep LOCALVERSION empty to match the firmware uname -r.
make -C "$K" olddefconfig
KBUILD_BUILD_USER=beam-build KBUILD_BUILD_HOST=github LOCALVERSION='' \
    make -C "$K" -j"${JOBS:-$(nproc)}" vmlinux

[ -f "$K/vmlinux" ] || { echo "vmlinux not produced" >&2; exit 1; }
pahole --jobs="$(nproc)" \
    --btf_encode_detached="$OUT/vmlinux.btf" \
    "$K/vmlinux"
[ -s "$OUT/vmlinux.btf" ] || { echo "BTF not produced" >&2; exit 1; }
echo "BTF bytes: $(wc -c < "$OUT/vmlinux.btf")"

# Package the BTF as a noarch-style apk that installs the file at the exact
# path honk looks for. Name it vmlinux-btf-<kernel>-r1 so honk's auto-detect
# and manual 'apk add vmlinux-btf' both work.
root="$OUT/root"
rm -rf "$root" && mkdir -p "$root/usr/lib/debug/boot"
cp "$OUT/vmlinux.btf" "$root/usr/lib/debug/boot/vmlinux"
ln -sf vmlinux "$root/usr/lib/debug/boot/vmlinux-$KERNEL_VERSION"
echo "BTF staged at $root/usr/lib/debug/boot/vmlinux"
echo "=== BTF GEN DONE ==="
