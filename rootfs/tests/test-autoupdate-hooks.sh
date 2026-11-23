#!/bin/sh
# Host test of the two board hooks with the real tsx-autoupdate. It needs no
# panel. tsx-autoupdate comes from TSX_COMMON (a checkout; the default is
# ../tsx-linux-common next to the repository). Without it, or with a
# tsx-autoupdate that has no tsx_board_post_update, the test prints SKIPPED.
#   - a copy of board.sh and of uc-pxx-post-update whose programs are stubs:
#     uc-pxx-arm-slot, uc-pxx-update-boot and uc-pxx-bootctl, and a made-up
#     list of the reviewed files
#   - a fake apk, and stubs for reboot, rc-service, curl and hostname
#   - the order of the calls: arm, apk upgrade, the flavor check, arm, write
#     of boot_a, A/B check, restart. No restart after a failed write or a
#     failed flavor check. A new try, a hold and the command tsx-autoupdate
#     post-update.
#   - the restart decision (docs/boot-control.md "The update rule"): an
#     update with no package that needs a restart arms nothing, runs no
#     board step and does not restart; on slot B it installs nothing. The
#     safety net: apk changes a package that needs a restart although the
#     check did not list it, so the board step arms slot A before the restart.
#   - a made-up slot A for the slot-A check of board.sh (u-boot,bootargs,
#     mountinfo, /sys/class/block)
# The test never runs as root: a reboot stub that a shell ignores (a busybox
# that prefers its own applets) must not restart the host.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
REPO=$(cd "$HERE/.." && pwd)
COMMON=${TSX_COMMON:-$REPO/../tsx-linux-common}
BIN=$COMMON/autoupdate/usr/local/sbin/tsx-autoupdate
BOARD=$HERE/overlay/usr/local/lib/tsx/board.sh
PU=$HERE/overlay/usr/sbin/uc-pxx-post-update
if [ ! -f "$BIN" ] || ! grep -q tsx_board_post_update "$BIN"; then
	echo "SKIPPED: no tsx-autoupdate with tsx_board_post_update in $COMMON (set TSX_COMMON)"
	exit 0
fi
if [ "$(id -u)" = 0 ]; then
	echo "SKIPPED: this test does not run as root"
	exit 0
fi
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
N=0 F=0
ok()  { N=$((N + 1)); echo "  ok: $*"; }
bad() { F=$((F + 1)); echo "  FAIL: $*"; }
eq() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }

mkdir -p "$T/bin"
# Every stub writes one line to $T/order, in the order of the calls.
stub() {  # stub NAME LINE EXIT_CODE_FILE [LIST]: LIST is the file of the call lines (default order)
	printf '#!/bin/sh\necho "%s" >> "%s/%s"\necho "%s-stub $*"\nrc=$(cat "%s" 2>/dev/null)\nexit "${rc:-0}"\n' "$2" "$T" "${4:-order}" "$1" "$3" > "$T/bin/$1"
	chmod +x "$T/bin/$1"
}
stub arm-slot ARM "$T/arm.rc"
# arm.seq (if there): the exit status of each arm in turn, one per line (the pre hook's arm, then the step's)
printf '#!/bin/sh\necho ARM >> "%s/order"\necho "arm-slot-stub $*"\nif [ -s "%s/arm.seq" ]; then rc=$(head -n 1 "%s/arm.seq"); sed -i 1d "%s/arm.seq"; else rc=$(cat "%s/arm.rc" 2>/dev/null); fi\nexit "${rc:-0}"\n' "$T" "$T" "$T" "$T" "$T" > "$T/bin/arm-slot"
chmod +x "$T/bin/arm-slot"
# uc-pxx-update-boot: "flavor" writes FL (exit status from fl.rc), every other call UB (ub.rc)
printf '#!/bin/sh\nif [ "$1" = flavor ]; then echo FL >> "%s/order"; echo "update-boot-stub $*"; exit "$(cat "%s/fl.rc" 2>/dev/null || echo 0)"; fi\necho UB >> "%s/order"\necho "update-boot-stub $*"\nrc=$(cat "%s/ub.rc" 2>/dev/null)\nexit "${rc:-0}"\n' "$T" "$T" "$T" "$T" > "$T/bin/update-boot"
chmod +x "$T/bin/update-boot"
stub reboot REBOOT /dev/null
for c in rc-service curl hostname; do stub "$c" "$c" /dev/null other; done
printf '#!/bin/sh\necho BC >> "%s/order"\n[ "$1" = status ] || exit 9\ncat "%s/ab.txt"\nrc=$(cat "%s/bc.rc" 2>/dev/null)\nexit "${rc:-0}"\n' "$T" "$T" "$T" > "$T/bin/bootctl"
chmod +x "$T/bin/bootctl"
cat > "$T/bin/apk" <<EOF
#!/bin/sh
case "\$1 \${2:-}" in
"update ") exit 0;;
"upgrade --simulate") cat "$T/sim.txt"; exit 0;;
"upgrade ") echo APK >> "$T/order"; : > "$T/sim.txt"
	# what the upgrade installs: info.next (if any) becomes the installed list
	[ -f "$T/info.next" ] && mv "$T/info.next" "$T/info.txt"
	exit "\$(cat "$T/apk.rc" 2>/dev/null || echo 0)";;
"info -v") cat "$T/info.txt" 2>/dev/null; exit 0;;
"fetch --no-logfile") echo FETCH >> "$T/order"; echo "\$*" > "$T/fetch.args"
	rc=\$(cat "$T/fetch.rc" 2>/dev/null || echo 0); [ "\$rc" = 0 ] || exit "\$rc"
	# like apk-tools 3: one NAME-VERSION.apk per name (the version of the index =
	# the pending one of sim.txt; fetch.wrongver: another version). NAME=VERSION
	# (an older tsx-autoupdate) gives the same file.
	shift; o=
	while [ \$# -gt 0 ]; do case \$1 in -o) o=\$2; shift 2;; --timeout) shift 2;; --*) shift;; *) break;; esac; done
	for a in "\$@"; do
		n=\${a%%=*}
		v=\$(sed -n "s/.* Upgrading \$n (.* -> \(.*\))\$/\\1/p" "$T/sim.txt" | head -n 1)
		[ -f "$T/fetch.wrongver" ] && v=\${v}9
		: > "\$o/\$n-\$v.apk"
	done
	exit 0;;
esac
exit 0
EOF
chmod +x "$T/bin/apk"

# The classifier of the restart class by files (board.sh: TSX_RESTART_BY_FILES=on): a stub that
# prints the decision of $T/rclass.out (tsx-linux-common tests the real one).
# Its exit status is the decision: 10 = 0, else 1. "owned" (the installed files, no fetch) comes first.
cat > "$T/bin/rclass" <<EOF
#!/bin/sh
echo RC >> "$T/order"
case "\$*" in
*" owned "*) echo "\$*" > "$T/rclass.owned.args"; [ "\$(cat "$T/rclass.owned" 2>/dev/null)" = 1 ] && exit 1; exit 10;;
esac
echo "\$*" > "$T/rclass.args"
[ "\$(cat "$T/rclass.out" 2>/dev/null || echo 0)" = 1 ] && { echo "decision 1"; exit 1; }
echo "decision 0"; exit 10
EOF
chmod +x "$T/bin/rclass"

# The shell for tsx-autoupdate: one that runs the reboot stub of PATH.
SH=
for s in "busybox sh" sh; do
	got=$(PATH="$T/bin:$PATH" $s -c 'command -v reboot' 2>/dev/null)
	[ "$got" = "$T/bin/reboot" ] && { SH=$s; break; }
done
if [ -z "$SH" ]; then
	echo "SKIPPED: no shell here runs the reboot stub of PATH"
	exit 0
fi
echo "shell for tsx-autoupdate: $SH"

sha256sum "$T/bin/update-boot" "$T/bin/arm-slot" > "$T/list"
sed -e "s|^LIST=/usr/share/uc-pxx/boot-control.sha256 ARM=/usr/sbin/uc-pxx-arm-slot TOOL=/usr/sbin/uc-pxx-update-boot BOOTCTL=/usr/sbin/uc-pxx-bootctl\$|LIST=$T/list ARM=$T/bin/arm-slot TOOL=$T/bin/update-boot BOOTCTL=$T/bin/bootctl|" \
	-e "s|^TOOL_SHA=.*|TOOL_SHA=$(sha256sum "$T/bin/update-boot" | cut -c1-64)|" "$PU" > "$T/bin/post-update"
chmod +x "$T/bin/post-update"
sed -e "s|/usr/sbin/uc-pxx-arm-slot\$|$T/bin/arm-slot|" -e "s|/usr/sbin/uc-pxx-post-update\$|$T/bin/post-update|" "$BOARD" > "$T/board.sh"
[ "$(grep -c "$T/bin/" "$T/board.sh")" = 2 ] && grep -q "^LIST=$T/list" "$T/bin/post-update" && ok "the stub copies of board.sh and uc-pxx-post-update" || bad "the stub copies: a path did not change"
printf 'MODE=manual\nAUTO_RESTART=on\n' > "$T/autoupdate.conf"
# a made-up slot A (or B) for the slot-A check of board.sh
mkdir -p "$T/sb/mmcblk0p22" "$T/sb/mmcblk0p23"
printf 'PARTNAME=system_a\n' > "$T/sb/mmcblk0p22/uevent"; echo 179:22 > "$T/sb/mmcblk0p22/dev"
printf 'PARTNAME=system_b\n' > "$T/sb/mmcblk0p23/uevent"; echo 179:23 > "$T/sb/mmcblk0p23/dev"
slot() {  # slot a|b: U-Boot started that slot, its root file system is the root
	printf 'console=ttyS2 androidboot.slot_suffix=_%s\0' "$1" > "$T/bootargs"
	case $1 in a) d=179:22;; *) d=179:23;; esac
	printf '22 1 %s / / rw - ext4 /dev/root rw\n' "$d" > "$T/mountinfo"
}
INFO='uc-pxx-board-0.1.0-r1
tsx-base-0.3.12-r0
uc-pxx-kernel-lts-6.18.54_git20261025-r1
libfontenc-1.1.8-r0'
INFO_FONT='uc-pxx-board-0.1.0-r1
tsx-base-0.3.12-r0
uc-pxx-kernel-lts-6.18.54_git20261025-r1
libfontenc-1.1.10-r0'
INFO_KERNEL='uc-pxx-board-0.1.0-r1
tsx-base-0.3.12-r0
uc-pxx-kernel-lts-6.18.54_git20261025-r2
libfontenc-1.1.10-r0'
TRYING='uc-pxx-bootctl: current: A{prio 15 tries 7 succ 0} B{prio 14 tries 0 succ 1} crc 0
libavb-would-boot: a'
GOOD='uc-pxx-bootctl: current: A{prio 15 tries 0 succ 1} B{prio 14 tries 0 succ 1} crc 0
libavb-would-boot: a'

run() {
	PATH="$T/bin:$PATH" TSX_BOARD_CONF="$T/board.sh" TSX_AUTOUPDATE_CONF="$T/autoupdate.conf" \
	TSX_AUTOUPDATE_OVERRIDE="$T/none" TSX_BOOT_ID_FILE="$T/bootid" TSX_RUN_DIR="$T/run" TSX_STATE_DIR="$T/state" \
	TSX_LOG="$T/log" TSX_IDLED_STATE="$T/idled" TSX_KIOSK_CONF="$T/none" TSX_BUILD_ID_FILE="$T/none" \
	TSX_INITD="$T/none" TSX_BACKLIGHT_CLASS="$T/none" TSX_RUNLEVELS="$T/none" \
	TSX_UBOOT_BOOTARGS="$T/bootargs" TSX_MOUNTINFO="$T/mountinfo" TSX_SYSBLOCK="$T/sb" \
	TSX_RESTART_CLASS="$T/bin/rclass" $SH "$BIN" "$@"
}
field() { sed -n "s/^$1 //p" "$T/state/fields"; }
order() { tr '\n' ' ' < "$T/order" 2>/dev/null | sed 's/ $//'; }
# start TOOL_RC: a fresh state with the kernel package pending
start() {
	rm -rf "$T/state" "$T/run" "$T/order" "$T/log"
	echo "boot-$$-$1" > "$T/bootid"
	printf '(1/1) Upgrading uc-pxx-kernel-lts (6.18.54_git20261025-r0 -> 6.18.54_git20261025-r1)\n' > "$T/sim.txt"
	echo 0 > "$T/arm.rc"; echo 0 > "$T/apk.rc"; echo "$1" > "$T/ub.rc"; echo 0 > "$T/bc.rc"; echo 0 > "$T/fl.rc"
	printf '%s\n' "$TRYING" > "$T/ab.txt"
	printf '%s\n' "$INFO" > "$T/info.txt"; rm -f "$T/arm.seq" "$T/info.next" "$T/rclass.out" "$T/rclass.args" "$T/rclass.owned" "$T/rclass.owned.args" "$T/fetch.rc" "$T/fetch.args" "$T/fetch.wrongver"
	slot a
}
# start_font: a fresh state with only libfontenc pending (no restart needed)
start_font() {
	start 0
	printf '(1/1) Upgrading libfontenc (1.1.8-r0 -> 1.1.10-r0)\n' > "$T/sim.txt"
	printf '%s\n' "$INFO_FONT" > "$T/info.next"
}

echo "== a kernel update: arm, apk upgrade, arm, write boot_a, check, restart =="
start 0
run now >/dev/null
eq "$(order)" "ARM APK FL ARM UB BC REBOOT" "the order of the calls"
eq "$(field post_update)/$(field last_result)" "/ok" "nothing open, last_result ok"
grep -q 'update-boot-stub write --yes' "$T/log" && ok "the output of uc-pxx-update-boot is in the log" || bad "no output of uc-pxx-update-boot in the log"

echo "== the tool exits 1: no restart, Install tries again =="
start 1
run now >/dev/null
eq "$(order)" "ARM APK FL ARM UB" "no A/B check and no restart after status 1"
eq "$(field post_update)/$(field last_result)" "retry 1/post-update hook rc=1" "retry state"
: > "$T/order"; echo 11 > "$T/ub.rc"
run now >/dev/null
eq "$(order)" "FL ARM UB" "a new try runs only uc-pxx-post-update: arm, then the tool (11)"
eq "$(field post_update)" "retry 1" "11 is a retry too"
: > "$T/order"; echo 0 > "$T/ub.rc"
run now >/dev/null
eq "$(order)" "FL ARM UB BC REBOOT" "the new try works: arm, write, check, restart"
eq "$(field post_update)" "" "nothing open after the new try"

echo "== the tool exits 21 (boot_a may be partial): held =="
start 21
run now >/dev/null
eq "$(order)" "ARM APK FL ARM UB" "no restart after 21"
eq "$(field post_update)" "hold 21" "held"
: > "$T/order"; echo 0 > "$T/ub.rc"
printf '(1/1) Upgrading uc-pxx-board (0.1.0-r1 -> 0.1.0-r2)\n' > "$T/sim.txt"
run now >/dev/null
eq "$(order)" "" "Install while held: no arm, no apk upgrade, no write, no restart"
out=$(run post-update); rc=$?
eq "$rc/$(order)" "0/FL ARM UB BC" "post-update by hand: arm, the tool and the check, no restart"
case $out in *"update-boot-stub write --yes"*) ok "post-update shows the output of the tool";; *) bad "post-update output: $out";; esac
eq "$(field post_update)/$(field restart_required)" "/1" "the hold ended, restart required"
: > "$T/order"; : > "$T/sim.txt"
run now >/dev/null
eq "$(order)" "REBOOT" "Install restarts after the step"

echo "== the other statuses of the tool hold =="
for rc in 13 23 24 29 30; do
	start "$rc"
	run now >/dev/null
	eq "$(order)/$(field post_update)" "ARM APK FL ARM UB/hold $rc" "tool $rc: no restart, held"
done

echo "== hold 24 (boot_a new, slot A not re-armed): post-update re-arms and the restart keeps the fallback =="
start 24
printf '%s\n' "$GOOD" > "$T/ab.txt"
run now >/dev/null
eq "$(field post_update)" "hold 24" "held with 24"
# the stub arm-slot does not change ab.txt, so set the state that a real arm leaves
: > "$T/order"; echo 0 > "$T/ub.rc"; printf '%s\n' "$TRYING" > "$T/ab.txt"
out=$(run post-update); rc=$?
eq "$rc/$(order)/$(field post_update)" "0/FL ARM UB BC/" "post-update: arm first, the tool is a no-op, the check passes"

echo "== C14b: hold 13, then post-update with an arm that refuses =="
start 13
run now >/dev/null
eq "$(field post_update)" "hold 13" "held with 13"
# the arm refuses and the A/B state reads as valid: the step exits 1, the hold stays
: > "$T/order"; echo 1 > "$T/arm.rc"
run post-update >/dev/null 2>&1
eq "$(order)/$(field post_update)/$(cat "$T/run/restart-block" 2>/dev/null)" "FL ARM BC/hold 13/hold 13" "arm 1, valid A/B state: the hold 13 and the block stay"
# the arm refuses and uc-pxx-bootctl status fails too (an invalid sector): 40, still held
: > "$T/order"; echo 1 > "$T/bc.rc"
run post-update >/dev/null 2>&1
eq "$(order)/$(field post_update)/$(cat "$T/run/restart-block" 2>/dev/null)" "FL ARM BC/hold 40/hold 40" "arm 1, unreadable A/B state: hold 40, the block stays"
echo 0 > "$T/arm.rc"; echo 0 > "$T/bc.rc"; echo 0 > "$T/ub.rc"; : > "$T/order"
run post-update >/dev/null 2>&1
eq "$(order)/$(field post_update)" "FL ARM UB BC/" "a good post-update ends the hold"
[ -e "$T/run/restart-block" ] && bad "the block stays after the hold ended" || ok "the block is gone after the hold ended"

echo "== the flavor check fails (KERNEL_FLAVOR not lts, stable or empty): no arm, no write, no restart =="
start 0
echo 1 > "$T/fl.rc"
run now >/dev/null
eq "$(order)/$(field post_update)/$(field last_result)" "ARM APK FL/retry 1/post-update hook rc=1" "after the upgrade: the flavor check only, retry 1"
: > "$T/order"
out=$(run post-update); rc=$?
eq "$rc/$(order)/$(field post_update)" "1/FL/retry 1" "post-update by hand: 1, no arm, no write"
echo 0 > "$T/fl.rc"; : > "$T/order"
run now >/dev/null
eq "$(order)/$(field post_update)" "FL ARM UB BC REBOOT/" "the setting fixed: the next Install runs the step and restarts"

echo "== the A/B state does not allow a restart: held (40) =="
start 0
printf '%s\n' "$GOOD" > "$T/ab.txt"
run now >/dev/null
eq "$(order)/$(field post_update)" "ARM APK FL ARM UB BC/hold 40" "slot A successful after the write: no restart"

echo "== a changed reviewed file: held (41), nothing armed or written after the upgrade =="
start 0
cp "$T/list" "$T/list.good"; sed -i 's/^./x/' "$T/list"   # never a valid hex digit (a 0 could be the digit already)
run now >/dev/null
eq "$(order)/$(field post_update)" "ARM APK/hold 41" "41: the post step armed nothing and wrote nothing"
cp "$T/list.good" "$T/list"

echo "== uc-pxx-arm-slot refuses before the upgrade: nothing else runs =="
start 0
echo 1 > "$T/arm.rc"
run now >/dev/null
eq "$(order)/$(field post_update)/$(field last_result)" "ARM//pre-update hook rc=1" "no apk upgrade, no write"

echo "== one run at a time: a held lock skips Install =="
start 0
mkdir -p "$T/run"
( flock -x 9; sleep 3 ) 9>"$T/run/autoupdate.lock" &
LP=$!; sleep 0.5
run now >/dev/null
eq "$(order)" "" "Install while another run holds the lock: nothing runs"
grep -q 'another tsx-autoupdate run is active' "$T/log" && ok "the skip is in the log" || bad "no log line for the skip"
wait "$LP"
run now >/dev/null
eq "$(order)" "ARM APK FL ARM UB BC REBOOT" "after the lock is free: the install runs"

# The parts below need a tsx-autoupdate that gives the hooks the restart
# decision (TSX_UPDATE_RESTART). With an older one (COMMON_REF of CI) the
# hooks arm for every update, the old rule: the parts above cover it.
if ! grep -q '^TSX_UPDATE_RESTART=1$' "$BIN"; then
	echo "SKIPPED (the restart decision): $BIN gives the hooks no TSX_UPDATE_RESTART"
	echo "$N passed, $F failed"
	[ "$F" = 0 ]; exit
fi

echo "== no restart needed (only libfontenc): no arm, no board step, no restart =="
start_font
run now >/dev/null
eq "$(order)" "RC FETCH RC APK" "the classifier, then only apk upgrade: no arm, no write of boot_a, no A/B check, no restart"
eq "$(field post_update)/$(field last_result)/$(field restart_required)" "/ok/0" "nothing open, last_result ok, no restart required"
grep -q 'restart decision 0' "$T/log" && ok "the log names the restart decision 0" || bad "no log line of the restart decision"
grep -q 'this install does not arm slot A' "$T/log" && ok "the pre hook logs that slot A is not armed" || bad "no log line of the pre hook"
grep -q 'no board step (slot A not armed by this install, boot_a not written)' "$T/log" && ok "the post hook logs that it did nothing" || bad "no log line of the post hook"
[ -e "$T/run/restart-block" ] && bad "a restart block after a plain install" || ok "no restart block after a plain install"

echo "== no restart needed, AUTO_RESTART on, the tick in the window: the same =="
start_font
printf 'MODE=auto\nAUTO_RESTART=on\nWINDOW=00:00-23:59\n' > "$T/autoupdate.conf"; echo blank > "$T/idled"
run >/dev/null
eq "$(order)" "RC FETCH RC APK" "the tick: the classifier, then only apk upgrade"
printf 'MODE=manual\nAUTO_RESTART=on\n' > "$T/autoupdate.conf"

echo "== no restart needed, the environment says TSX_UPDATE_RESTART=0 or 1: not used =="
start 0
TSX_UPDATE_RESTART=0 run now >/dev/null
eq "$(order)" "ARM APK FL ARM UB BC REBOOT" "a kernel update with TSX_UPDATE_RESTART=0 in the environment: armed as before"
start_font
TSX_UPDATE_RESTART=1 run now >/dev/null
eq "$(order)" "RC FETCH RC APK" "a plain update with TSX_UPDATE_RESTART=1 in the environment: no arm"

echo "== no restart needed, the system runs from slot B: nothing installs =="
start_font
slot b
run now >/dev/null
eq "$(order)" "" "slot B: no arm, no apk upgrade"
eq "$(field post_update)/$(field last_result)/$(field pending_count)" "/install check rc=1/1" "slot B: refused by the install check (nothing fetched), the package stays pending"
grep -q 'the running system is slot B' "$T/log" && ok "the log says why" || bad "no log line of the slot-A check"

echo "== no restart needed, apk upgrade fails: no arm, no board step, no restart =="
start_font
echo 1 > "$T/apk.rc"
run now >/dev/null
eq "$(order)" "RC FETCH RC APK" "a failed plain upgrade: nothing armed"
eq "$(field post_update)/$(field last_result)" "/apk upgrade rc=1" "nothing open, the failed upgrade in last_result"

echo "== the safety net: apk changes the kernel package although only libfontenc was pending =="
start_font
printf '%s\n' "$INFO_KERNEL" > "$T/info.next"
run now >/dev/null
eq "$(order)" "RC FETCH RC APK FL ARM UB BC REBOOT" "the board step arms slot A, writes boot_a and checks before the restart"
eq "$(field post_update)/$(field last_result)" "/ok" "nothing open"
grep 'apk changed a package that needs a restart, although the check listed none: restart decision 1 (' "$T/log" | grep -q 'uc-pxx-kernel-lts' && ok "the log names the package" || bad "no log line of the safety net"

echo "== the safety net, AUTO_RESTART off: armed, no restart, restart required =="
start_font
printf '%s\n' "$INFO_KERNEL" > "$T/info.next"
printf 'MODE=manual\nAUTO_RESTART=off\n' > "$T/autoupdate.conf"
run now >/dev/null
eq "$(order)/$(field restart_required)" "RC FETCH RC APK FL ARM UB BC/1" "armed before any restart, the restart waits"
printf 'MODE=manual\nAUTO_RESTART=on\n' > "$T/autoupdate.conf"

echo "== the safety net, the board step fails (21): held, no restart =="
start_font
printf '%s\n' "$INFO_KERNEL" > "$T/info.next"; echo 21 > "$T/ub.rc"
run now >/dev/null
eq "$(order)/$(field post_update)" "RC FETCH RC APK FL ARM UB/hold 21" "no restart, held"
: > "$T/order"; echo 0 > "$T/ub.rc"
run post-update >/dev/null 2>&1
eq "$(order)/$(field post_update)/$(field restart_required)" "FL ARM UB BC//1" "post-update by hand: the full step, restart required"

echo "== the safety net, the arm refuses in the board step (arm 1, valid A/B): retry, no restart =="
start_font
printf '%s\n' "$INFO_KERNEL" > "$T/info.next"; echo 1 > "$T/arm.rc"
run now >/dev/null
eq "$(order)/$(field post_update)/$(cat "$T/run/restart-block" 2>/dev/null)" "RC FETCH RC APK FL ARM BC/retry 1/hold retry 1" "no restart, the next install tries again, the Restart button blocked"
: > "$T/order"; echo 0 > "$T/arm.rc"; : > "$T/sim.txt"
run now >/dev/null
eq "$(order)/$(field post_update)" "FL ARM UB BC REBOOT/" "the new try: arm, write, check, restart"

echo "== the safety net: apk info -v prints nothing after the upgrade =="
start_font
: > "$T/info.next"
run now >/dev/null
eq "$(order)" "RC FETCH RC APK FL ARM UB BC REBOOT" "an empty list counts as a change that needs a restart"

echo "== a plain update while the board step of an earlier install is not done (retry 1): the full step =="
start 1
run now >/dev/null
eq "$(field post_update)" "retry 1" "retry state after the tool's 1"
: > "$T/order"; echo 0 > "$T/ub.rc"
printf '(1/1) Upgrading libfontenc (1.1.8-r0 -> 1.1.10-r0)\n' > "$T/sim.txt"; printf '%s\n' "$INFO_FONT" > "$T/info.next"
run now >/dev/null
eq "$(order)/$(field post_update)" "ARM APK FL ARM UB BC REBOOT/" "pre hook arms, post step, restart (as before)"

echo "== a plain update while held: nothing; post-update by hand: the full step =="
start 21
run now >/dev/null
eq "$(field post_update)" "hold 21" "held"
: > "$T/order"; echo 0 > "$T/ub.rc"
printf '(1/1) Upgrading libfontenc (1.1.8-r0 -> 1.1.10-r0)\n' > "$T/sim.txt"
run now >/dev/null
eq "$(order)" "" "Install while held: nothing runs"
TSX_UPDATE_RESTART=0 run post-update >/dev/null 2>&1
eq "$(order)/$(field post_update)" "FL ARM UB BC/" "post-update by hand (TSX_UPDATE_RESTART=0 in the environment): arm, the tool, the check"

echo "== an owed step (a power loss in apk upgrade) and nothing pending: the full step and a restart =="
start_font
mkdir -p "$T/state"; : > "$T/sim.txt"
run check >/dev/null
sed -i 's/^post_update .*/post_update owed/' "$T/state/fields"
: > "$T/order"
run now >/dev/null
eq "$(order)/$(field post_update)" "FL ARM UB BC REBOOT/" "owed: the step runs again with the decision 1"

echo "== the restart class by files: only the file rule finds it (a boot-path library, owner 2026-11-20) =="
start_font
echo 1 > "$T/rclass.out"
run now >/dev/null
eq "$(order)" "RC FETCH RC ARM APK FL ARM UB BC REBOOT" "the classifier says 1: arm, apk upgrade, the board step, restart"
# tsx-autoupdate with the fetch by name (apk-tools 3 refuses NAME=VERSION) fetches NAME; an older one NAME=VERSION.
if grep -q '^fetched_exactly() {' "$BIN"; then fw=libfontenc; else fw=libfontenc=1.1.10-r0; fi
eq "$(cat "$T/rclass.owned.args")/$(cat "$T/fetch.args")" "--service uc-pxx-boot-ok owned libfontenc/fetch --no-logfile --timeout 20 -o $T/state/fetch $fw" "owned first, then apk fetch ($fw) with the timeout"
eq "$(cat "$T/rclass.args")" "--service uc-pxx-boot-ok decide $T/state/fetch libfontenc=1.1.10-r0" "the classifier gets the board's service, the folder and NAME=VERSION"
grep -q 'restart class by files: decision 1' "$T/log" && ok "the log names the decision" || bad "no log line of the file decision"
echo "== the restart class by files: a failed fetch counts as the restart class =="
start_font
echo 1 > "$T/fetch.rc"
run now >/dev/null
eq "$(order)" "RC FETCH ARM APK FL ARM UB BC REBOOT" "apk fetch fails: no decide, arm, the board step, restart"
if grep -q '^fetched_exactly() {' "$BIN"; then
	echo "== the restart class by files: the index offers another version than the pending one =="
	start_font
	: > "$T/fetch.wrongver"
	run now >/dev/null
	eq "$(order)" "RC FETCH ARM APK FL ARM UB BC REBOOT" "the fetched file is not NAME-VERSION.apk of the pending version: no decide, the decision 1"
	grep -q 'the fetched files are not the pending versions (no libfontenc-1.1.10-r0.apk)' "$T/log" && ok "the log names the missing file" || bad "no log line of the other version"
else
	echo "  SKIP (the other version case): $BIN has no fetched_exactly (a tsx-autoupdate before the fetch by name)"
fi
echo "== the restart class by files: the installed files decide (owned), no fetch =="
start_font
echo 1 > "$T/rclass.owned"
run now >/dev/null
eq "$(order)" "RC ARM APK FL ARM UB BC REBOOT" "owned says 1: no fetch, arm, the board step, restart"
echo "== the restart class by files is off (TSX_RESTART_BY_FILES=off): the name rule alone =="
start_font
TSX_RESTART_BY_FILES=off run now >/dev/null
eq "$(order)" "APK" "off: no classifier, only apk upgrade"

echo "== the restart class by files, then the flavor check fails: slot A stays armed by the pre hook, no restart =="
start_font
echo 1 > "$T/rclass.out"; echo 1 > "$T/fl.rc"
run now >/dev/null
eq "$(order)/$(field post_update)/$(cat "$T/run/restart-block" 2>/dev/null)" "RC FETCH RC ARM APK FL/retry 1/hold retry 1" "pre hook armed, the step stops at the flavor check (1): retry 1, the Restart button blocked"
eq "$(field last_result)/$(field restart_required)" "post-update hook rc=1/1" "last_result names the hook; a restart is required but waits for the step"
grep -q 'the kernel flavor check failed' "$T/log" && ok "the log says why" || bad "no log line of the flavor check"
echo 0 > "$T/fl.rc"; : > "$T/order"; : > "$T/sim.txt"
run now >/dev/null
eq "$(order)/$(field post_update)" "FL ARM UB BC REBOOT/" "the setting fixed: the new try runs the step and restarts"
[ -e "$T/run/restart-block" ] && bad "the block stays after the new try" || ok "the block is gone after the new try"

echo "== the safety net, then the flavor check fails: nothing armed, no restart =="
start_font
printf '%s\n' "$INFO_KERNEL" > "$T/info.next"; echo 1 > "$T/fl.rc"
run now >/dev/null
eq "$(order)/$(field post_update)/$(cat "$T/run/restart-block" 2>/dev/null)" "RC FETCH RC APK FL/retry 1/hold retry 1" "no arm (the pre hook had 0, the step stops before its arm): retry 1, the Restart button blocked"

echo "== the restart class by files, the pre hook's arm refuses (the eMMC reliable-write precondition): nothing installs =="
start_font
echo 1 > "$T/rclass.out"; echo 1 > "$T/arm.rc"
run now >/dev/null
eq "$(order)/$(field post_update)/$(field last_result)" "RC FETCH RC ARM//pre-update hook rc=1" "no apk upgrade, no board step, nothing open"
eq "$(field pending_count)" "1" "the package stays pending"
echo 0 > "$T/arm.rc"; : > "$T/order"
run now >/dev/null
eq "$(order)/$(field post_update)" "RC FETCH RC ARM APK FL ARM UB BC REBOOT/" "the next install: arm, upgrade, the step, restart"

echo "== the restart class by files, the step's arm refuses after the pre hook armed (try again later) =="
start_font
echo 1 > "$T/rclass.out"; printf '0\n1\n' > "$T/arm.seq"
run now >/dev/null
eq "$(order)/$(field post_update)/$(cat "$T/run/restart-block" 2>/dev/null)" "RC FETCH RC ARM APK FL ARM BC/retry 1/hold retry 1" "the step: arm 1, a valid A/B state, 1: retry 1, the Restart button blocked, no restart"
grep -q 'uc-pxx-arm-slot refused (1). Nothing written. The A/B state reads as valid. The running kernel stays. Try again later.' "$T/log" && ok "the step says: try again later" || bad "no 'try again later' line of the step"
: > "$T/order"; : > "$T/sim.txt"
run now >/dev/null
eq "$(order)/$(field post_update)" "FL ARM UB BC REBOOT/" "the new try: the step, restart"

echo "$N passed, $F failed"
[ "$F" = 0 ]
