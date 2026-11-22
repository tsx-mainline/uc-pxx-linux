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
echo "$N ok, $F failed"
[ "$F" = 0 ]
