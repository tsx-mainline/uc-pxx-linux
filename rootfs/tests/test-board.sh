#!/bin/sh
# Host test for the board file (rootfs/overlay/usr/local/lib/tsx/board.sh).
# It needs no panel and no compiler.
#   - the values of the board, and that a value from the environment wins
#   - sourcing the file prints nothing
#   - the functions, with a made-up cfg partition and device tree
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
BOARD=$HERE/overlay/usr/local/lib/tsx/board.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
N=0 F=0
ok()  { N=$((N + 1)); echo "  ok: $*"; }
bad() { F=$((F + 1)); echo "  FAIL: $*"; }
eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
# sh_run VAR=value...: run SH_CODE in a clean shell that has sourced the board file
sh_run() { env -i PATH="$PATH" "$@" sh -c ". '$BOARD'; $SH_CODE"; }

echo "== syntax =="
busybox sh -n "$BOARD" 2>/dev/null && ok "board.sh passes busybox sh -n" || bad "board.sh: busybox sh -n"

echo "== sourcing prints nothing and the values are the board values =="
out=$(env -i PATH="$PATH" sh -c ". '$BOARD'" 2>&1); eq "$out" "" "no output when sourced"
for kv in TSX_FAMILY=uc-pxx TSX_PKG_PREFIX=uc-pxx TSX_APK_CATEGORY=uc-pxx TSX_HA_MODEL=UC-P10 TSX_SOUND_CARD=UCP10 \
	TSX_DISPLAY_DRM=rockchip-drm TSX_RENDER_DRM=panfrost TSX_DISPLAY_ENV= TSX_BT_CHIP=none \
	TSX_BT_MAC_SETTABLE=no TSX_BT_PROXY_DEFAULT=on TSX_BT_ACTIVE_DEFAULT=on TSX_MAC_SOURCE=cfg TSX_SERIAL_CONSOLE=ttyS2 \
	'TSX_VOLUME_CMD=uc-pxx-audio volume' 'TSX_VOLUME_FIXED_CMD=uc-pxx-audio fixed' \
	'TSX_CONFIG_RELOAD=uc-pxx-als uc-pxx-presence' TSX_RESTART_BY_FILES=on TSX_BOOT_PATH_SERVICES=uc-pxx-boot-ok; do
	k=${kv%%=*}; v=${kv#*=}
	SH_CODE="printf '%s' \"\$$k\""; eq "$(sh_run)" "$v" "$k"
done
SH_CODE='printf "%s/%s" "$TSX_SOUND_CARD" "$TSX_BT_CHIP"'
eq "$(sh_run TSX_SOUND_CARD=OTHER TSX_BT_CHIP=/x)" "OTHER//x" "a value in the environment wins"

echo "== the board hook of tsx-autoupdate =="
SH_CODE='type tsx_board_pre_update >/dev/null 2>&1 && echo defined'
eq "$(sh_run)" "defined" "tsx_board_pre_update is defined"
# The hook: with a restart (TSX_UPDATE_RESTART not 0) exactly one call of
# uc-pxx-arm-slot; with 0 only the read-only slot-A check (docs/boot-control.md "The update rule").
hook_body=$(sed -n '/^tsx_board_pre_update() {$/,/^}$/p' "$BOARD")
eq "$hook_body" 'tsx_board_pre_update() {
	if tsx_board_no_restart; then
		tsx_board_slot_a_check || return 1
		echo "uc-pxx board: no restart after this install: this install does not arm slot A"
		return 0
	fi
	/usr/sbin/uc-pxx-arm-slot
}' "the pre hook: the slot-A check at 0, else exactly one call of uc-pxx-arm-slot"
grep -q 'TSX_PRE_UPDATE_HOOK' "$BOARD" && bad "board.sh still has the TSX_PRE_UPDATE_HOOK placeholder" || ok "no TSX_PRE_UPDATE_HOOK placeholder"
# A made-up slot A: u-boot,bootargs, mountinfo and /sys/class/block (test hooks of the slot-A check).
mkslot() {  # mkslot SUFFIX ROOTPART: the booted slot word (or "none": no property) and the root partition
	rm -rf "$T/sb" "$T/bootargs"; mkdir -p "$T/sb/mmcblk0p22" "$T/sb/mmcblk0p23"
	printf 'PARTNAME=system_a\n' > "$T/sb/mmcblk0p22/uevent"; echo 179:22 > "$T/sb/mmcblk0p22/dev"
	printf 'PARTNAME=system_b\n' > "$T/sb/mmcblk0p23/uevent"; echo 179:23 > "$T/sb/mmcblk0p23/dev"
	case $1 in none) ;; multi) printf 'x androidboot.slot_suffix=_a androidboot.slot_suffix=_a\0' > "$T/bootargs";;
	*) printf 'console=ttyS2 androidboot.slot_suffix=%s rw\0' "$1" > "$T/bootargs";; esac
	printf '22 1 %s / / rw - ext4 /dev/root rw\n' "$2" > "$T/mountinfo"
}
SLOTENV="TSX_UBOOT_BOOTARGS=$T/bootargs TSX_MOUNTINFO=$T/mountinfo TSX_SYSBLOCK=$T/sb"
# with a restart: the hook returns the exit status of uc-pxx-arm-slot and its output goes through
for ur in 1 ''; do
for rc in 0 1 3; do
	printf '#!/bin/sh\necho "armed-stub rc=%s"\nexit %s\n' "$rc" "$rc" > "$T/arm-stub"; chmod +x "$T/arm-stub"
	sed "s|/usr/sbin/uc-pxx-arm-slot|$T/arm-stub|" "$BOARD" > "$T/board-stub.sh"
	out=$(env -i PATH="$PATH" ${ur:+TSX_UPDATE_RESTART=$ur} sh -c ". '$T/board-stub.sh'; tsx_board_pre_update; echo status=\$?")
	eq "$out" "armed-stub rc=$rc
status=$rc" "restart decision '${ur:-unset}': the hook returns the exit status $rc of uc-pxx-arm-slot"
done
done
# without a restart: no arm; the slot-A check decides (0 on slot A with root system_a, else 1)
printf '#!/bin/sh\necho "armed-stub"\nexit 0\n' > "$T/arm-stub"; chmod +x "$T/arm-stub"
sed "s|/usr/sbin/uc-pxx-arm-slot|$T/arm-stub|" "$BOARD" > "$T/board-stub.sh"
for c in "_a 179:22 0" "none 179:22 0" "_b 179:22 1" "_b 179:23 1" "_a 179:23 1" "multi 179:22 1" "_x 179:22 1"; do
	set -- $c
	mkslot "$1" "$2"
	out=$(env -i PATH="$PATH" $SLOTENV sh -c ". '$T/board-stub.sh'; TSX_UPDATE_RESTART=0; tsx_board_pre_update; echo status=\$?")
	case $out in *armed-stub*) bad "restart decision 0, slot $1 root $2: the hook ran uc-pxx-arm-slot";; *) ok "restart decision 0, slot $1 root $2: no arm";; esac
	eq "${out##*status=}" "$3" "restart decision 0, slot $1 root $2: status $3"
done
mkslot _b 179:23
out=$(env -i PATH="$PATH" $SLOTENV sh -c ". '$T/board-stub.sh'; TSX_UPDATE_RESTART=0; tsx_board_pre_update")
case $out in *"running system is slot B"*) ok "slot B: the refusal says why";; *) bad "slot B refusal text: $out";; esac
mkslot _a 179:22
SH_CODE='tsx_board_slot_a_check; echo status=$?'
eq "$(sh_run TSX_UBOOT_BOOTARGS="$T/bootargs" TSX_MOUNTINFO="$T/mountinfo" TSX_SYSBLOCK="$T/sb")" "status=0" "tsx_board_slot_a_check: slot A, root system_a"
# the slot-A check of board.sh has the rule of uc-pxx-arm-slot (the same commands)
AS=$HERE/overlay/usr/sbin/uc-pxx-arm-slot
for l in "sed -n 's/^androidboot\\.slot_suffix=//p'" "awk '\$5 == \"/\" { d = \$3 } END { print d }'" "grep -qx 'PARTNAME=system_a'"; do
	grep -qF "$l" "$AS" && grep -qF "$l" "$BOARD" && ok "the slot-A check and uc-pxx-arm-slot both have: $l" || bad "the slot-A check differs from uc-pxx-arm-slot: $l"
done
unset SH_CODE

echo "== the board hook of tsx-autoupdate after apk upgrade =="
SH_CODE='type tsx_board_post_update >/dev/null 2>&1 && echo defined'
eq "$(sh_run)" "defined" "tsx_board_post_update is defined"
hook_body=$(sed -n '/^tsx_board_post_update() {$/,/^}$/p' "$BOARD")
eq "$hook_body" 'tsx_board_post_update() {
	if tsx_board_no_restart; then
		echo "uc-pxx board: no restart after this install: no board step (slot A not armed by this install, boot_a not written)"
		return 0
	fi
	/usr/sbin/uc-pxx-post-update
}' "the post hook: nothing at 0, else exactly one call of uc-pxx-post-update"
# The writing programs of the boot control: only the one line of each hook.
grep -v -e '^[[:space:]]*#' -e '^	/usr/sbin/uc-pxx-arm-slot$' "$BOARD" | grep -Eq 'uc-pxx-(arm-slot|flash-boot)|uc-pxx-update-boot write|bootctl (arm-trying|mark-successful)' && bad "board.sh calls a writing program of the boot control outside the two hooks" || ok "board.sh calls no writing program of the boot control outside the two hooks"
eq "$(grep -c '^	/usr/sbin/uc-pxx-arm-slot$' "$BOARD")/$(grep -c '^	/usr/sbin/uc-pxx-post-update$' "$BOARD")" "1/1" "one call of each hook program"
for ur in 1 ''; do
for rc in 0 1 21 41; do
	printf '#!/bin/sh\necho "post-update-stub rc=%s"\nexit %s\n' "$rc" "$rc" > "$T/pu-stub"; chmod +x "$T/pu-stub"
	sed "s|/usr/sbin/uc-pxx-post-update\$|$T/pu-stub|" "$BOARD" > "$T/board-pu.sh"
	out=$(env -i PATH="$PATH" ${ur:+TSX_UPDATE_RESTART=$ur} sh -c ". '$T/board-pu.sh'; tsx_board_post_update; echo status=\$?")
	eq "$out" "post-update-stub rc=$rc
status=$rc" "restart decision '${ur:-unset}': the hook returns the exit status $rc of uc-pxx-post-update"
done
done
printf '#!/bin/sh\necho "post-update-stub"\nexit 41\n' > "$T/pu-stub"; chmod +x "$T/pu-stub"
out=$(env -i PATH="$PATH" sh -c ". '$T/board-pu.sh'; TSX_UPDATE_RESTART=0; tsx_board_post_update; echo status=\$?")
eq "$out" "uc-pxx board: no restart after this install: no board step (slot A not armed by this install, boot_a not written)
status=0" "restart decision 0: the post hook runs nothing and returns 0"
# an exported 0 (from the environment, or an export in the shell) is not the decision: the full step
out=$(env -i PATH="$PATH" TSX_UPDATE_RESTART=0 sh -c ". '$T/board-pu.sh'; tsx_board_post_update; echo status=\$?")
eq "$out" "post-update-stub
status=41" "an exported TSX_UPDATE_RESTART=0 from the environment: the post hook runs uc-pxx-post-update"
out=$(env -i PATH="$PATH" sh -c ". '$T/board-pu.sh'; export TSX_UPDATE_RESTART=0; tsx_board_post_update; echo status=\$?")
eq "$out" "post-update-stub
status=41" "an exported TSX_UPDATE_RESTART=0: the post hook runs uc-pxx-post-update"
echo "== tsx_board_no_restart: only a shell variable 0 that is not exported =="
for c in "unset:1" "sh0:0" "sh1:1" "shx:1" "env0:1" "env1:1" "exp0:1" "envunset0:0"; do
	case ${c%%:*} in
	unset) code=':' envv=;;
	sh0) code='TSX_UPDATE_RESTART=0' envv=;;
	sh1) code='TSX_UPDATE_RESTART=1' envv=;;
	shx) code='TSX_UPDATE_RESTART=no' envv=;;
	env0) code=':' envv=TSX_UPDATE_RESTART=0;;
	env1) code=':' envv=TSX_UPDATE_RESTART=1;;
	exp0) code='export TSX_UPDATE_RESTART=0' envv=;;
	envunset0) code='unset TSX_UPDATE_RESTART; TSX_UPDATE_RESTART=0' envv=TSX_UPDATE_RESTART=0;;
	esac
	for shl in sh "busybox sh"; do
		got=$(env -i PATH="$PATH" $envv $shl -c ". '$BOARD'; $code; tsx_board_no_restart; echo \$?")
		eq "$got" "${c#*:}" "tsx_board_no_restart ($shl): ${c%%:*}"
	done
done
# an empty export -p (a failure; a hook always has PATH exported) counts as a restart (the pattern '')
grep -qF "case \$(export -p 2>/dev/null) in ''|*TSX_UPDATE_RESTART=*) return 1;; esac" "$BOARD" && ok "tsx_board_no_restart: an empty export -p counts as a restart" || bad "tsx_board_no_restart: no fail-closed pattern for an empty export -p"
SH_CODE='printf "%s" "$TSX_POST_UPDATE_STEP"'; eq "$(sh_run)" "writing the new kernel into boot_a" "TSX_POST_UPDATE_STEP"
SH_CODE='for n in 1 13 21 24 30 40 41 77; do tsx_board_post_update_meaning $n; done | wc -l'; eq "$(sh_run | tr -d ' ')" 8 "tsx_board_post_update_meaning gives one line for each status"
SH_CODE='tsx_board_post_update_meaning 21'; eq "$(sh_run)" "boot_a may hold a partial or an old image" "the meaning of 21"
# tsx_board_update_status: one line only when uc-pxx-update-boot status says boot_a does NOT hold the kernel
for say in "holds" "does NOT hold"; do
	printf '#!/bin/sh\n[ "$1" = status ] || exit 9\necho "uc-pxx-update-boot: boot_a (mmcblk0p13): token x"\necho "uc-pxx-update-boot: boot_a %s the kernel of the package"\n' "$say" > "$T/ub-stub"; chmod +x "$T/ub-stub"
	sed "s|/usr/sbin/uc-pxx-update-boot|$T/ub-stub|g" "$BOARD" > "$T/board-us.sh"
	out=$(env -i PATH="$PATH" sh -c ". '$T/board-us.sh'; tsx_board_update_status; echo status=\$?")
	if [ "$say" = holds ]; then eq "$out" "status=0" "update status: boot_a holds the kernel: no line"
	else eq "$out" "boot_a does not hold the kernel of the package. Run tsx-autoupdate post-update, then restart.
status=0" "update status: boot_a does not hold the kernel: one line"; fi
done
unset SH_CODE

echo "== the MAC address from the cfg partition (bytes 6 to 11) =="
# cfg: 1 MiB of zeros, with the MAC at byte 6
mkcfg() {
	dd if=/dev/zero of="$1" bs=1k count=1024 status=none
	[ -n "${2:-}" ] && printf "$2" | dd of="$1" bs=1 seek=6 conv=notrunc status=none
	return 0
}
mkcfg "$T/cfg" '\000\020\177\001\002\003'
mkcfg "$T/cfg-zero"
mkcfg "$T/cfg-mc" '\001\020\177\001\002\003'
mkcfg "$T/cfg-local" '\002\020\177\001\002\003'
SH_CODE='echo "mac=$(tsx_board_mac) unit=$(tsx_board_unit_id) src=$(tsx_board_mac_source)"'
eq "$(sh_run TSX_CFG="$T/cfg")" "mac=00:10:7f:01:02:03 unit=00107f010203 src=cfg" "MAC, unit id and source"
eq "$(sh_run TSX_CFG="$T/cfg-zero")" "mac= unit=unknown src=cfg" "an empty cfg: unit id unknown"
eq "$(sh_run TSX_CFG="$T/cfg-mc")" "mac= unit=unknown src=cfg" "a multicast MAC is not used"
eq "$(sh_run TSX_CFG="$T/cfg-local")" "mac= unit=unknown src=cfg" "a locally administered MAC is not used"
eq "$(sh_run TSX_CFG="$T/none")" "mac= unit=unknown src=cfg" "no cfg partition: nothing"
SH_CODE='tsx_board_mac_early'
eq "$(sh_run TSX_CFG="$T/cfg")" "00:10:7f:01:02:03" "tsx_board_mac_early reads the same bytes"
# the function reads six bytes and no more
grep -q 'count=6' "$BOARD" && ok "the read is limited to count=6" || bad "the read is not limited to six bytes"
grep -Eq 'of=|cp |cat .*cfg' "$BOARD" && bad "board.sh may copy the cfg partition" || ok "board.sh never copies the cfg partition"
# the partition is found by its name
mkdir -p "$T/sys/mmcblk0p3" "$T/dev"
echo 'PARTNAME=cfg' > "$T/sys/mmcblk0p3/uevent"
cp "$T/cfg" "$T/dev/mmcblk0p3"
SH_CODE='tsx_board_mac'
eq "$(sh_run TSX_SYSBLOCK="$T/sys" TSX_DEVDIR="$T/dev")" "00:10:7f:01:02:03" "the cfg partition is found by PARTNAME"

echo "== the model from the device tree compatible =="
printf 'crestron,uc-p10\0rockchip,rk3399\0' > "$T/dt10"
printf 'crestron,uc-p8\0crestron,uc-p10\0rockchip,rk3399\0' > "$T/dt8"
printf 'vendor,other\0' > "$T/dtx"
SH_CODE='echo "model=$(tsx_board_model) dt=$(tsx_board_dt_model) ha=$(tsx_board_ha_model)"'
eq "$(sh_run TSX_DT_COMPATIBLE="$T/dt10")" "model=UC-P10 dt=UC-P10 ha=UC-P10" "crestron,uc-p10"
eq "$(sh_run TSX_DT_COMPATIBLE="$T/dt8")" "model=UC-P8 dt=UC-P8 ha=UC-P8" "crestron,uc-p8 comes first in the list"
eq "$(sh_run TSX_DT_COMPATIBLE="$T/dtx")" "model= dt= ha=" "an unknown compatible gives no model"
eq "$(sh_run TSX_DT_COMPATIBLE="$T/none")" "model= dt= ha=" "no device tree: no model"

echo "== the files that name the board =="
grep -qx 'ttyS2' "$HERE/overlay/etc/securetty" && ok "securetty lists ttyS2" || bad "securetty lacks ttyS2"
grep -q 'ttyS2' "$HERE/overlay/etc/inittab" && ok "inittab has a getty on ttyS2" || bad "inittab lacks ttyS2"
# F7: the initramfs mounts the root (by GPT name), uc-pxx-lvm mounts /data (by device): no LABEL= line
grep -v '^#' "$HERE/overlay/etc/fstab" | awk '$2 == "/"' | grep -q . && bad "fstab: a root line" || ok "fstab: no root line (the initramfs mounts the root)"
grep -v '^#' "$HERE/overlay/etc/fstab" | awk '$2 == "/data"' | grep -q . && bad "fstab: a /data line" || ok "fstab: no /data line (uc-pxx-lvm mounts it)"
grep -q '^tmpfs[[:space:]]*/tmp[[:space:]]' "$HERE/overlay/etc/fstab" && ok "fstab: /tmp" || bad "fstab: no /tmp"
CONF=$HERE/overlay/etc/tsx/buttons-board.conf
pairs=$(awk '$1 == "button" { print $2 "=" $3 }' "$CONF" | tr '\n' ' ')
eq "$pairs" "teams=148 headset=149 speaker=202 volume_down=114 volume_up=115 mic=113 " "buttons-board.conf: the six keys in physical order"
# the LEDs belong to the package uc-pxx-leds: tsx-buttons has none on this board
grep -Eq '^[[:space:]]*(LED_[A-Z_0-9]*=|button .* led=)' "$CONF" && bad "buttons-board.conf: a LED setting or led=N is set" || ok "buttons-board.conf: no LED_* setting and no led=N (leds no)"
grep -q 'verified with evtest on the UC-P10' "$CONF" && ok "buttons-board.conf: marked as verified" || bad "buttons-board.conf: no verify mark"
grep -q '^SLIDE_STEP=0' "$CONF" && ok "buttons-board.conf: no slide" || bad "buttons-board.conf: SLIDE_STEP"
echo "$N passed, $F failed"
[ "$F" = 0 ]
