#!/bin/sh
# Host test for ci/build-kernel.sh. It does not build a kernel and needs no
# network. It checks the pin, the required initramfs input, the config
# fragment and the device trees.
set -u
HERE=$(cd "$(dirname "$0")/../.." && pwd)
S=$HERE/ci/build-kernel.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
N=0 F=0
ok()  { N=$((N + 1)); echo "  ok: $*"; }
bad() { F=$((F + 1)); echo "  FAIL: $*"; }

echo "== the pins =="
for fl in lts stable; do
	rev=$(grep -v '^#' "$HERE/kernel/KERNEL_REV.$fl" 2>/dev/null | head -n 1 | tr -d ' \n')
	case $rev in
	*[!0-9a-f]*|"") bad "KERNEL_REV.$fl is not 40 hex digits";;
	*) [ ${#rev} = 40 ] && ok "KERNEL_REV.$fl has a 40 digit hash" || bad "KERNEL_REV.$fl is not 40 hex digits";;
	esac
	case $rev in *[!0]*) ok "the $fl pin is not the placeholder";; *) bad "the $fl pin is all zeros";; esac
	head -n 1 "$HERE/kernel/KERNEL_REV.$fl" | grep -q "^# tsx-mainline/linux, branch uc-pxx-$fl " && ok "KERNEL_REV.$fl names the branch uc-pxx-$fl" || bad "KERNEL_REV.$fl: no header line of the branch uc-pxx-$fl"
	eval "rev_$fl=\$rev"
done
[ "$rev_lts" != "$rev_stable" ] && ok "the two flavors pin two revisions" || bad "lts and stable pin the same revision"

echo "== the flavors =="
grep -q '^case $FLAVOR in lts|stable) ;; \*) usage;; esac$' "$S" && ok "the script takes --flavor lts and stable, and nothing else" || bad "the flavor check of the script"
mkdir -p "$T/fb"; printf '#!/bin/sh\nexit 0\n' > "$T/fb/aarch64-linux-gnu-gcc"; chmod +x "$T/fb/aarch64-linux-gnu-gcc"
for fl in next LTS ""; do
	out=$(PATH="$T/fb:$PATH" bash "$S" --flavor "$fl" --src "$T/src" --initramfs /dev/null 2>&1) && bad "--flavor '$fl' must fail" || ok "--flavor '$fl': refused"
done

echo "== the build input =="
mkdir "$T/bin"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/aarch64-linux-gnu-gcc"; chmod +x "$T/bin/aarch64-linux-gnu-gcc"
out=$(PATH="$T/bin:$PATH" bash "$S" --flavor lts --src "$T/src" 2>&1) && bad "no --initramfs must fail" || ok "no --initramfs: error"
case $out in *"--initramfs FILE is required"*) ok "the error names --initramfs";; *) bad "unclear error: $out";; esac
out=$(PATH="$T/bin:$PATH" bash "$S" --flavor lts --src "$T/src" --initramfs "$T/none.cpio" 2>&1) && bad "a missing cpio must fail" || ok "missing cpio file: error"
case $out in *"no initramfs"*) ok "the error names the file";; *) bad "unclear error: $out";; esac

echo "== the fragment and the device trees =="
grep -q 'defconfig uc-pxx.config' "$S" && ok "the config fragment is uc-pxx.config" || bad "no uc-pxx.config"
grep -q 'INITRAMFS_SOURCE' "$S" && grep -q 'INITRAMFS_COMPRESSION_XZ' "$S" && ok "the script sets the initramfs source and xz" || bad "no initramfs config"
# The Image holds its config (CONFIG_IKCONFIG): the source must be the
# relative name of the copy in the build folder, never a path of the host.
grep -q -- '--set-str INITRAMFS_SOURCE initramfs.cpio ' "$S" && ok "the initramfs source is the relative name initramfs.cpio" || bad "the initramfs source is not the relative name"
grep -q 'cp "$INITRAMFS" "$BUILD/initramfs.cpio"' "$S" && ok "the script copies the initramfs into the build folder" || bad "no copy of the initramfs in the build folder"
for d in rk3399-crestron-ucp10.dtb rk3399-crestron-ucp8.dtb; do
	grep -q "$d" "$S" && ok "builds $d" || bad "does not build $d"
done
echo "== reproducible build =="
grep -q -- '--no-tags origin' "$S" && ok "the fetch takes no tags" || bad "the fetch takes tags"
grep -q -- '--tags origin' "$S" && bad "a fetch with --tags" || ok "no fetch with --tags"
grep -q 'KBUILD_BUILD_TIMESTAMP=${KBUILD_BUILD_TIMESTAMP:-$(git' "$S" && ok "the build timestamp defaults to the commit time" || bad "no default build timestamp"
grep -q 'WANT_KREL=' "$S" && grep -q 'GOT_KREL" = "$WANT_KREL"' "$S" && ok "the release is checked before the build" || bad "no release check"
grep -q 'tar --sort=name --mtime=' "$S" && grep -q 'gzip -n' "$S" && ok "the modules tarball is packed in order with fixed times" || bad "modules tarball not reproducible"
grep -q 'build-info.txt' "$S" && ok "build-info.txt is written" || bad "no build-info.txt"
grep -q 'export KCFLAGS="-ffile-prefix-map=$SRC=. -ffile-prefix-map=$BUILD=."' "$S" && ok "the debug info does not name the build folders (build-id)" || bad "no file-prefix-map"
echo "== firmware in the Image =="
grep -q "^LINUX_FIRMWARE_TAG=20261019$" "$S" && ok "linux-firmware is pinned to the tag 20261019" || bad "no linux-firmware tag pin"
grep -q "^FW_PINS='rockchip/dptx.bin 203c5f061fb5075e4ca5398f8becc74e7cc450b494af857da5400788a7eae20b LICENSES/LICENCE.rockchip$" "$S" && ok "dptx.bin is pinned by sha256, with its licence" || bad "no sha256 pin of dptx.bin"
grep -q "^LICENSES/LICENCE.rockchip 7fb58459645a17bc8bbcf39f3e112fad7404f804027279b6c3a7f13401e5f380 -'$" "$S" && ok "LICENCE.rockchip is pinned by sha256" || bad "no sha256 pin of LICENCE.rockchip"
grep -q 'curl -fsSL' "$S" && ok "the fetch fails on an HTTP error" || bad "the fetch does not use curl -f"
grep -q 'has sha256 $got, not the pin $want' "$S" && ok "a file with another sha256 stops the build" || bad "no sha256 check of the firmware"
grep -q -- '--set-str EXTRA_FIRMWARE_DIR' "$S" && grep -q 'realpath --relative-to="$SRC" "$BUILD/firmware"' "$S" && ok "EXTRA_FIRMWARE_DIR is the build folder, relative to the source" || bad "EXTRA_FIRMWARE_DIR is not set relative"
grep -q 'FILES="$FILES firmware.txt"' "$S" && ok "firmware.txt and the licence go to the output and sha256sums.txt" || bad "no licence in the output"
# The pin lookup on its own: a pinned file, its licence, an unknown file.
eval "$(sed -n "/^FW_PINS='/,/-'\$/p; /^fw_pin()/p" "$S")"
[ "$(fw_pin rockchip/dptx.bin 2)" = 203c5f061fb5075e4ca5398f8becc74e7cc450b494af857da5400788a7eae20b ] && ok "fw_pin gives the dptx.bin sha256" || bad "fw_pin dptx.bin sha256"
[ "$(fw_pin rockchip/dptx.bin 3)" = LICENSES/LICENCE.rockchip ] && ok "fw_pin gives the dptx.bin licence" || bad "fw_pin dptx.bin licence"
[ -z "$(fw_pin rockchip/other.bin 2)" ] && ok "fw_pin gives nothing for a file with no pin" || bad "fw_pin of an unknown file"
echo "$N ok, $F failed"
[ "$F" = 0 ]
