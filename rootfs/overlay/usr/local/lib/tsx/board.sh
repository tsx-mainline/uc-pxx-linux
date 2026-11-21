# board.sh: the values and the small functions of this board. Shell scripts
# of the panel software source it:
#   . "${TSX_BOARD_CONF:-/usr/local/lib/tsx/board.sh}"
# Each board family has its own file with the same names (the uc-pxx here).
# The shared scripts never test the family. They read these names only.
# The file has plain variables and functions, and it has no side effects when
# a script sources it. A value that is in the environment wins (host tests
# use that). Python reads a value with `tsx-board get NAME`.
#
# This file holds the fixed facts of the board. The parts that a panel may
# lack (microphone, Bluetooth) are not here. tsx-hw detects them at boot into
# /run/tsx/hw.conf.
#
# Variables
#   TSX_FAMILY             family name: uc-pxx
#   TSX_PKG_PREFIX         the prefix of the package names of the family
#                          ($TSX_PKG_PREFIX-board, $TSX_PKG_PREFIX-kernel-lts).
#                          Common builds these names. Without this variable
#                          common uses tsx-$TSX_FAMILY.
#   TSX_APK_CATEGORY       the repository category after the Alpine branch
#                          (<APK_URL>/<branch>/common and .../$TSX_APK_CATEGORY)
#   TSX_HA_MODEL           the model name in Home Assistant when the board has
#                          no better one (the device tree gives the model)
#   TSX_SOUND_CARD         ALSA card name
#   TSX_DISPLAY_DRM        DRM driver names (shell patterns, separated by
#                          spaces) of the display
#   TSX_RENDER_DRM         DRM driver names of GPUs without a display. The
#                          kiosk uses their render node. The display
#                          (rockchip-drm) and the GPU (panfrost) are two DRM
#                          devices on this board.
#   TSX_DISPLAY_ENV        NAME=value words that the kiosk exports when the
#                          display driver is in TSX_DISPLAY_DRM
#   TSX_BT_CHIP            the chip file of tsx-bt, or "none" (the chip needs
#                          no help from user space)
#   TSX_BT_PROXY_DEFAULT   on | off: BT_PROXY when panel.conf leaves it empty
#   TSX_BT_ACTIVE_DEFAULT  on | off: BT_ACTIVE when panel.conf does not set it
#                          (tsx-config of tsx-linux-common 0.3.13_pre20261118 or
#                          newer; an older tsx-config keeps BT_ACTIVE off)
#   TSX_BT_MAC_SETTABLE    yes | no: BT_MAC can set the Bluetooth address
#   TSX_MAC_SOURCE         name of the source of the eth0 MAC (cfg)
#   TSX_SERIAL_CONSOLE     the serial console device name (ttyS2). The
#                          /etc/securetty of this package lists it, so root
#                          can log in there.
#   TSX_RENDER_ENV         NAME=value words for the GPU driver, exported by the
#                          kiosk when a render node exists
#   TSX_BROWSER_GL_FLAGS   extra Chromium flags for GPU rendering
#   TSX_VOLUME_CMD         a command that prints and sets the volume
#   TSX_VOLUME_FIXED_CMD   a command that sets the speaker to its fixed level
#                          while the Sendspin player owns the volume
#   TSX_RESCUE_BACKLIGHT   percent of max_brightness that the rescue system
#                          sets at start (default 50, at most 80)
#   TSX_CONFIG_RELOAD      services that tsx-config apply reloads when the
#                          sensor settings change
#   TSX_POST_UPDATE_STEP   the name of the step of tsx_board_post_update, for
#                          the text of Home Assistant
#   TSX_RESTART_BY_FILES   on | off: tsx-autoupdate also decides the restart
#                          class of an update by the files of the pending
#                          packages against the boot path of the running
#                          system (tsx-restart-class of tsx-linux-common; an
#                          older tsx-autoupdate ignores it). on here (owner
#                          2026-11-20: "Dynamic, by files")
#   TSX_BOOT_PATH_SERVICES services of the default runlevel that the boot path
#                          of tsx-restart-class also counts (the sysinit and
#                          boot runlevels count always): uc-pxx-boot-ok, the
#                          service that marks the slot
#
# Functions (print the value, print nothing when the board has none)
#   tsx_board_model        the model: UC-P10 or UC-P8
#   tsx_board_dt_model     the model of the device tree, from the compatible
#                          crestron,uc-p10 or crestron,uc-p8. It names the
#                          file panel-board.d/<model>.conf.
#   tsx_board_ha_model     the model name for Home Assistant
#   tsx_board_stock_fw     the version of the stock firmware (none here)
#   tsx_board_unit_id      the unit id for file names (the MAC without colons)
#   tsx_board_mac          the MAC that the board gives eth0 (a valid one only)
#   tsx_board_mac_early    the same, for early boot
#   tsx_board_mac_source   TSX_MAC_SOURCE
#   tsx_board_hostname_hint  the host name that the board suggests (none here)
#   tsx_board_rescue_extra extra lines for the rescue screen: the host name,
#                          the reason of the rescue and the A/B state
#   tsx_board_ledbar_map MODEL  the name of the LED map for the USB LED bar
#                          (none here)
#   tsx_board_pre_update   the board hook of tsx-autoupdate. It runs after the
#                          check found packages and BEFORE apk upgrade changes
#                          anything. When a restart follows the install (not
#                          tsx_board_no_restart) it runs uc-pxx-arm-slot,
#                          which arms slot A to "trying", so a bad update
#                          falls back to slot B. When no restart follows (a
#                          plain install) it arms nothing and runs only the
#                          slot-A check of uc-pxx-arm-slot (read only:
#                          tsx_board_slot_a_check; docs/boot-control.md "The
#                          update rule"). When it
#                          exits with a non-zero status, tsx-autoupdate does not
#                          install and keeps the packages pending.
#   tsx_board_post_update  the board hook of tsx-autoupdate after apk upgrade
#                          and before the restart. When a restart follows
#                          (not tsx_board_no_restart) it runs
#                          /usr/sbin/uc-pxx-post-update, which arms slot A and
#                          writes the kernel of uc-pxx-kernel-lts into boot_a.
#                          Status 0: a restart is safe. 1: nothing was written,
#                          try again later. Other: hold, a person must check
#                          the unit (docs/boot-control.md "Kernel updates").
#                          Else it does nothing and returns 0 (no arm, no
#                          write of boot_a, no restart follows).
#   tsx_board_no_restart   status 0 when tsx-autoupdate said that no restart
#                          follows the install: the shell variable
#                          TSX_UPDATE_RESTART is 0 and not exported (a value
#                          from the environment, or none, counts as a restart)
#   tsx_board_install_check  the read-only check of tsx-autoupdate before an
#                          install (before the fetch of the restart class by
#                          files): tsx_board_slot_a_check. A boot of slot B
#                          fetches and installs nothing
#   tsx_board_slot_a_check the slot-A guard of uc-pxx-arm-slot, read only:
#                          status 0 when U-Boot started slot A (or a RAM boot,
#                          no u-boot,bootargs) and the root file system is
#                          system_a, else 1 with a line that says why
#   tsx_board_post_update_meaning N  the meaning of the status N of that hook,
#                          for the text of Home Assistant
#   tsx_board_update_status  a line for tsx-autoupdate status when boot_a does
#                          not hold the kernel of the package (read only)
#   tsx_board_load         read the board data once, on a running system
#                          (nothing to read here)
#   tsx_board_probe DIR    point the data reader at the board data from the
#                          rescue system. Always succeeds here.
# Test hooks: TSX_CFG (the cfg partition or a file), TSX_SYSBLOCK, TSX_DEVDIR,
# TSX_DT_COMPATIBLE, TSX_RUN, TSX_BOOTCTL, TSX_UBOOT_BOOTARGS, TSX_MOUNTINFO.

TSX_FAMILY=${TSX_FAMILY:-uc-pxx}
TSX_PKG_PREFIX=${TSX_PKG_PREFIX:-uc-pxx}
TSX_APK_CATEGORY=${TSX_APK_CATEGORY:-uc-pxx}
TSX_HA_MODEL=${TSX_HA_MODEL:-UC-P10}
TSX_SOUND_CARD=${TSX_SOUND_CARD:-UCP10}
# The driver name of the display device, as in
# /sys/class/drm/card*/device/driver. The kiosk matches it exactly. With
# "rockchip" it found no display, so sway drew with pixman and Chromium ran
# without the GPU.
TSX_DISPLAY_DRM=${TSX_DISPLAY_DRM:-rockchip-drm}
TSX_RENDER_DRM=${TSX_RENDER_DRM:-panfrost}
TSX_DISPLAY_ENV=${TSX_DISPLAY_ENV-}
# The BCM4345C5 Bluetooth controller attaches as a serdev device of the kernel
# and loads its patch file itself (BCM4345C5.hcd, copied by uc-pxx-firmware).
# So tsx-bt needs no chip file.
TSX_BT_CHIP=${TSX_BT_CHIP:-none}
# tsx-config apply reloads these running services when the sensor settings change.
TSX_CONFIG_RELOAD=${TSX_CONFIG_RELOAD:-uc-pxx-als uc-pxx-presence}
# The address comes from the controller, so BT_MAC cannot apply.
TSX_BT_MAC_SETTABLE=${TSX_BT_MAC_SETTABLE:-no}
# The passive Bluetooth proxy is on by default (tested on unit 4, 2026-11-17:
# 923 adverts of 30 devices in 15 s through tsx-esphome). The active
# connections (BT_ACTIVE, GATT) are on by default too (owner 2026-11-17): the
# active central works on this controller with the discovery reset of tsx-ha
# 0.3.13_pre20261117 (tested on unit 4, 2026-11-17).
TSX_BT_PROXY_DEFAULT=${TSX_BT_PROXY_DEFAULT:-on}
TSX_BT_ACTIVE_DEFAULT=${TSX_BT_ACTIVE_DEFAULT:-on}
TSX_MAC_SOURCE=${TSX_MAC_SOURCE:-cfg}
TSX_SERIAL_CONSOLE=${TSX_SERIAL_CONSOLE:-ttyS2}
# TODO: Chromium with panfrost is not tested. Fill in the flags that it needs.
TSX_RENDER_ENV=${TSX_RENDER_ENV-}
TSX_BROWSER_GL_FLAGS=${TSX_BROWSER_GL_FLAGS-}
TSX_VOLUME_CMD=${TSX_VOLUME_CMD:-uc-pxx-audio volume}
TSX_VOLUME_FIXED_CMD=${TSX_VOLUME_FIXED_CMD-uc-pxx-audio fixed}
TSX_RESCUE_BACKLIGHT=${TSX_RESCUE_BACKLIGHT:-50}
# The restart class by files (docs/boot-control.md "The update rule").
TSX_RESTART_BY_FILES=${TSX_RESTART_BY_FILES:-on}
TSX_BOOT_PATH_SERVICES=${TSX_BOOT_PATH_SERVICES:-uc-pxx-boot-ok}

# tsx_board_load: the board keeps no key/value store. Nothing to read.
tsx_board_load() { return 0; }

# tsx_board_probe DIR: for the rescue system. The data is on partitions, so
# there is nothing to point at.
tsx_board_probe() { return 0; }

# The cfg partition (or the file that a test names). It also holds a private
# key. So the board reads only the six bytes of the MAC from it, read-only, and
# never copies the partition.
tsx_board_cfg_dev() {
	[ -n "${TSX_CFG:-}" ] && { echo "$TSX_CFG"; return 0; }
	for _tb_u in "${TSX_SYSBLOCK:-/sys/class/block}"/mmcblk*p*/uevent; do
		[ -r "$_tb_u" ] && grep -qx 'PARTNAME=cfg' "$_tb_u" || continue
		_tb_d=${_tb_u%/uevent}; echo "${TSX_DEVDIR:-/dev}/${_tb_d##*/}"; return 0
	done
	return 1
}

# The MAC of the unit is in the cfg partition, in bytes 6 to 11. It is valid
# when it is not all zero, not all ones, and a globally administered unicast
# address (bits 0 and 1 of the first byte are clear).
tsx_board_mac() {
	_tb_b=$(tsx_board_cfg_dev) || return 0
	[ -b "$_tb_b" ] || [ -f "$_tb_b" ] || [ -L "$_tb_b" ] || return 0
	_tb_m=$(dd if="$_tb_b" bs=1 skip=6 count=6 2>/dev/null | od -An -tx1 | tr -s ' \n' ':' | sed 's/^://; s/:$//')
	echo "$_tb_m" | grep -qiE '^[0-9a-f]{2}(:[0-9a-f]{2}){5}$' || return 0
	case "$_tb_m" in 00:00:00:00:00:00|ff:ff:ff:ff:ff:ff) return 0;; esac
	[ $(( 0x${_tb_m%%:*} & 3 )) = 0 ] || return 0
	echo "$_tb_m"
	return 0
}
tsx_board_mac_early() { tsx_board_mac; }
tsx_board_mac_source() { echo "$TSX_MAC_SOURCE"; }

# The model of the device tree. The compatible list has crestron,uc-p10 or
# crestron,uc-p8 (the device tree of the UC-P8 may also list the UC-P10).
# The first match in the list wins.
tsx_board_dt_model() {
	_tb_f=${TSX_DT_COMPATIBLE:-/proc/device-tree/compatible}
	[ -r "$_tb_f" ] || return 0
	for _tb_c in $(tr '\0' ' ' < "$_tb_f"); do
		case $_tb_c in
		crestron,uc-p10) echo UC-P10; return 0;;
		crestron,uc-p8) echo UC-P8; return 0;;
		esac
	done
	return 0
}
tsx_board_model() { tsx_board_dt_model; }
# The Home Assistant model is the model of the unit. tsx-mqtt uses
# TSX_HA_MODEL when this prints nothing.
tsx_board_ha_model() { tsx_board_model; }
tsx_board_stock_fw() { return 0; }
tsx_board_unit_id() {
	_tb_m=$(tsx_board_mac)
	if [ -n "$_tb_m" ]; then echo "$_tb_m" | tr -d ':' | tr 'A-F' 'a-f'; else echo unknown; fi
}
tsx_board_hostname_hint() { return 0; }
tsx_board_ledbar_map() { return 0; }
# The slot-A guard of uc-pxx-arm-slot (MAINLINE-STEP2-DESIGN §10 L5, Q-S9),
# read only, with the same rule: U-Boot started slot A (exactly one word
# androidboot.slot_suffix=_a in /proc/device-tree/chosen/u-boot,bootargs), or
# a RAM boot (no such property), and the root file system is system_a. A
# system that runs from slot B installs nothing, also with no restart.
tsx_board_slot_a_check() {
	_tb_gp=${TSX_UBOOT_BOOTARGS:-/proc/device-tree/chosen/u-boot,bootargs}
	if [ -e "$_tb_gp" ]; then
		_tb_gs=$(tr '\000\t' '  ' < "$_tb_gp" 2>/dev/null | tr -s ' ' '\n' | sed -n 's/^androidboot\.slot_suffix=//p')
		case $_tb_gs in
		_a) ;;
		_b) echo "uc-pxx board: the running system is slot B, do NOT change system_a or boot_a from here"; return 1;;
		*) echo "uc-pxx board: the booted slot cannot be read (no single androidboot.slot_suffix in $_tb_gp), do NOT change system_a or boot_a"; return 1;;
		esac
	fi
	_tb_root=$(awk '$5 == "/" { d = $3 } END { print d }' "${TSX_MOUNTINFO:-/proc/self/mountinfo}" 2>/dev/null)
	_tb_sys=
	for _tb_u in "${TSX_SYSBLOCK:-/sys/class/block}"/mmcblk*p*/uevent; do
		[ -r "$_tb_u" ] && grep -qx 'PARTNAME=system_a' "$_tb_u" || continue
		_tb_sys=$(cat "${_tb_u%/uevent}/dev" 2>/dev/null); break
	done
	if [ -z "$_tb_root" ] || [ "$_tb_root" != "$_tb_sys" ]; then
		echo "uc-pxx board: the running root file system (${_tb_root:-unknown}) is not system_a (${_tb_sys:-not found}), do NOT change system_a or boot_a from here"
		return 1
	fi
	return 0
}

# tsx_board_no_restart: status 0 when tsx-autoupdate said that no restart
# follows this install: the shell variable TSX_UPDATE_RESTART is 0 and it is
# not exported. A tsx-autoupdate with the restart decision for the hooks
# sets it before each hook call as a shell variable. A value from the
# environment (exported) does not count, and neither does no value (an older
# tsx-autoupdate): then a restart counts as following, the old rule (arm
# always). A failed `export -p` (no output) counts as a restart too.
tsx_board_no_restart() {
	[ "${TSX_UPDATE_RESTART:-1}" = 0 ] || return 1
	# An empty list (export -p failed: a hook always has PATH exported) counts
	# as a restart too.
	case $(export -p 2>/dev/null) in ''|*TSX_UPDATE_RESTART=*) return 1;; esac
	return 0
}

# The read-only check of tsx-autoupdate before an install, before it fetches
# anything (the restart class by files): the slot-A guard.
tsx_board_install_check() { tsx_board_slot_a_check; }

# The board hook of tsx-autoupdate before apk upgrade. When a restart follows
# the install (see tsx_board_no_restart), its status is the status of
# uc-pxx-arm-slot: 0 armed and verified, 1 refused, 3 A/B state unknown.
# Without a restart, slot A is not armed and no marker is made: the
# install changes only packages that need no restart, as on a plain Alpine
# system. Only the slot-A guard runs then (status 0, or 1 refused).
tsx_board_pre_update() {
	if tsx_board_no_restart; then
		tsx_board_slot_a_check || return 1
		echo "uc-pxx board: no restart after this install: this install does not arm slot A"
		return 0
	fi
	/usr/sbin/uc-pxx-arm-slot
}

# The board hook of tsx-autoupdate after apk upgrade, before the restart. All
# of its logic is in /usr/sbin/uc-pxx-post-update (package uc-pxx-boot-tools,
# reviewed with the boot control): it checks the reviewed files, arms slot A,
# runs uc-pxx-update-boot write --yes and checks the A/B state. Its status
# follows the rule of tsx-autoupdate: 0 restart, 1 try again later, any other
# status holds every install and restart until a person checks the unit
# (docs/boot-control.md "Kernel updates"). It runs whenever a restart follows
# (see tsx_board_no_restart), also when the pre hook did not arm (apk
# changed a package that needs a restart but was not pending): so slot A is
# armed before any restart. When no restart follows, it does nothing.
# tsx-autoupdate says so here only when it said so to the pre hook too, so
# slot A was not armed by this install.
tsx_board_post_update() {
	if tsx_board_no_restart; then
		echo "uc-pxx board: no restart after this install: no board step (slot A not armed by this install, boot_a not written)"
		return 0
	fi
	/usr/sbin/uc-pxx-post-update
}
# The step and the meaning of a status, for the text of Home Assistant.
TSX_POST_UPDATE_STEP=${TSX_POST_UPDATE_STEP:-writing the new kernel into boot_a}
tsx_board_post_update_meaning() {
	case ${1:-} in
	1) echo "nothing was written, the running kernel stays";;
	13|1[0-9]) echo "the A/B state is unknown or slot A could not be armed";;
	21) echo "boot_a may hold a partial or an old image";;
	2[2-8]) echo "boot_a changed and the A/B state needs a person";;
	29) echo "the flash step did not start or failed";;
	30) echo "a signal ended the flash step, boot_a may be partial";;
	40) echo "the A/B state does not allow a safe restart";;
	41) echo "a reviewed boot control file has another sha256, nothing was written";;
	*) echo "unknown status";;
	esac
}
# A line for tsx-autoupdate status when boot_a does not hold the kernel of the
# package (read only: uc-pxx-update-boot status, at most 60 s).
tsx_board_update_status() {
	[ -x /usr/sbin/uc-pxx-update-boot ] || return 0
	timeout 60 /usr/sbin/uc-pxx-update-boot status 2>/dev/null | grep -q '^uc-pxx-update-boot: boot_a does NOT hold the kernel of the package$' &&
		echo "boot_a does not hold the kernel of the package. Run tsx-autoupdate post-update, then restart."
	return 0
}
# The extra lines of the rescue screen (tsx-rescue-status calls this every
# 2 s, set -u is on): the host name, why the rescue started, and the A/B state
# from `uc-pxx-bootctl status`. The status command only reads the sector. The
# result is kept in $RUN/uc-pxx-ab-state for 60 s, so the screen does not read
# the eMMC and write to the kernel log at every redraw. Test hooks: TSX_RUN,
# TSX_BOOTCTL.
tsx_board_rescue_extra() {
	_tb_run=${TSX_RUN:-/run}
	_tb_h=$(hostname 2>/dev/null)
	[ -z "$_tb_h" ] || echo "hostname     : $_tb_h"
	# the reason, wrapped to 60 columns under its label
	_tb_r=$(cat "$_tb_run/rescue-reason" 2>/dev/null)
	if [ -n "$_tb_r" ]; then
		printf '%s\n' "$_tb_r" | fold -s -w 60 | sed -e 's/ *$//' -e '1s/^/reason       : /' -e '2,$s/^/               /'
	fi
	_tb_bc=${TSX_BOOTCTL:-/usr/sbin/uc-pxx-bootctl}
	[ -x "$_tb_bc" ] || return 0
	_tb_f=$_tb_run/uc-pxx-ab-state
	# Read the state again after 60 s. Also read it when there is no cache file:
	# the rescue has no RTC and its clock starts at 0, so the age test alone
	# would show "cannot read" for the first minute.
	_tb_now=$(date +%s); _tb_mt=$(stat -c %Y "$_tb_f" 2>/dev/null || echo 0)
	if [ ! -e "$_tb_f" ] || [ "$_tb_now" -lt "$_tb_mt" ] || [ $((_tb_now - _tb_mt)) -gt 60 ]; then
		_tb_o=$(timeout 10 "$_tb_bc" status 2>&1); _tb_rc=$?
		{ echo "rc=$_tb_rc"; printf '%s\n' "$_tb_o"; } > "$_tb_f.new" 2>/dev/null && mv "$_tb_f.new" "$_tb_f"
	fi
	_tb_rc=$(sed -n 's/^rc=//p' "$_tb_f" 2>/dev/null)
	_tb_cur=$(sed -n 's/^.*current: A{prio \([0-9]*\) tries \([0-9]*\) succ \([0-9]*\)} B{prio \([0-9]*\) tries \([0-9]*\) succ \([0-9]*\)}.*$/\1 \2 \3 \4 \5 \6/p' "$_tb_f" 2>/dev/null | head -n 1)
	if [ "$_tb_rc" = 0 ] && [ -n "$_tb_cur" ]; then
		set -- $_tb_cur
		echo "slot A       : priority $1, tries $2, successful $3"
		echo "slot B       : priority $4, tries $5, successful $6"
		_tb_nb=$(sed -n 's/^libavb-would-boot: //p' "$_tb_f" | head -n 1 | tr 'a-z-' 'A-Z?')
		[ -z "$_tb_nb" ] || echo "next boot    : slot $_tb_nb"
	else
		echo "A/B state    : cannot read (uc-pxx-bootctl status, exit ${_tb_rc:-?})"
	fi
	return 0
}
