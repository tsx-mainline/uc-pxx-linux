# A/B boot control

The panel has two boot slots, A and B. U-Boot reads the A/B metadata
(AvbABData) from the `misc` partition at LBA 49156 and starts the slot with
the highest priority that can boot. This page describes the tools that write
this sector.

Secure boot is on. If no slot can boot, no software can recover the panel.
At every step at least one slot must stay bootable.

## The tools

| Name | Place on the panel | Task |
|---|---|---|
| `uc-pxx-bootctl` | `/usr/sbin/uc-pxx-bootctl` | Static aarch64 program. Reads and writes the A/B metadata |
| `uc-pxx-mark-boot` | `/etc/uc-pxx-mark-boot.sh` | Marks slot A as good after a healthy boot |
| `uc-pxx-flash-boot` | `/usr/sbin/uc-pxx-flash-boot` | Sets slot A to "trying", writes `boot_a` and checks the data |
| `uc-pxx-arm-slot` | `/usr/sbin/uc-pxx-arm-slot` | Sets slot A to "trying" before an update changes `system_a` or `boot_a` |
| `uc-pxx-slot` | `/usr/sbin/uc-pxx-slot` | Prints the slot that U-Boot started (`a` or `b`), from `androidboot.slot_suffix` in `/proc/device-tree/chosen/u-boot,bootargs`. Exit 1 on a RAM boot (no such property), exit 2 on none or more than one such word or another value. Writes nothing |
| `uc-pxx-update-boot` | `/usr/sbin/uc-pxx-update-boot` | Package `uc-pxx-boot-tools` (tsx-aports). Puts the stock resource of `boot_b` into the image of the selected kernel flavor (`uc-pxx-kernel-lts` or `uc-pxx-kernel-stable`) and writes `boot_a` through `uc-pxx-arm-slot` and `uc-pxx-flash-boot`. See below |
| `uc-pxx-post-update` | `/usr/sbin/uc-pxx-post-update` | The board step of `tsx-autoupdate` after an install: checks the reviewed files and the kernel flavor, runs `uc-pxx-arm-slot` and `uc-pxx-update-boot write --yes`, and checks the A/B state. See "Kernel updates" |

The service `uc-pxx-boot-ok` starts `uc-pxx-mark-boot` in the background.
The sources are in this repository:
`tools/uc-pxx-bootctl/uc-pxx-bootctl.c`,
`rootfs/overlay/etc/uc-pxx-mark-boot.sh`,
`rootfs/overlay/usr/sbin/uc-pxx-flash-boot`,
`rootfs/overlay/usr/sbin/uc-pxx-arm-slot` and
`rootfs/overlay/usr/sbin/uc-pxx-post-update`. The binary is not in the
repository. Build it with `tools/uc-pxx-bootctl/build.sh` (see "Build and
test"). The package `uc-pxx-boot-tools` installs it.

### uc-pxx-bootctl

```
uc-pxx-bootctl status
uc-pxx-bootctl mark-successful --expect a|b --token TOKEN
uc-pxx-bootctl arm-trying --slot a
```

- `status` prints the state of both slots and changes nothing.
- `mark-successful` sets the booted slot to "successful" (tries 0,
  successful 1). It refuses unless the booted slot is the expected slot and
  can boot. With `--token` it also refuses unless the build token in the
  header of the boot partition of that slot (`boot_a` for `--expect a`,
  `boot_b` for `--expect b`) equals the token. So a RAM boot never marks the
  image that is in a boot partition.
- `arm-trying` sets slot A to "trying" (priority 15, tries 7, successful 0).
  It requires slot B to be "successful" with priority 1 to 14.
- No command changes the bytes of the other slot (`mark-successful`: the
  slot that is not marked; `arm-trying`: slot B).
- Every write checks the metadata first (magic, version, reserved bytes,
  big-endian CRC, legal slot states, at least one slot bootable). The tool
  keeps a copy of the sector and reads it back after the write.
- The last check before a write of the eMMC is the reliable-write
  precondition (owner 2026-11-20), the rule of `uc-pxx-arm-slot`:
  `/sys/block/mmcblk0/queue/fua` 1, `queue/write_cache` "write back", and in
  the card's EXT_CSD (`/sys/kernel/debug/<host>/<card>/ext_csd`, the card
  of `/sys/block/mmcblk0/device`; 1024 hex digits and a newline) EN_REL_WR
  set (bit 2 of byte 166), WR_REL_SET (byte 167) 0x1f and REL_WR_SEC_C
  (byte 222) 1. The tool reads it three times, 100 ms apart, before it
  gives up. It does not mount debugfs: OpenRC's `sysfs` service mounts it
  at boot. When the rule does not hold:
  - `arm-trying` refuses (exit 1, nothing written).
  - `mark-successful` refuses (exit 1, nothing written) when the other slot
    is a successful fallback (priority above 0, successful). The slot stays
    "trying", uses up its tries, and U-Boot starts the other slot.
  - When the other slot is not a successful fallback (both slots "trying"
    after a reset of the metadata by U-Boot, or the other slot disabled),
    `mark-successful` marks the slot as before and logs a warning. A refusal
    there would use up the tries of both slots, and then no slot can boot.
  - `status` does not read the rule.
- Exit status: 0 done or nothing to do. 1 refused, the sector is unchanged.
  2 I/O error, the original sector was verified. 3 state unknown.
- `--dry-run`, `--file PATH` (a 512-byte sector image), `--boot-file PATH`
  and `--sysfs-root DIR` (a made-up `/sys` for the reliable-write check) are
  for tests. The tool refuses `--boot-file` and `--sysfs-root` without
  `--file`. `--dry-run` runs the reliable-write check too.

### uc-pxx-mark-boot

The hook marks slot A as good when the boot is healthy. It runs these steps
in this order and stops at the first one that fails:

1. Stop when the kernel command line has `uc-pxx.nomark` or the file
   `/etc/uc-pxx-nomark` exists.
2. Read the build token from the word `uc-pxx.id=TOKEN` on the kernel
   command line. Stop when it is missing. The hook never reads the token
   from a file, because the root file system (`system_a`) is not part of the
   running image. `kernel/mkimage.sh` writes the same token to the name field
   of the `boot_a` header and to `/chosen/bootargs` of the embedded device
   tree. `uc-pxx-bootctl` compares the token with the header.
3. Wait until the uptime is 60 seconds.
4. Wait until the OpenRC default runlevel has finished starting: the file
   `/run/openrc/softlevel` holds `default`, and neither `/run/openrc/rc.starting`
   nor `/run/openrc/rc.stopping` exists. OpenRC removes `rc.starting` when the
   last service of the runlevel has started or failed, so a failed service
   does not stop the mark. The service `uc-pxx-boot-ok` is in that runlevel,
   so `rc.starting` exists when the hook starts. Stop after 600 seconds when
   the runlevel has not finished (a service that never returns).
5. Stop when the kernel has an oops (taint bit 7).
   The health rule is only steps 3 to 5 (owner decision Q-T7, 2026-11-11):
   the unit may run any software, so the hook does not check the kiosk, the
   network or `sshd`. It writes the IPv4 state of `eth0` and `usb0` and
   whether `sshd` runs to the kernel log, and does not wait for them. A build
   with a broken network is marked good and has no automatic fallback; the
   recovery is over the USB cable.
6. Take the lock `/run/uc-pxx-abdata.lock` without waiting. Stop when the
   flash wrapper or `uc-pxx-arm-slot` holds it, or when
   `/run/uc-pxx-slot-<slot>-changed` exists for the booted slot.
7. Check the reliable-write precondition of the eMMC, with the lines of
   `uc-pxx-arm-slot` (debugfs is mounted when it is not). It is there for a
   unit whose `uc-pxx-bootctl` is 11c2afcd, which has no check of its own.
   When the rule does not hold, the hook reads both slots with
   `uc-pxx-bootctl status`. If the booted slot is already "successful", the
   mark writes nothing: the hook logs that the rule failed and goes on to
   step 8 (the tool says "already successful"). If the other slot is a successful fallback
   (priority above 0, successful), the hook stops: the booted slot stays
   "trying", uses up its tries, and U-Boot starts the other slot. Otherwise
   (both slots "trying", or the other slot disabled) the hook logs a warning
   and goes on to step 8, because a slot that is never marked uses up its
   tries and then no slot can boot.
8. Run `uc-pxx-bootctl mark-successful --expect <slot> --token <build
   token>`. The slot is the one that U-Boot started (`uc-pxx-slot`). Without
   it (a RAM boot) the hook stops before step 3 and marks nothing.
   On exit status 3 the hook lights the red status LED.

A boot that the hook does not mark stays "trying". It uses up its tries, and
U-Boot starts the other slot.

### The service uc-pxx-boot-ok

The OpenRC service `uc-pxx-boot-ok` (default runlevel, ordered after `sshd`
and `networking` when they exist; the order is not a health condition) starts the hook in the background and returns at once. The
hook ends by itself, so the service does not register it with
start-stop-daemon. The service stays "started" after the hook ends.
`rc-status` does not show "crashed". The service state does not show the
result of the hook. Read the `uc-pxx-mark-boot:` lines of the kernel log
(`dmesg`) and `uc-pxx-bootctl status` for the result.

- The hook runs once per boot. The pid file `/run/uc-pxx-boot-ok.pid` stays
  after the hook ends, and `/run` is empty at each boot. A second `start`
  or a `restart` does not start the hook again.
- `stop` sends SIGTERM to the hook if it still runs. It checks
  `/proc/<pid>/cmdline` first, so it never stops another program that got
  the same pid. A `uc-pxx-bootctl` child that already runs finishes its
  write.
- A `stop`, a `restart` or a runlevel change while the hook still waits (the
  first 60 seconds of a boot, and until the default runlevel has finished
  starting, at most 600 seconds) ends the marking for that boot. Slot A
  stays "trying". The next boot marks it, or U-Boot starts slot B. To start
  the hook again by hand, remove `/run/uc-pxx-boot-ok.pid` first.
- At shutdown, OpenRC sends SIGTERM and then SIGKILL to every process, and
  that includes a `uc-pxx-bootctl` child. The old service did the same.

### uc-pxx-flash-boot

```
uc-pxx-flash-boot IMAGE SHA256
```

The wrapper checks the image (Android boot image, at most 64 MiB, a build
token in the header, the given checksum). It takes the lock
`/run/uc-pxx-abdata.lock` (it polls for up to 600 seconds) and creates
`/run/uc-pxx-slot-a-changed`. It then arms slot A to "trying" and checks
the exact state. Only after that it writes `boot_a`, reads the data back and
compares the checksum. At the end it arms slot A to "trying" again. A bad new
image uses up its tries, and U-Boot falls back to slot B.

### uc-pxx-update-boot

The tool is in the package `uc-pxx-boot-tools` of tsx-aports, not in this
repository. Up to `uc-pxx-boot-tools` 0.2.1 it has the sha256
`4de04b78b8a48a4cf4d79f22f18f2f69a6932a36398e4ba6ec0ac175483b3703` (LTS
only; its review gave GO in round 2). From 0.2.4 it is the flavor-aware tool
(0.2.3 was a test build only) with the sha256
`b7e9304cd17b01b636e7120fdb40bc167e67eea0b64a441e1062d72a836b9ddc`. The
package pins the sha256, `uc-pxx-post-update` checks it (`TOOL_SHA`), and the
safety rules of the unit must list it as an approved caller before it runs on
a unit. Any other sha256 needs a new review.

The kernel packages ship `/boot/uc-pxx-lts.img` and `/boot/uc-pxx-stable.img`
without a resource. The tool takes the image of the flavor that
`KERNEL_FLAVOR` selects (see "Kernel flavors") and adds the resource:

- `uc-pxx-update-boot write` takes the resource from `boot_b`, puts it into
  the image and writes `boot_a` through `uc-pxx-arm-slot` and
  `uc-pxx-flash-boot`. It opens the block devices read only. It accepts only
  the stock resource (see "The boot image rule").
- `uc-pxx-update-boot flavor` checks `KERNEL_FLAVOR` and shows the flavor and
  the image that a write uses. It reads only `/data/tsx/panel.conf` and
  `/boot`. `status`, `check` and `write` show the flavor too.
- `uc-pxx-update-boot extract BOOTIMG OUT` and `assemble TEMPLATE RES OUT`
  work offline, on files. They touch no device. A host installer can use
  them on a dump of `boot_b`.

### uc-pxx-arm-slot

```
uc-pxx-arm-slot
```

The helper takes the lock `/run/uc-pxx-abdata.lock` (it polls for up to 600
seconds), creates `/run/uc-pxx-slot-a-changed`, arms slot A to "trying" and
checks that the state is exactly priority 15, tries 7, successful 0. Exit
status 0 means armed. Exit status 1 means the call failed, and the caller
must not change `system_a` or `boot_a`. Exit status 3 means the state is
unknown: the script lights the red status LED, and nobody may reboot.

Before the lock, the marker and any write, the helper checks the
reliable-write precondition of the eMMC (owner 2026-11-20): `queue/fua` 1 and
`queue/write_cache` "write back" of mmcblk0, and in the card's EXT_CSD (the
mmc debugfs file `ext_csd`; debugfs is mounted when it is not) EN_REL_WR set
(bit 2 of byte 166), WR_REL_SET (byte 167) 0x1f and REL_WR_SEC_C (byte 222) 1,
the values of units 2 and 4. Any other value, or a value that cannot be read:
exit 1, nothing changed. (`uc-pxx-bootctl` 11c2afcd has no such check of its
own: review BOOTCTL-11c2afcd I-1. The newer binary checks the same rule before
each write, and the mark hook checks it before the mark; see above.
`uc-pxx-flash-boot` arms with `uc-pxx-bootctl arm-trying`, so with the newer
binary its arm checks the rule too.)

The marker stays until the next boot. The hook of this boot never marks
slot A again. The next boot marks A when it is healthy, because the token has
not changed when only `system_a` changed.

## The update rule

While slot A is "successful", a bad change to `system_a` has no automatic
fallback to slot B. This holds for a new `init`, `openrc`, `sshd` or hook
from `apk upgrade`, and for a rewrite of `system_a`. So every program that
changes `boot_a`, or changes `system_a` for an update after which a restart
follows, must call `uc-pxx-arm-slot` first and must stop when it fails. One
exception, the safety net below: when `apk upgrade` itself changes a package
that needs a restart and that the check did not list, the arm comes after
`apk upgrade`, in `uc-pxx-post-update`, before any restart. The programs:

- `tsx-autoupdate`, through the board hook `tsx_board_pre_update` in
  `board.sh`, for an update that needs a restart (below). The hook runs
  `uc-pxx-arm-slot`. `tsx-autoupdate` runs it after the check found packages
  and before `apk upgrade`. If the hook exits with a non-zero status,
  `tsx-autoupdate` does not install. It logs the status and keeps the
  packages pending. A check alone never calls the hook
- `uc-pxx-update-boot` (the scripts of the kernel package write nothing)
- the installer

**Arm only for a restart (owner 2026-11-20).** `tsx-autoupdate` decides
before the install if a restart follows: when a pending package is the
kernel (`linux*`, `uc-pxx-kernel*`), musl, openrc or busybox, a `tsx-*`
package (except `tsx-keys` and `tsx-ledbar-fw`) or a `uc-pxx-*` package (the
name rule, a floor; `tsx-*-kernel*`, the kernel of another family, does not
count), when a pending package touches the boot path (**the restart class by
files**, `TSX_RESTART_BY_FILES=on` in `board.sh`, owner 2026-11-20: "Dynamic,
by files"), or when the board step of an earlier install is not done.

The restart class by files (tsx-linux-common `docs/autoupdate.md`, "The
restart class by files"): when the name rule gives no restart, the install
first asks `tsx-restart-class` about the installed versions (no download),
and only then fetches the pending packages and gives it their files. It
compares them, and their install scripts, with the boot path of the running
system: init and inittab, OpenRC, the services of the `sysinit` and `boot`
runlevels and `uc-pxx-boot-ok` (`TSX_BOOT_PATH_SERVICES`, the service that
marks the slot) with their programs, the shared libraries of all of them
(transitively), every service file (`/etc/init.d`, `/etc/conf.d`), the udev,
modprobe, modules-load and sysctl folders, the modules, the firmware, `/boot`
and fstab. A package whose
installed version owns such a file, whose new files are on that path, that
declares itself, or whose install script names the boot setup is of the
restart class; any doubt (a failed fetch, an unreadable package, an error)
gives the restart class too. On the RC-10d base, 82 of the 144 installed
packages own a part of the boot path (for example zlib, OpenSSL, eudev,
util-linux, e2fsprogs, kmod, lvm2, python3, and every `-openrc` and `-udev`
subpackage); libfontenc and chromium do not.

Before anything is fetched, `tsx_board_install_check` (the read-only slot-A
check below) runs: a boot of slot B fetches and installs nothing. `tsx-autoupdate` gives the board
hooks this decision in the shell variable `TSX_UPDATE_RESTART` (`1` or `0`,
never exported; tsx-linux-common `docs/autoupdate.md`, "The restart
decision"). The hooks of `board.sh` act on it:

| Decision | `tsx_board_pre_update` | `tsx_board_post_update` | After the install |
|---|---|---|---|
| 1 (the install needs a restart) | `uc-pxx-arm-slot`: slot A "trying" {15,7,0}, the marker `/run/uc-pxx-slot-a-changed` | `uc-pxx-post-update` (below) | The restart by the restart rule, after status 0 only |
| 0 (the install needs no restart) | Only the slot-A check of `uc-pxx-arm-slot` (read only, `tsx_board_slot_a_check`): nothing is armed, no marker | Nothing (status 0) | No restart. This install does not change the A/B state: slot A stays as it was (normally "successful"; "trying" when an earlier install of this boot armed it), and the boot-marking hook and the LED are not changed by it |

An update with no restart is a plain `apk upgrade`, as on a plain Alpine
system: the packages that it changes take effect without a restart, so
slot A keeps its state, and nothing waits for a restart. The costs (accepted
with the owner's rule; recovery is then over the cable):

- A package of that kind that breaks the next boot of slot A has no automatic
  fallback to slot B, because slot A is "successful". This holds for a
  restart by a person or a power loss. An automatic restart of
  `tsx-autoupdate` always comes after an arm (a restart update arms first, so
  its 7 tries cover the earlier plain updates too).
- A power loss during a plain `apk upgrade` boots slot A "successful" with a
  half-finished install and no fallback. The field `post_update` is then
  `owed`, and the next install runs the full step (arm, `boot_a`, restart).
- A tick soon after a boot can install a plain update before the
  boot-marking hook marks slot A; that is the same as above.

The slot-A check also runs for an update with no restart: in a boot of slot
B, or with a root that is not `system_a`, the pre hook exits 1 and nothing
installs, as before (the slot-A guard of `uc-pxx-arm-slot`, "Q-S9").

**The safety net.** `apk upgrade` may change or add a package that needs a
restart although the check did not list it (an index that changed between
the check and the install). `tsx-autoupdate` compares `apk info -v` before
and after `apk upgrade`. Then the post hook gets the decision 1 although the
pre hook got 0: `uc-pxx-post-update` arms slot A, writes `boot_a` when the
kernel changed, and checks the A/B state, all before any restart. The
restart follows only after its status 0. Any other status is a retry or a
hold, as in the table of "Kernel updates", and nothing restarts. A package
that apk removes counts too; one that apk replaces with the same version is
not seen. A list that is empty after `apk upgrade` counts as such a change.
Between the end of `apk upgrade` and the arm, slot A is "successful" with a
changed `system_a`: a restart in that window boots slot A with no fallback.
The window ends at the arm. When `uc-pxx-post-update` stops before its arm (41,
1N, or 1 after an arm refusal: `retry 1`), the window lasts until a later good
step. A hold blocks the Restart button (`/run/tsx/restart-block`); `retry 1`
also blocks it now (`hold retry 1`, and `hold owed` during an install and
after a power loss or a killed run in one; owner 2026-11-20: "Block it"), so the Restart button of Home
Assistant and of the panel restarts nothing until the step is done. Only
`tsx-panelctl reboot --force` on the console (a person) or a power loss
restarts then.

The decision is never 0 for the post hook when the pre hook had 1. A new try
of the board step (`retry 1`, `owed`) and `tsx-autoupdate post-update` by
hand always run the full step (decision 1). An exported `TSX_UPDATE_RESTART`
(from the environment) and no value at all (a `tsx-autoupdate` from before
this rule) count as 1 (`tsx_board_no_restart`): both then arm for every
update, the old rule.

### Kernel updates

`tsx-autoupdate` writes a new kernel into `boot_a` through the second board
hook, `tsx_board_post_update`. It runs after `apk upgrade` and before the
restart, and also after a failed `apk upgrade`. When a restart follows (the
decision 1 of "The update rule"; a kernel package always needs a restart)
the hook only runs `/usr/sbin/uc-pxx-post-update`. With the decision 0 it
runs nothing. That script is in the package
`uc-pxx-boot-tools`, so one reviewed file holds the whole step. It writes
nothing itself. In this order it:

1. Checks the reviewed files: `sha256sum -c
   /usr/share/uc-pxx/boot-control.sha256`, and the sha256 of
   `uc-pxx-update-boot` must be the reviewed one (`TOOL_SHA`, from 0.2.4
   `b7e9304cd17b01b636e7120fdb40bc167e67eea0b64a441e1062d72a836b9ddc`). A
   mismatch gives 41, and nothing is armed or written.
2. Checks the kernel flavor: `uc-pxx-update-boot flavor`. `KERNEL_FLAVOR`
   must be `lts`, `stable` or empty. Any other value gives 1, and nothing is
   armed or written.
3. Runs `uc-pxx-arm-slot`, always. So slot A is "trying" {15,7,0} also when
   `boot_a` already holds the image (for example after a plain `apk
   upgrade`), and a restart after the step keeps the fallback.
4. Runs `uc-pxx-update-boot write --yes`. It writes the image of the selected
   flavor. When `boot_a` already holds that image, the tool writes nothing
   and exits with 0. So the step runs after every install that needs a
   restart (see "The update rule") and is safe to run again.
5. Checks the A/B state with `uc-pxx-bootctl status` (read only).
   It must show slot A "trying" {15,7,0}, slot B "successful" with priority
   1 to 14, and `libavb-would-boot: a`. A bad kernel then uses up the tries,
   and U-Boot falls back to slot B.

Each `uc-pxx-bootctl status` of the script runs under `timeout -s KILL 30`.
`tsx-autoupdate` ignores SIGTERM while the step runs, and the plain
`timeout` of busybox sends SIGTERM. A status 1 never ends a hold: after a
hold, only status 0 does.

The status of the step decides what `tsx-autoupdate` does:

| Step | Status | State | `tsx-autoupdate` |
|---|---|---|---|
| All good | 0 | `boot_a` holds the kernel of the package, slot A trying | Restart by the restart rule. U-Boot starts the new kernel with 7 tries |
| A reviewed file changed | 41 | Nothing armed or written | No restart. Held for a person |
| `KERNEL_FLAVOR` is not `lts`, `stable` or empty | 1 | Nothing armed or written | No restart. The next install tries again. Set `KERNEL_FLAVOR` first |
| `uc-pxx-arm-slot` exits 1, `uc-pxx-bootctl status` reads a valid state | 1 | Nothing written | No restart. The next install tries again. A hold stays a hold |
| `uc-pxx-arm-slot` exits 1, `uc-pxx-bootctl status` fails (an invalid or unknown sector) | 40 | Nothing written. A restart may fail closed | No restart. Held for a person |
| `uc-pxx-arm-slot` exits N (not 0 or 1) | 1N (13 = the A/B state is unknown) | Nothing written | No restart. Held for a person |
| The tool exits 1 or 11 | 1 | Nothing written | No restart. The next install tries again |
| The tool exits 13 | 13 | The A/B state is unknown | No restart. Held for a person |
| The tool exits 21 | 21 | Slot A trying. `boot_a` may be partial or old | No restart. Held for a person |
| The tool exits 23 or 24 | 23, 24 | `boot_a` changed, and the A/B state needs a person | No restart. Held for a person |
| The tool exits 29 | 29 | The flash wrapper did not start, or exited with 9 or more | No restart. Held for a person |
| The tool exits 30 | 30 | A signal ended a wrapper. `boot_a` may be partial | No restart. Held for a person |
| The tool exits with another status | the same | Unknown | No restart. Held for a person |
| The A/B check fails | 40 | A restart may have no fallback | No restart. Held for a person |

"Nothing armed" and "Nothing written" in the table are about the step
itself. After an install that needs a restart, the pre hook armed slot A
before `apk upgrade` ("The update rule"), so slot A is still "trying"
{15,7,0} when the step stops with 1 (the flavor check, or an arm refusal):
slot B stays the fallback, and the marker `/run/uc-pxx-slot-a-changed`
keeps the hook from marking slot A in this boot. In the safety net the pre
hook did not arm, so slot A is still "successful" (the window of "The update
rule"). In both cases nothing restarts (`retry 1` blocks the Restart button,
`hold retry 1`), and the next install or `tsx-autoupdate post-update` runs
the full step again.

An arm refusal is also what `uc-pxx-arm-slot` and `uc-pxx-bootctl` give when
the eMMC reliable-write precondition does not hold (see `uc-pxx-arm-slot`
and `uc-pxx-bootctl`): exit 1, nothing written, and the step's 1 ("try again
later") while `uc-pxx-bootctl status` reads a valid state.

A hold stops every install and restart of `tsx-autoupdate` until a person
checks the unit and runs `tsx-autoupdate post-update`. Home Assistant shows
"Update stopped: check the panel" with the step and the meaning of the status
(`TSX_POST_UPDATE_STEP` and `tsx_board_post_update_meaning` in `board.sh`).
During a hold and while the step runs, the Restart button of Home Assistant
and of the panel restarts nothing (`/run/tsx/restart-block`). Only
`tsx-panelctl reboot --force` on the console restarts then. Because the step
arms slot A first, `post-update` also repairs a hold 24: the restart after it
keeps the fallback. A new try after status 1 runs at the
next install: in the window in the mode `auto`, or with Install.

The panel never restarts by itself after a failed write, for these reasons:

- With status 1 or 11, `boot_a` holds the old kernel, but `apk upgrade`
  removed the module tree of the old kernel when the release changed. The
  running kernel keeps the modules that it loaded. A module that it loads
  later fails. A restart would start the old kernel without its modules.
- With status 21 or 30, `boot_a` may be partial. A restart uses up the tries
  of slot A, and U-Boot starts slot B (on a unit with mainline in both slots,
  the system that the installer left in slot B: the install-time keeper).
  The running system can still write `boot_a` again.
- With status 13, 23 or 24, the A/B state needs a person. With 24, `boot_a`
  holds a new kernel that has not booted, and slot A may be "successful": a
  bad kernel would then have no fallback.
- With status 40 or 41, the step cannot prove the fallback, or a reviewed
  file changed.

A power loss in these states is the same as a restart. So check the unit
soon after a hold.

A plain `apk upgrade` runs neither hook. It changes `system_a` (the modules
and `/boot/uc-pxx-lts.img`) without arming slot A, and it does not write
`boot_a`. So upgrade the kernel package only through `tsx-autoupdate`. After a
plain `apk upgrade`, run `tsx-autoupdate post-update` (it arms slot A first),
then reboot. `tsx-autoupdate status` shows the line `boot` while `boot_a`
does not hold the kernel of the package. A later install through
`tsx-autoupdate` with no restart does not write `boot_a` either (the post
hook runs nothing then); one that needs a restart does.

The first upgrade to a `tsx-autoupdate` with this hook runs the old
`tsx-autoupdate`, which has no hook. So that upgrade writes no kernel. Install
the new `tsx-autoupdate` before a kernel update, or run `tsx-autoupdate
post-update` after it.

The installer runs from RAM (`uc-pxx-inst`, a `fastboot boot` image) with
its own reviewed A/B writer (`uc-pxx-bootctl-inst`), not with this tool.

### Kernel flavors

The panel has two kernel flavors (see [kernel.md](kernel.md)):

| Flavor | Package | Image |
|---|---|---|
| `lts` (the default) | `uc-pxx-kernel-lts` | `/boot/uc-pxx-lts.img` |
| `stable` | `uc-pxx-kernel-stable` | `/boot/uc-pxx-stable.img` |

`uc-pxx-kernel-lts` is always installed (`uc-pxx-board` depends on it), and
the installer installs only LTS. `uc-pxx-kernel-stable` is installed only
when a person adds it. Both packages install side by side: each has its own
image, module tree and release file.

`KERNEL_FLAVOR` of `tsx-config` (in `/data/tsx/panel.conf`, also on the setup
page) selects the image that `uc-pxx-update-boot` writes into `boot_a`:

- not set or empty: `lts`
- `lts` or `stable`: that flavor
- any other value: refused. `uc-pxx-post-update` stops before the arm with
  status 1, and nothing is armed or written
- `stable` while `/boot/uc-pxx-stable.img` does not exist (the package is not
  installed): the tool uses the LTS image and says so. It never uses the
  stable image unless `KERNEL_FLAVOR` is `stable`

The image of either flavor gets the same checks (the model, the stock
resource, the build token, the size). A switch is a kernel update like any
other: it goes through the update rule above. Slot A is armed first, the
write is read back, and the restart starts the new kernel with 7 tries. Slot
B is not changed. It keeps its own kernel and stays the fallback. A kernel
that does not boot uses up its tries, and U-Boot starts slot B.

To switch to `stable`:

1. `tsx-config set KERNEL_FLAVOR stable` (or the setup page).
2. Add the package to `/etc/apk/world`, so that the next update installs
   it: `echo uc-pxx-kernel-stable >> /etc/apk/world`. Do not use `apk add`:
   it installs at once, outside `tsx-autoupdate`.
3. Install from Home Assistant, or run `tsx-autoupdate now`. The check lists
   `uc-pxx-kernel-stable` as a new package. The install arms slot A, installs
   the package, writes the stable image into `boot_a` (`uc-pxx-post-update`)
   and restarts. After a healthy boot the hook marks slot A.

To switch back to `lts`:

1. `tsx-config set KERNEL_FLAVOR lts` (or the setup page).
   `tsx-autoupdate status` then shows `boot: boot_a does not hold the kernel
   of the package`.
2. Run `tsx-autoupdate post-update` (it arms slot A and writes the LTS
   image), then restart (Install, or `reboot`). The next install of any
   package does the same step.
3. To remove the stable package, delete its line in `/etc/apk/world`. The
   next install removes it.

While `uc-pxx-kernel-stable` is installed, an upgrade of it always needs a
restart, also with `KERNEL_FLAVOR` `lts`: its name matches the name rule of
`tsx-autoupdate` (`uc-pxx-kernel*`), and the name rule is a floor that holds
before the restart class by files (`TSX_RESTART_BY_FILES=on`) is asked; its
files (`/boot`, `/lib/modules`) are on the boot path of that rule too. So the
pre hook arms slot A, the step finds the LTS image in `boot_a`, writes
nothing, and the panel restarts into the same kernel. A change of
`KERNEL_FLAVOR` alone installs no package: it takes effect at the next
install that needs a restart, or at `tsx-autoupdate post-update`.

`/data` is shared by both slots, so `KERNEL_FLAVOR` is too. A slot without
the stable package writes LTS (the fallback above). In a boot of slot B
the step writes nothing (the slot-A guard of the wrappers).

## The boot image rule

Every `boot_a` image must carry the stock resource, with the sha256
`290ef40577d434d702c3544076dbebd6ddd17e16087eff0e84c92549d67bb363`. U-Boot
reads `rk-kernel.dtb` from the resource of `boot_a` and starts again from it
right after it reads the A/B state. We did not verify that the tries are
counted before that point. A bad resource can hang U-Boot at every reset, and
then slot B is never tried. `uc-pxx-flash-boot` does not check the resource.
So check it before each write: read the header, then compute the sha256 of
the `second` part. Never write an image without a resource, for example
`/boot/uc-pxx-lts.img` or `/boot/uc-pxx-stable.img` as the packages ship them.

## The flash rule

Write `boot_a` only with `uc-pxx-flash-boot`. A plain `dd` to `boot_a` while
slot A is "successful" removes the automatic fallback to slot B. If you must
write `boot_a` in another way, arm slot A to "trying" first.

Do not write the A/B metadata, the idbloader, the GPT, `uboot_*`, `trust_*`
or `vbmeta_*` in any other way. The tools above are the only reviewed ways
to write sector 49156.

## RAM boots

A RAM boot (`fastboot boot`) runs the hook too. U-Boot passes no device
tree to a RAM boot, so `/proc/device-tree/chosen/u-boot,bootargs` is missing,
`uc-pxx-slot` finds no slot, and the hook stops: "no booted slot ..., NOT
marking". It never runs `uc-pxx-bootctl`.

## Off switches

| Switch | Effect |
|---|---|
| `uc-pxx.nomark` on the kernel command line | The hook does not mark the boot. The slot stays as it is |
| The file `/etc/uc-pxx-nomark` | The same, for development and test images |
| A missing `uc-pxx.id=` word on the kernel command line | The hook does not mark the boot |
| The marker `/run/uc-pxx-slot-a-changed` | The hook does not mark slot A (set by the flash wrapper and `uc-pxx-arm-slot`) |
| No `androidboot.slot_suffix` in `/proc/device-tree/chosen/u-boot,bootargs` | The hook does not mark the boot (a RAM boot) |
| `rc-update del uc-pxx-boot-ok default` | The service does not start |

Use a switch on every image that does not come from the image builder.

## Build and test

Build and test on a build host that has `aarch64-linux-gnu-gcc` and
`qemu-aarch64-static`. Do not build on a workstation.

```
tools/uc-pxx-bootctl/build.sh [OUT]
```

The script builds with `-O2 -Wall -Wextra -Werror -static` and runs
`tools/uc-pxx-bootctl/test.py` under qemu. The test checks the output of the
tool with its own code, not with the logic of the tool. It uses synthetic
sectors (bad CRC byte order, illegal slot states, no bootable slot, token
cases) and made-up `/sys` folders for the reliable-write precondition (every
refusal, the mark without a successful fallback, and the same results as
without the check when the rule holds). Give captured real sectors with
`SECTORS=DIR` (files `*.bin`).

`tools/uc-pxx-bootctl/faults/` has two more host tests (x86-64, never on a
panel; the commands are at the top of each file). `faults.py` runs a host
build on its real device path through an `LD_PRELOAD` shim (`shim.c`) that
moves the fixed `/sys` and `/dev` paths into a folder, adds faults (a value
that cannot be read, a value that changes after the check, a write error, a
process that dies in the middle of the sector) and records the order of the
calls. `torn.py` builds every torn sector of every write of the tool from
every pair of legal slot states and counts the valid ones.

Two more tests use the binary. `kernel/tests/test-mkimage.sh` checks that the
embedded device tree has the token and that the header name equals it.
`rootfs/tests/test-mark-boot.sh` runs the hook and `uc-pxx-arm-slot` on a
sector file, and `uc-pxx-post-update` with the real `uc-pxx-arm-slot` and
the binary (only `uc-pxx-update-boot` is a stub there): a failed
reliable-write precondition gives the step's 1 ("try again later") with the
sector unchanged, and a failed flavor check gives 1 before the arm. Give it a
program that runs on the host:

```
UC_PXX_BOOTCTL_RUN="qemu-aarch64-static ./uc-pxx-bootctl-aarch64" sh rootfs/tests/test-mark-boot.sh
```

With `UC_PXX_BOOTCTL_SYSROOT=1` the binary gets the made-up `/sys` of the
test too (`--sysfs-root`), so its own reliable-write check runs with the
check of the hook. Without it the test runs the check of the hook alone (and
also runs with 11c2afcd, which has no `--sysfs-root`).

Two tests check the service `uc-pxx-boot-ok` with a stub hook.
`rootfs/tests/test-boot-ok.sh` runs `start` and `stop` with stub OpenRC
functions. `rootfs/tests/test-boot-ok-openrc.sh` runs the service under a
real OpenRC in an Alpine container (docker) and reads the state from
`rc-service` and `rc-status`:

```
sh rootfs/tests/test-boot-ok.sh
sh rootfs/tests/test-boot-ok-openrc.sh
```

## Review

The binary and the two scripts were reviewed under their old names
(`p10-*`). The renamed files differ in names and strings, in the process name
`sshd` (the image uses OpenSSH, not dropbear), in the source of the token (the
kernel command line), and in the marker `/run/uc-pxx-slot-a-changed`. The
helper `uc-pxx-arm-slot` is new. The files need a review of their exact
checksums before they write the metadata sector on a panel.

## Requirements

- The tool must keep at least one slot bootable at every step.
- The tool must write the CRC in the byte order that the metadata uses
  (big-endian).
- The tool must back up the sector and read it back after a write.
- The hook must refuse to mark a slot when the running kernel does not match
  the image in the slot. It takes the token from the kernel command line only.
- Every change to `boot_a`, and every change to `system_a` for an update
  after which a restart follows, must arm slot A first. An automatic update
  with no restart arms nothing, and the safety net arms after `apk upgrade`,
  before any restart (see "The update rule").
- The hook must not run while the flash wrapper runs.
- The hook must not mark a boot after a kernel oops.
- Phase 2 needs the tool for both slots. See [boot.md](boot.md). The mark
  works for both slots (`--expect a|b`, the token of `boot_a` or `boot_b`);
  `arm-trying` and the updaters are for slot A only. `uc-pxx-arm-slot`
  and `uc-pxx-flash-boot` have the same slot-A guard, before the lock, the
  marker and any write: they run only when the U-Boot command line names
  slot A (one `androidboot.slot_suffix=_a`, read with the rule of
  `uc-pxx-slot`) or there is no `u-boot,bootargs` at all (a RAM boot), and
  only when the running root file system (`/proc/self/mountinfo`) is the
  partition named `system_a`. Slot B (its updates go into `system_b`, so a
  new kernel in `boot_a` would not match `system_a`), a slot word that cannot
  be read, or another root: refused (exit 1). So in a boot of slot B the
  pre-update hook of tsx-autoupdate refuses and nothing is installed (also
  for an update with no restart: the hook's read-only slot-A check), and
  `uc-pxx-post-update` (by hand) ends with 1, nothing written.
