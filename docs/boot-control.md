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
- No command changes the bytes of slot B.
- Every write checks the metadata first (magic, version, reserved bytes,
  big-endian CRC, legal slot states, at least one slot bootable). The tool
  keeps a copy of the sector and reads it back after the write.
- Exit status: 0 done or nothing to do. 1 refused, the sector is unchanged.
  2 I/O error, the original sector was verified. 3 state unknown.
- `--dry-run` and `--file PATH` (a 512-byte sector image) are for tests.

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
7. Run `uc-pxx-bootctl mark-successful --expect <slot> --token <build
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
repository. Up to `uc-pxx-boot-tools` 0.2.0 it has the sha256
`4de04b78b8a48a4cf4d79f22f18f2f69a6932a36398e4ba6ec0ac175483b3703` (LTS
only; its review gave GO in round 2). From 0.2.3 it is the flavor-aware tool
with the sha256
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

The marker stays until the next boot. The hook of this boot never marks
slot A again. The next boot marks A when it is healthy, because the token has
not changed when only `system_a` changed.

## The update rule

While slot A is "successful", a bad change to `system_a` has no automatic
fallback to slot B. This holds for a new `init`, `openrc`, `sshd` or hook
from `apk upgrade`, and for a rewrite of `system_a`. So every program that
changes `system_a` or `boot_a` must call `uc-pxx-arm-slot` first and must stop
when it fails:

- `tsx-autoupdate`, through the board hook `tsx_board_pre_update` in
  `board.sh`. The hook runs `uc-pxx-arm-slot`. `tsx-autoupdate` runs it after
  the check found packages and before `apk upgrade`. If the hook exits with a
  non-zero status, `tsx-autoupdate` does not install. It logs the status and
  keeps the packages pending. A check alone never calls the hook
- `uc-pxx-update-boot` (the scripts of the kernel package write nothing)
- the installer

### Kernel updates

`tsx-autoupdate` writes a new kernel into `boot_a` through the second board
hook, `tsx_board_post_update`. It runs after `apk upgrade` and before the
restart, and also after a failed `apk upgrade`. The hook only runs
`/usr/sbin/uc-pxx-post-update`. That script is in the package
`uc-pxx-boot-tools`, so one reviewed file holds the whole step. It writes
nothing itself. In this order it:

1. Checks the reviewed files: `sha256sum -c
   /usr/share/uc-pxx/boot-control.sha256`, and the sha256 of
   `uc-pxx-update-boot` must be the reviewed one (`TOOL_SHA`, from 0.2.3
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
   and exits with 0. So the step runs after every install and is safe to run
   again.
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
  of slot A, and U-Boot starts Android in slot B. The running system can
  still write `boot_a` again.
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
does not hold the kernel of the package.

The first upgrade to a `tsx-autoupdate` with this hook runs the old
`tsx-autoupdate`, which has no hook. So that upgrade writes no kernel. Install
the new `tsx-autoupdate` before a kernel update, or run `tsx-autoupdate
post-update` after it.

The installer runs on Android in slot B, where the eMMC has another device
name. `uc-pxx-bootctl` uses `/dev/mmcblk0`, so it does not work there. The
installer needs its own reviewed way to arm slot A.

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

While `uc-pxx-kernel-stable` is installed, an upgrade of it is a kernel
update for the restart rule of `tsx-autoupdate`, also with `KERNEL_FLAVOR`
`lts`: the step arms slot A, finds the LTS image in `boot_a`, writes nothing,
and the panel restarts into the same kernel.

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
cases). Give captured real sectors with `SECTORS=DIR` (files `*.bin`).

Two more tests use the binary. `kernel/tests/test-mkimage.sh` checks that the
embedded device tree has the token and that the header name equals it.
`rootfs/tests/test-mark-boot.sh` runs the hook and `uc-pxx-arm-slot` on a
sector file. Give it a program that runs on the host:

```
UC_PXX_BOOTCTL_RUN="qemu-aarch64-static ./uc-pxx-bootctl-aarch64" sh rootfs/tests/test-mark-boot.sh
```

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
- Every change to `system_a` or `boot_a` must arm slot A first.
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
  pre-update hook of tsx-autoupdate refuses and nothing is installed, and
  `uc-pxx-post-update` (by hand) ends with 1, nothing written.
