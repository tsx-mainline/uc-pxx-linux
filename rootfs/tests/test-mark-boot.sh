#!/bin/sh
# Host test for the boot-marking hook (rootfs/overlay/etc/uc-pxx-mark-boot.sh),
# for uc-pxx-arm-slot, and for uc-pxx-post-update with the real uc-pxx-arm-slot
# and uc-pxx-bootctl (a stub uc-pxx-update-boot). The scripts run from a copy whose fixed paths point
# into a temporary directory. They use the real uc-pxx-bootctl on a sector
# file, so this test needs a program that runs on the host:
#   UC_PXX_BOOTCTL_RUN="qemu-aarch64-static /path/uc-pxx-bootctl-aarch64" sh rootfs/tests/test-mark-boot.sh
# Without the variable it prints SKIPPED and exits 0. Needs python3 and flock.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
HOOK=$HERE/overlay/etc/uc-pxx-mark-boot.sh
ARM=$HERE/overlay/usr/sbin/uc-pxx-arm-slot
FLASH=$HERE/overlay/usr/sbin/uc-pxx-flash-boot
[ -n "${UC_PXX_BOOTCTL_RUN:-}" ] || { echo "SKIPPED: UC_PXX_BOOTCTL_RUN is not set"; exit 0; }
for t in python3 flock; do command -v "$t" >/dev/null 2>&1 || { echo "SKIPPED: $t is not installed"; exit 0; }; done
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
N=0 F=0
ok()  { N=$((N + 1)); echo "  ok: $*"; }
bad() { F=$((F + 1)); echo "  FAIL: $*"; }
mkdir -p "$T/run" "$T/etc" "$T/bin"

# the scripts with their fixed paths moved into $T
for s in HOOK ARM; do
	eval "src=\$$s"
	sed -e "s#/sys/block/#$T/sysblock/#g" -e "s#/sys/kernel/debug#$T/debug#g" -e "s#/proc/mounts#$T/mounts#g" \
	    -e "s#> /dev/kmsg#>> /dev/kmsg#" -e "s#/run/#$T/run/#g" -e "s#/etc/#$T/etc/#g" -e "s#/proc/cmdline#$T/cmdline#g" \
	    -e "s#/proc/uptime#$T/uptime#g" -e "s#/proc/sys/kernel/tainted#$T/tainted#g" \
	    -e "s#/dev/kmsg#$T/kmsg#g" -e "s#/sys/class/#$T/sys/#g" -e "s#/usr/sbin/uc-pxx-bootctl#$T/bin/uc-pxx-bootctl#g" \
	    -e "s#/usr/sbin/uc-pxx-slot#$T/bin/uc-pxx-slot#g" -e "s#/proc/self/mountinfo#$T/mountinfo#g" \
	    -e "s#/proc/device-tree/chosen/u-boot,bootargs#$T/ubootargs#g" \
	    -e 's/^RUNLEVEL_WAIT_SECS=600/RUNLEVEL_WAIT_SECS=0/' "$src" > "$T/$s.sh"
done
# UC_PXX_BOOTCTL_SYSROOT=1: a uc-pxx-bootctl with its own reliable-write check (newer than 11c2afcd) gets the
# made-up /sys of this test (--sysfs-root); unset: the binary skips its check (--file), so the hook's check is
# tested alone (and 11c2afcd, which has no such option, runs too)
SR=
[ -n "${UC_PXX_BOOTCTL_SYSROOT:-}" ] && SR=" --sysfs-root $T/sysroot"
printf '#!/bin/sh\nexec %s "$@" --file %s/sector --boot-file %s/boot.img%s\n' "$UC_PXX_BOOTCTL_RUN" "$T" "$T" "$SR" > "$T/bin/uc-pxx-bootctl"
mkdir -p "$T/sysroot/sys/kernel"; ln -s "$T/sysblock" "$T/sysroot/sys/block"; ln -s "$T/debug" "$T/sysroot/sys/kernel/debug"
# the real uc-pxx-slot, reading $T/ubootargs (the stand-in of /proc/device-tree/chosen/u-boot,bootargs).
# boot.img is the stand-in of the boot partition of the slot that the hook expects.
sed "s#/proc/device-tree/chosen/u-boot,bootargs#$T/ubootargs#g" "$HERE/overlay/usr/sbin/uc-pxx-slot" > "$T/bin/uc-pxx-slot"
printf '#!/bin/sh\n[ -e "%s/net-up" ] && echo "    inet 192.0.2.10/24"\nexit 0\n' "$T" > "$T/bin/ip"
printf '#!/bin/sh\n[ -e "%s/sshd-up" ]\n' "$T" > "$T/bin/pidof"
chmod 755 "$T"/bin/*
echo "100.00 100.00" > "$T/uptime"; echo 0 > "$T/tainted"
# the eMMC queue and the card's EXT_CSD (the reliable-write precondition of uc-pxx-arm-slot): the values of units 2 and 4
mkcsd() {  # mkcsd WR_REL_PARAM WR_REL_SET REL_WR_SEC_C (hex bytes 166, 167, 222)
	python3 -I - "$T/debug/mmc0/mmc0:0001/ext_csd" "$1" "$2" "$3" <<'PY'
import sys
b = bytearray(512); b[166] = int(sys.argv[2], 16); b[167] = int(sys.argv[3], 16); b[222] = int(sys.argv[4], 16)
open(sys.argv[1], "w").write(b.hex() + "\n")
PY
}
mkemmc() {
	rm -rf "$T/sysblock" "$T/cards" "$T/debug"; mkdir -p "$T/sysblock/mmcblk0/queue" "$T/cards/mmc0:0001" "$T/debug/mmc0/mmc0:0001"
	echo 1 > "$T/sysblock/mmcblk0/queue/fua"; echo "write back" > "$T/sysblock/mmcblk0/queue/write_cache"
	ln -s "$T/cards/mmc0:0001" "$T/sysblock/mmcblk0/device"; mkcsd 14 1f 01; echo "debugfs $T/debug debugfs rw 0 0" > "$T/mounts"
}
mkemmc

# sector A B: "prio,tries,succ" for each slot, valid CRC (big-endian)
mksector() {
	python3 -I - "$T/sector" "$1" "$2" <<'PY'
import binascii, sys
b = bytearray(512)
b[:4] = b"\0AB0"; b[4] = 1
b[8:11] = bytes(int(x) for x in sys.argv[2].split(","))
b[12:15] = bytes(int(x) for x in sys.argv[3].split(","))
b[28:32] = (binascii.crc32(bytes(b[:28])) & 0xffffffff).to_bytes(4, "big")
open(sys.argv[1], "wb").write(b)
PY
}
mkboot() {
	python3 -I - "$T/boot.img" "$1" <<'PY'
import sys
h = bytearray(4096); h[:8] = b"ANDROID!"; h[48:48 + len(sys.argv[2])] = sys.argv[2].encode()
open(sys.argv[1], "wb").write(h)
PY
}
# ubootargs SUFFIX...: the U-Boot command line with these androidboot.slot_suffix words
ubootargs() {
	{ printf 'storagemedia=emmc androidboot.mode=normal'; for x in "$@"; do printf ' androidboot.slot_suffix=%s' "$x"; done
	  printf ' console=ttyFIQ0\000'; } > "$T/ubootargs"
}
# root DEV: the running root file system is DEV (179:22 = system_a, 179:23 = system_b)
root() { printf '22 1 %s / / rw,noatime shared:1 - ext4 /dev/root rw\n' "$1" > "$T/mountinfo"; }
mkdir -p "$T/sys/block/mmcblk0p22" "$T/sys/block/mmcblk0p23"
echo PARTNAME=system_a > "$T/sys/block/mmcblk0p22/uevent"; echo 179:22 > "$T/sys/block/mmcblk0p22/dev"
echo PARTNAME=system_b > "$T/sys/block/mmcblk0p23/uevent"; echo 179:23 > "$T/sys/block/mmcblk0p23/dev"
# reset: A trying {15,7,0}, B successful {14,0,1}, boot_a token tok1, U-Boot started slot A, root system_a,
# healthy system
reset() {
	mksector 15,7,0 14,0,1; mkboot tok1; ubootargs _a; root 179:22
	echo 0 > "$T/tainted"
	echo "console=ttyS2,115200n8 rdinit=/init uc-pxx.id=tok1" > "$T/cmdline"
	rm -rf "$T/run/"*; rm -f "$T/kmsg" "$T/etc/uc-pxx-nomark" "$T/etc/uc-pxx-build-id"; : > "$T/sshd-up"; : > "$T/net-up"
	# OpenRC: the default runlevel has finished starting (softlevel default, no rc.starting)
	mkdir -p "$T/run/openrc"; echo default > "$T/run/openrc/softlevel"
}
marked() { [ "$(od -An -tu1 -j8 -N3 "$T/sector" | tr -s ' ')" = " 15 0 1" ]; }
ab() { od -An -tu1 -j8 -N8 "$T/sector" | tr -s ' '; }
unchanged() { [ "$(od -An -tu1 -j8 -N3 "$T/sector" | tr -s ' ')" = " 15 7 0" ]; }
hook() { PATH="$T/bin:$PATH" sh "$T/HOOK.sh" >/dev/null 2>&1; }

echo "== the hook =="
reset; hook; rc=$?
{ [ $rc = 0 ] && marked; } && ok "a command line token that equals the boot_a header marks A" || bad "no mark with a matching token (rc $rc)"
reset; echo "console=ttyS2 uc-pxx.id=tok2" > "$T/cmdline"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "a command line token that differs from the header: no mark" || bad "marked with a wrong token (rc $rc)"
reset; echo "console=ttyS2 rdinit=/init" > "$T/cmdline"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "no token on the command line: no mark" || bad "marked without a token (rc $rc)"
reset; echo "console=ttyS2 rdinit=/init" > "$T/cmdline"; echo tok1 > "$T/etc/uc-pxx-build-id"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "a token only in the root file system: no mark" || bad "marked from a file of the root file system (rc $rc)"
grep -q 'build-id' "$HOOK" && grep -v '^#' "$HOOK" | grep -q 'build-id' && bad "the hook code reads a build-id file" || ok "the hook code has no build-id file"
reset; touch "$T/run/uc-pxx-slot-a-changed"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "the marker uc-pxx-slot-a-changed: no mark" || bad "marked with the marker present (rc $rc)"
reset; echo "uc-pxx.id=tok1 uc-pxx.nomark" > "$T/cmdline"; hook; rc=$?
{ [ $rc = 0 ] && unchanged; } && ok "uc-pxx.nomark: A left as it is" || bad "uc-pxx.nomark did not hold (rc $rc)"
reset; touch "$T/etc/uc-pxx-nomark"; hook; rc=$?
{ [ $rc = 0 ] && unchanged; } && ok "/etc/uc-pxx-nomark: A left as it is" || bad "/etc/uc-pxx-nomark did not hold (rc $rc)"
echo "== the health rule (owner Q-T7): uptime, the default runlevel, no oops; network and sshd only logged =="
reset; rm -f "$T/sshd-up"; hook; rc=$?
{ [ $rc = 0 ] && marked; } && ok "no sshd: marks (log only)" || bad "no mark without sshd (rc $rc)"
reset; rm -f "$T/net-up"; hook; rc=$?
{ [ $rc = 0 ] && marked; } && ok "no network (no IPv4 on eth0 or usb0): marks (log only)" || bad "no mark without network (rc $rc)"
reset; rm -f "$T/net-up" "$T/sshd-up"; hook; rc=$?
{ [ $rc = 0 ] && marked && grep -q "IPv4 on none, sshd no" "$T/kmsg"; } && ok "no network and no sshd: marks, and the log says so" || bad "no network, no sshd (rc $rc, $(tail -1 "$T/kmsg"))"
reset; mkdir -p "$T/run/openrc/failed"; : > "$T/run/openrc/failed/some-app"; hook; rc=$?
{ [ $rc = 0 ] && marked; } && ok "a failed unrelated service (the runlevel finished): marks" || bad "a failed service blocked the mark (rc $rc)"
reset; : > "$T/run/openrc/rc.starting"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "the default runlevel still starting (rc.starting): no mark" || bad "marked while the runlevel starts (rc $rc)"
reset; echo boot > "$T/run/openrc/softlevel"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "softlevel boot (not default): no mark" || bad "marked in the boot runlevel (rc $rc)"
reset; rm -f "$T/run/openrc/softlevel"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "no softlevel file: no mark" || bad "marked without a softlevel (rc $rc)"
reset; : > "$T/run/openrc/rc.stopping"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "OpenRC stopping (rc.stopping): no mark" || bad "marked while stopping (rc $rc)"
reset; echo reboot > "$T/run/openrc/softlevel"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "softlevel reboot: no mark" || bad "marked during a reboot (rc $rc)"
reset; echo "30.00 30.00" > "$T/uptime"; ( sleep 3; echo "100.00 100.00" > "$T/uptime" ) & hook; rc=$?; wait
echo "100.00 100.00" > "$T/uptime"
{ [ $rc = 0 ] && marked; } && ok "uptime below HEALTH_SECS: waits, then marks" || bad "uptime wait (rc $rc)"
grep -v '^#' "$HOOK" | grep -qi -e kiosk -e NET_WAIT && bad "the hook code checks the kiosk or waits for the network" || ok "the hook code has no kiosk check and no network wait"
grep -v '^#' "$HOOK" | grep -E 'sshd|inet' | grep -q -e exit -e until -e while && bad "the hook code exits or waits on the network or sshd" || ok "network and sshd only set the log line"
reset; echo 128 > "$T/tainted"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "kernel oops (taint bit 7): no mark" || bad "marked after an oops (rc $rc)"
reset; echo 129 > "$T/tainted"; rm -f "$T/net-up" "$T/sshd-up"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "kernel oops (taint 129), no network: no mark" || bad "marked after an oops (rc $rc)"
reset; echo 1 > "$T/tainted"; hook; rc=$?
{ [ $rc = 0 ] && marked; } && ok "taint without bit 7 (a proprietary-module bit): marks" || bad "taint 1 blocked the mark (rc $rc)"
reset; rm -f "$T/ubootargs" "$T/net-up"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "a RAM boot (no u-boot,bootargs), no network: no mark" || bad "a RAM boot marked (rc $rc)"
reset; ( flock -n 9 && sleep 5 ) 9> "$T/run/uc-pxx-abdata.lock" & sleep 1
hook; rc=$?; wait
{ [ $rc = 1 ] && unchanged; } && ok "lock held by another program: no mark" || bad "marked while the lock was held (rc $rc)"

echo "== the hook, both slots (MAINLINE-STEP2-DESIGN §10 L3) =="
# B started trying after step 2, A the successful fallback; boot.img stands for boot_b
reset; mksector 14,0,1 15,7,0; ubootargs _b; hook; rc=$?
{ [ $rc = 0 ] && [ "$(ab)" = " 14 0 1 0 15 0 1 0" ]; } && ok "slot B started: B marked, A unchanged" || bad "slot B not marked (rc $rc, $(ab))"
reset; mksector 14,0,1 15,7,0; ubootargs _b; mkboot tok2; hook; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 14 0 1 0 15 7 0 0" ]; } && ok "slot B started, boot_b holds another token: no mark" || bad "marked B with a wrong token (rc $rc)"
reset; rm -f "$T/ubootargs"; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "no u-boot,bootargs (a RAM boot): no mark" || bad "marked without a slot (rc $rc)"
reset; ubootargs; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "u-boot,bootargs without androidboot.slot_suffix: no mark" || bad "marked without a slot word (rc $rc)"
reset; ubootargs _a _a; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "two androidboot.slot_suffix words: no mark" || bad "marked with two slot words (rc $rc)"
reset; ubootargs _c; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "androidboot.slot_suffix=_c: no mark" || bad "marked with slot _c (rc $rc)"
reset; ubootargs _b; hook; rc=$?
{ [ $rc = 1 ] && unchanged; } && ok "U-Boot says B, but libavb would start A: uc-pxx-bootctl refuses" || bad "marked against the A/B state (rc $rc)"
reset; mksector 14,0,1 15,7,0; hook; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 14 0 1 0 15 7 0 0" ]; } && ok "U-Boot says A, but libavb would start B: no mark" || bad "marked A while B is the pick (rc $rc)"
reset; mksector 14,0,1 15,7,0; ubootargs _b; touch "$T/run/uc-pxx-slot-a-changed"; hook; rc=$?
{ [ $rc = 0 ] && [ "$(ab)" = " 14 0 1 0 15 0 1 0" ]; } && ok "slot B started: the marker of slot A does not stop the mark of B" || bad "the A marker stopped B (rc $rc)"
reset; mksector 14,0,1 15,7,0; ubootargs _b; touch "$T/run/uc-pxx-slot-b-changed"; hook; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 14 0 1 0 15 7 0 0" ]; } && ok "slot B started, the marker uc-pxx-slot-b-changed: no mark" || bad "marked B with its marker present (rc $rc)"

echo "== the hook: the reliable-write precondition (owner 2026-11-20) =="
# hookrw TEXT SECTOR-A SECTOR-B SLOT WANT: the hook with the made-up eMMC as it is now; WANT is "refused"
# (rc 1, sector unchanged, "NOT marking") or "marked" (rc 0, the booted slot {prio,0,1}, the other slot unchanged,
# the warning in the log) or "noop" (the booted slot is already successful: rc 0, sector unchanged, only the line
# "... already successful, nothing to write", no "NOT marking" and no warning; review MINOR-1). The made-up eMMC
# is restored after.
hookrw() {
	mksector "$2" "$3"; ubootargs "_$4"; before=$(ab)
	PATH="$T/bin:$PATH" sh "$T/HOOK.sh" >/dev/null 2>&1; rc=$?
	if [ "$5" = noop ]; then
		{ [ $rc = 0 ] && [ "$(ab)" = "$before" ] && grep -q "reliable write not confirmed.*already successful, nothing to write" "$T/kmsg" &&
		  ! grep -q -e "NOT marking" -e "WARNING" "$T/kmsg"; } &&
			ok "$1: already successful, nothing written, no false NOT marking or warning" || bad "$1 (rc $rc, $before -> $(ab), $(cat "$T/kmsg"))"
	elif [ "$5" = refused ]; then
		{ [ $rc = 1 ] && [ "$(ab)" = "$before" ] && grep -q "reliable write not confirmed.*NOT marking" "$T/kmsg"; } &&
			ok "$1: no mark, sector unchanged" || bad "$1 (rc $rc, $before -> $(ab), $(tail -1 "$T/kmsg"))"
	else
		if [ "$4" = a ]; then want=$(echo "$2" | cut -d, -f1); want=" $want 0 1 0 $(echo "$3" | tr , ' ') 0"
		else want=$(echo "$3" | cut -d, -f1); want=" $(echo "$2" | tr , ' ') 0 $want 0 1 0"; fi
		{ [ $rc = 0 ] && [ "$(ab)" = "$want" ] && grep -q "WARNING: eMMC reliable write not confirmed" "$T/kmsg"; } &&
			ok "$1: marked anyway (no successful fallback), the warning logged" || bad "$1 (rc $rc, $before -> $(ab), want $want)"
	fi
	mkemmc
}
for c in "fua0:queue/fua 0" "wt:write_cache write through" "rel10:EN_REL_WR off (WR_REL_PARAM 0x10)" \
	"set0f:WR_REL_SET 0x0f" "sec0:REL_WR_SEC_C 0" "nocsd:no EXT_CSD file" "hex:an EXT_CSD that is not hex" \
	"nolink:no card link" "nofua:no queue/fua" "short:EXT_CSD of 1022 hex digits"; do
	k=${c%%:*} txt=${c#*:}
	for st in "15,7,0 14,0,1 a refused A trying, B successful" "14,0,1 15,7,0 b refused B trying, A successful" \
		"15,6,0 14,7,0 a marked both trying (a libavb reset), A booted" "15,7,0 0,0,0 a marked A trying, B disabled" \
		"0,0,0 15,7,0 b marked B trying, A disabled" "15,7,0 0,0,1 a marked A trying, B successful with priority 0" \
		"15,3,0 14,0,1 a refused A trying 3, B successful 14" \
		"15,0,1 14,0,1 a noop A successful, B successful (the steady state)" "15,0,1 14,7,0 a noop A successful, B trying" \
		"14,0,1 15,0,1 b noop B successful, A successful" "0,0,0 15,0,1 b noop B successful, A disabled"; do
		# shellcheck disable=SC2086 # the words of the case
		set -- $st; sa=$1 sb=$2 sl=$3 want=$4; shift 4
		reset
		case $k in
		fua0) echo 0 > "$T/sysblock/mmcblk0/queue/fua";;
		wt) echo "write through" > "$T/sysblock/mmcblk0/queue/write_cache";;
		rel10) mkcsd 10 1f 01;;
		set0f) mkcsd 14 0f 01;;
		sec0) mkcsd 14 1f 00;;
		nocsd) rm -f "$T/debug/mmc0/mmc0:0001/ext_csd";;
		hex) echo "zz" > "$T/debug/mmc0/mmc0:0001/ext_csd";;
		nolink) rm -f "$T/sysblock/mmcblk0/device";;
		nofua) rm -f "$T/sysblock/mmcblk0/queue/fua";;
		short) printf '%01022d\n' 0 > "$T/debug/mmc0/mmc0:0001/ext_csd";;
		esac
		hookrw "$txt, $*" "$sa" "$sb" "$sl" "$want"
	done
done
# the precondition holds, also with other bits of WR_REL_PARAM set: marks, no warning
reset; mkcsd 15 1f 01; hook; rc=$?
{ [ $rc = 0 ] && marked && ! grep -q "reliable write" "$T/kmsg"; } && ok "WR_REL_PARAM 0x15: marks, no warning" || bad "WR_REL_PARAM 0x15 (rc $rc)"
mkemmc
reset; hook; rc=$?
{ [ $rc = 0 ] && marked && ! grep -q "reliable write" "$T/kmsg"; } && ok "the values of units 2 and 4: marks, no warning" || bad "units 2/4 values (rc $rc)"
# debugfs not mounted: the hook mounts it (as uc-pxx-arm-slot), then reads EXT_CSD
reset; mv "$T/debug/mmc0/mmc0:0001/ext_csd" "$T/ext_csd.away"; : > "$T/mounts"
printf '#!/bin/sh\necho "$*" >> %s/mount.log\n[ "$*" = "-t debugfs debugfs %s/debug" ] && mv %s/ext_csd.away %s/debug/mmc0/mmc0:0001/ext_csd\nexit 0\n' "$T" "$T" "$T" "$T" > "$T/bin/mount"
chmod 755 "$T/bin/mount"; rm -f "$T/mount.log"; hook; rc=$?
{ [ $rc = 0 ] && marked && [ "$(cat "$T/mount.log" 2>/dev/null)" = "-t debugfs debugfs $T/debug" ]; } && ok "debugfs not mounted: the hook mounts it, then marks" || bad "debugfs mount (rc $rc, $(cat "$T/mount.log" 2>/dev/null))"
reset; mv "$T/debug/mmc0/mmc0:0001/ext_csd" "$T/ext_csd.away"; : > "$T/mounts"
printf '#!/bin/sh\necho "$*" >> %s/mount.log\nexit 32\n' "$T" > "$T/bin/mount"; rm -f "$T/mount.log"; hook; rc=$?
{ [ $rc = 1 ] && unchanged && [ -s "$T/mount.log" ]; } && ok "debugfs cannot be mounted: no mark (B successful), sector unchanged" || bad "debugfs mount failure (rc $rc)"
rm -f "$T/bin/mount" "$T/ext_csd.away"; mkemmc
# a status that cannot be read (an invalid sector): counts as no fallback; uc-pxx-bootctl then refuses the mark itself
reset; echo 0 > "$T/sysblock/mmcblk0/queue/fua"; printf 'X' | dd of="$T/sector" bs=1 seek=1 conv=notrunc 2>/dev/null
cp "$T/sector" "$T/sector.before"; hook; rc=$?
{ [ $rc = 1 ] && cmp -s "$T/sector" "$T/sector.before"; } && ok "precondition fails and the sector is invalid: no write (uc-pxx-bootctl refuses)" || bad "invalid sector (rc $rc)"
mkemmc
# the place of the check: after the lock and the marker, right before the mark; the same reads as uc-pxx-arm-slot
ll=$(grep -n '^exec 9>/run/uc-pxx-abdata.lock' "$HOOK" | cut -d: -f1)
ml=$(grep -n '^if \[ -e "/run/uc-pxx-slot-\$SLOT-changed" \]' "$HOOK" | cut -d: -f1)
pl=$(grep -n '^relwrite_why=$' "$HOOK" | cut -d: -f1)
bl=$(grep -n '^/usr/sbin/uc-pxx-bootctl mark-successful' "$HOOK" | cut -d: -f1)
{ [ -n "$ll" ] && [ -n "$ml" ] && [ -n "$pl" ] && [ -n "$bl" ] && [ "$ll" -lt "$pl" ] && [ "$ml" -lt "$pl" ] && [ "$pl" -lt "$bl" ]; } &&
	ok "the hook checks after the lock and the marker, right before the mark" || bad "the place of the check ($ll $ml $pl $bl)"
same=0
for l in 'xcsd=$dbg/${card%%:*}/$card/ext_csd' '[ -r "$xcsd" ] || grep -qs " $dbg debugfs " /proc/mounts || mount -t debugfs debugfs "$dbg" 2>/dev/null' \
	"ec=\$(tr -d '\\n' < \"\$xcsd\" 2>/dev/null)" 'case $ec in *[!0-9a-fA-F]*) ec=;; esac' \
	"csd() { printf '%d' \"0x\$(printf '%s' \"\$ec\" | cut -c\$(( \$1 * 2 + 1 ))-\$(( \$1 * 2 + 2 )))\"; }" \
	'card=$(readlink -f "$qd/device" 2>/dev/null); card=${card##*/}' 'qd=/sys/block/mmcblk0' 'dbg=/sys/kernel/debug'; do
	if sed 's/^[[:space:]]*//' "$HOOK" | grep -qxF "$l" && sed 's/^[[:space:]]*//' "$ARM" | grep -qxF "$l"; then :; else same=1; echo "    not in both: $l"; fi
done
[ $same = 0 ] && ok "the hook reads the card, debugfs and EXT_CSD with the lines of uc-pxx-arm-slot" || bad "the hook and uc-pxx-arm-slot read EXT_CSD differently"
for v in '\$(( \$(csd 166) & 4 ))' '"\$(csd 167)" !*= 31' '"\$(csd 222)" !*= 1 ' \
	'"\$(cat "\$qd/queue/fua" 2>/dev/null)" !*= 1 ' '"\$(cat "\$qd/queue/write_cache" 2>/dev/null)" !*= "write back"' \
	'\${#ec} -[lg][te] 1024'; do
	grep -q "$v" "$HOOK" && grep -q "$v" "$ARM" && ok "the same value test in both: $v" || bad "the value test differs: $v"
done

echo "== uc-pxx-arm-slot =="
reset; mksector 15,0,1 14,0,1
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 0 ] && unchanged && [ -e "$T/run/uc-pxx-slot-a-changed" ]; } && ok "A successful becomes {15,7,0}, the marker exists" || bad "arm-slot failed (rc $rc)"
reset; mksector 15,0,1 14,3,0
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 1 ] && [ "$(od -An -tu1 -j8 -N8 "$T/sector" | tr -s ' ')" = " 15 0 1 0 14 3 0 0" ]; } && ok "B not successful: refused, sector unchanged" || bad "arm-slot with B trying (rc $rc)"
grep -q '/run/uc-pxx-slot-a-changed' "$FLASH" && ok "the flash wrapper sets the same marker" || bad "the flash wrapper has another marker"
reset; mksector 15,0,1 14,0,1; ubootargs _b
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/run/uc-pxx-slot-a-changed" ]; } && ok "the running system is slot B: refused before the lock and the marker, sector unchanged" || bad "arm-slot in slot B (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; rm -f "$T/ubootargs"
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 0 ] && unchanged; } && ok "a RAM boot (no slot) arms as before" || bad "arm-slot without a slot (rc $rc)"
reset; mksector 15,0,1 14,0,1; ubootargs
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/run/uc-pxx-slot-a-changed" ]; } && ok "u-boot,bootargs without a slot word (uc-pxx-slot exit 2): refused, sector unchanged" || bad "arm-slot with an unreadable slot (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; ubootargs _a _b
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ]; } && ok "two slot words: refused, sector unchanged" || bad "arm-slot with two slot words (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; root 179:23
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/run/uc-pxx-slot-a-changed" ]; } && ok "slot A started, but the root is system_b: refused, sector unchanged" || bad "arm-slot with the root on system_b (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; rm -f "$T/ubootargs"; root 179:23
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ]; } && ok "a RAM boot whose root is not system_a: refused" || bad "arm-slot in a RAM boot on system_b (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; : > "$T/mountinfo"
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ]; } && ok "no root line in mountinfo: refused" || bad "arm-slot without a root line (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; mv "$T/sys/block/mmcblk0p22/uevent" "$T/sys/block/mmcblk0p22/uevent.x"
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
mv "$T/sys/block/mmcblk0p22/uevent.x" "$T/sys/block/mmcblk0p22/uevent"
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ]; } && ok "no partition named system_a: refused" || bad "arm-slot without system_a (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; rm -f "$T/bin/uc-pxx-slot.x"; mv "$T/bin/uc-pxx-slot" "$T/bin/uc-pxx-slot.x"
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
mv "$T/bin/uc-pxx-slot.x" "$T/bin/uc-pxx-slot"
{ [ $rc = 0 ] && unchanged; } && ok "no uc-pxx-slot program, slot A: the guard reads the slot itself and arms (review R1-2)" || bad "arm-slot without uc-pxx-slot (rc $rc, $(ab))"
reset; mksector 15,0,1 14,0,1; ubootargs _b; mv "$T/bin/uc-pxx-slot" "$T/bin/uc-pxx-slot.x"
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
mv "$T/bin/uc-pxx-slot.x" "$T/bin/uc-pxx-slot"
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ]; } && ok "no uc-pxx-slot program, slot B: still refused" || bad "arm-slot in slot B without uc-pxx-slot (rc $rc, $(ab))"
echo "== uc-pxx-arm-slot: the reliable-write precondition (owner 2026-11-20) =="
armfail() {  # armfail TEXT: arm-slot refuses, the sector and the marker are unchanged
	PATH="$T/bin:$PATH" sh "$T/ARM.sh" > "$T/arm.out" 2>&1; rc=$?
	{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/run/uc-pxx-slot-a-changed" ]; } && ok "$1: refused before the lock and the marker, sector unchanged" || bad "$1 (rc $rc, $(ab), $(cat "$T/arm.out"))"
	mkemmc
}
reset; mksector 15,0,1 14,0,1; echo 0 > "$T/sysblock/mmcblk0/queue/fua"; armfail "queue/fua 0"
reset; mksector 15,0,1 14,0,1; echo "write through" > "$T/sysblock/mmcblk0/queue/write_cache"; armfail "write_cache write through"
reset; mksector 15,0,1 14,0,1; mkcsd 10 1f 01; armfail "EN_REL_WR off (WR_REL_PARAM 0x10)"
reset; mksector 15,0,1 14,0,1; mkcsd 14 0f 01; armfail "WR_REL_SET 0x0f"
reset; mksector 15,0,1 14,0,1; mkcsd 14 1f 00; armfail "REL_WR_SEC_C 0"
reset; mksector 15,0,1 14,0,1; rm -f "$T/debug/mmc0/mmc0:0001/ext_csd"; armfail "no EXT_CSD file"
reset; mksector 15,0,1 14,0,1; echo "zz" > "$T/debug/mmc0/mmc0:0001/ext_csd"; armfail "an EXT_CSD that is not hex"
reset; mksector 15,0,1 14,0,1; rm -f "$T/sysblock/mmcblk0/device"; armfail "no card link"
reset; mksector 15,0,1 14,0,1; rm -f "$T/sysblock/mmcblk0/queue/fua"; armfail "no queue/fua"
reset; mksector 15,0,1 14,0,1; mkcsd 15 1f 01
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?
{ [ $rc = 0 ] && unchanged; } && ok "WR_REL_PARAM 0x15 (EN_REL_WR set with other bits): arms" || bad "arm-slot with WR_REL_PARAM 0x15 (rc $rc)"
mkemmc
# the guard's slot rule equals uc-pxx-slot's (the same words give the same answer)
for w in "_a" "_b" "" "_a _a" "_a _b" "_c" "a"; do
	set -f; ubootargs $w; set +f
	g=$(sh "$T/bin/uc-pxx-slot" 2>/dev/null); gr=$?
	case $gr:$g in 0:a) want=go;; *) want=refuse;; esac
	mksector 15,0,1 14,0,1; rm -f "$T/run/"*
	PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1 && got=go || got=refuse
	[ "$got" = "$want" ] && ok "slot words '$w': the guard and uc-pxx-slot agree ($want)" || bad "slot words '$w': guard $got, uc-pxx-slot $gr:$g"
done
# the flash wrapper: the same guard, before the lock, the marker, the arm and the dd
sed -n '/^# The slot-A guard/,/^	die "the running root file system/p' "$ARM" > "$T/guard-arm"
sed -n '/^# The slot-A guard/,/^	die "the running root file system/p' "$FLASH" > "$T/guard-flash"
{ [ -s "$T/guard-arm" ] && cmp -s "$T/guard-arm" "$T/guard-flash"; } && ok "the flash wrapper has the same slot-A guard as uc-pxx-arm-slot" || bad "the slot-A guards of the two programs differ"
gl=$(grep -n '^gp=/proc/device-tree/chosen/u-boot,bootargs$' "$FLASH" | cut -d: -f1)
gl2=$(grep -n '^	die "the running root file system' "$FLASH" | cut -d: -f1)
fl=$(grep -n -m1 -e '^exec 9>' -e '^arm "' -e '^dd ' -e '^: > /run' -e '^grep -q "PARTNAME=boot_a"' "$FLASH" | cut -d: -f1)
{ [ -n "$gl" ] && [ -n "$gl2" ] && [ -n "$fl" ] && [ "$gl" -lt "$fl" ] && [ "$gl2" -lt "$fl" ]; } && ok "the flash wrapper refuses before it changes or reads anything" || bad "the flash wrapper's guard is missing or late ($gl, $gl2, $fl)"
reset; ( flock -n 9 && sleep 3 ) 9> "$T/run/uc-pxx-abdata.lock" & sleep 1
mksector 15,0,1 14,0,1
PATH="$T/bin:$PATH" sh "$T/ARM.sh" >/dev/null 2>&1; rc=$?; wait
{ [ $rc = 0 ] && unchanged; } && ok "arm-slot waits for the lock, then arms" || bad "arm-slot did not wait for the lock (rc $rc)"
echo "== uc-pxx-post-update with the real uc-pxx-arm-slot and uc-pxx-bootctl (a stub uc-pxx-update-boot) =="
# The step's own copy: its fixed paths point into $T; uc-pxx-update-boot is a stub ("flavor" exits with fl.rc,
# "write --yes" writes UBW to pu-order); the list holds the stub and the copy of uc-pxx-arm-slot.
printf '#!/bin/sh\ncase "$1" in\nflavor) echo "flavor stub"; exit "$(cat "%s/fl.rc" 2>/dev/null || echo 0)";;\nwrite) echo UBW >> "%s/pu-order"; exit 0;;\nesac\nexit 9\n' "$T" "$T" > "$T/bin/pu-update-boot"
chmod 755 "$T/bin/pu-update-boot" "$T/ARM.sh"
sha256sum "$T/ARM.sh" "$T/bin/pu-update-boot" > "$T/pu-list"
sed -e "s#^LIST=/usr/share/uc-pxx/boot-control.sha256 ARM=/usr/sbin/uc-pxx-arm-slot TOOL=/usr/sbin/uc-pxx-update-boot BOOTCTL=/usr/sbin/uc-pxx-bootctl\$#LIST=$T/pu-list ARM=$T/ARM.sh TOOL=$T/bin/pu-update-boot BOOTCTL=$T/bin/uc-pxx-bootctl#" \
    -e "s#^TOOL_SHA=.*#TOOL_SHA=$(sha256sum "$T/bin/pu-update-boot" | cut -c1-64)#" -e "s#/dev/kmsg#$T/kmsg#g" \
    "$HERE/overlay/usr/sbin/uc-pxx-post-update" > "$T/PU.sh"
{ grep -q "^LIST=$T/pu-list " "$T/PU.sh" && grep -q "^TOOL_SHA=$(sha256sum "$T/bin/pu-update-boot" | cut -c1-64)\$" "$T/PU.sh"; } && ok "the stub copy of uc-pxx-post-update" || bad "the stub copy of uc-pxx-post-update: a path did not change"
pu() {  # pu: run the step from E1 (A{15,0,1} B{14,0,1}, slot A), output in pu.out
	PATH="$T/bin:$PATH" sh "$T/PU.sh" > "$T/pu.out" 2>&1
}
pureset() { reset; mksector "${1:-15,0,1}" "${2:-14,0,1}"; rm -f "$T/pu-order"; echo 0 > "$T/fl.rc"; }
pureset; pu; rc=$?
{ [ $rc = 0 ] && [ "$(ab)" = " 15 7 0 0 14 0 1 0" ] && [ "$(cat "$T/pu-order" 2>/dev/null)" = UBW ] && [ -e "$T/run/uc-pxx-slot-a-changed" ]; } &&
	ok "the rule holds: the step arms A {15,7,0}, runs the write, the restart check passes (0)" || bad "the step with the rule holding (rc $rc, $(ab), $(cat "$T/pu.out"))"
pureset; echo 0 > "$T/sysblock/mmcblk0/queue/fua"; pu; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/pu-order" ] && [ ! -e "$T/run/uc-pxx-slot-a-changed" ] &&
  grep -q 'uc-pxx-arm-slot refused (1). Nothing written. The A/B state reads as valid. The running kernel stays. Try again later.' "$T/pu.out"; } &&
	ok "the reliable-write precondition fails (queue/fua 0): arm-slot refuses, the step says try again later (1), sector unchanged, no write" || bad "the step with fua 0 (rc $rc, $(ab), $(cat "$T/pu.out"))"
mkemmc
pureset; mkcsd 14 0f 01; pu; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/pu-order" ] && grep -q 'Try again later' "$T/pu.out"; } &&
	ok "the reliable-write precondition fails (WR_REL_SET 0x0f): the step's 1, sector unchanged" || bad "the step with WR_REL_SET 0x0f (rc $rc, $(ab))"
mkemmc
if [ -n "$SR" ]; then
	# an EXT_CSD text that the shell check of arm-slot accepts (at least 1024 hex digits) and the binary refuses
	# (exactly 1024 and one newline): the binary's own refusal reaches the step as arm-slot's 1
	pureset; python3 -I -c 'import sys; b=bytearray(512); b[166]=0x14; b[167]=0x1f; b[222]=1; open(sys.argv[1],"w").write(b.hex()+"00\n")' "$T/debug/mmc0/mmc0:0001/ext_csd"
	pu; rc=$?
	{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/pu-order" ] && grep -q 'Try again later' "$T/pu.out"; } &&
		ok "uc-pxx-bootctl's own check refuses the arm (an EXT_CSD of 1026 hex digits): the step's 1, sector unchanged" || bad "the binary's refusal through the step (rc $rc, $(ab), $(cat "$T/pu.out"))"
	mkemmc
fi
pureset; echo 1 > "$T/fl.rc"; pu; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/pu-order" ] && [ ! -e "$T/run/uc-pxx-slot-a-changed" ] && grep -q 'the kernel flavor check failed' "$T/pu.out"; } &&
	ok "the flavor check fails: 1 before the arm, sector unchanged, no marker, no write" || bad "the step with a failed flavor check (rc $rc, $(ab))"
pureset 15,7,0 14,0,1; echo 1 > "$T/fl.rc"; pu; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 7 0 0 14 0 1 0" ] && [ ! -e "$T/pu-order" ]; } &&
	ok "the flavor check fails after the pre hook armed A: 1, A stays trying {15,7,0}, B successful" || bad "the flavor check after an arm (rc $rc, $(ab))"
pureset 15,0,1 14,3,0; pu; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 3 0 0" ] && [ ! -e "$T/pu-order" ]; } &&
	ok "B not successful: the binary refuses the arm, the A/B state reads as valid: the step's 1, sector unchanged" || bad "the step with B trying (rc $rc, $(ab))"
pureset; printf 'XXXX' | dd of="$T/sector" bs=1 seek=28 conv=notrunc 2>/dev/null; pu; rc=$?
{ [ $rc = 40 ] && [ ! -e "$T/pu-order" ]; } && ok "a bad CRC: the arm refuses and status fails: 40 (held for a person), no write" || bad "the step with a bad CRC (rc $rc)"
pureset; ubootargs _b; pu; rc=$?
{ [ $rc = 1 ] && [ "$(ab)" = " 15 0 1 0 14 0 1 0" ] && [ ! -e "$T/pu-order" ]; } && ok "slot B running: arm-slot refuses (its slot-A guard), the step's 1, sector unchanged" || bad "the step on slot B (rc $rc, $(ab))"
echo "$N ok, $F failed"
[ "$F" = 0 ]
