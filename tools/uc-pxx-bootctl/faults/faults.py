#!/usr/bin/env python3
"""Fault test of the device path of uc-pxx-bootctl (the eMMC reliable-write precondition and the write).
Host only, never on a unit. Build a host (x86-64, dynamic) uc-pxx-bootctl from the same source and the shim:
    gcc -O2 -Wall -Wextra -Werror -o bootctl-host tools/uc-pxx-bootctl/uc-pxx-bootctl.c
    gcc -O2 -Wall -Wextra -Werror -shared -fPIC -o shim.so tools/uc-pxx-bootctl/faults/shim.c -ldl
    python3 -I tools/uc-pxx-bootctl/faults/faults.py ./bootctl-host ./shim.so
The shim moves the fixed /sys and /dev paths into a made-up folder (no --file: the real device path runs),
injects faults and records the order of the calls. Each result is checked here with an independent decoder."""
import binascii, hashlib, os, subprocess, sys, tempfile

BIN, SHIM = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
AB_OFF = 49156 * 512
TOKEN = "ucpxx-abc123"
N = F = 0


def ok(cond, text):
    global N, F
    N += 1
    F += not cond
    print(("PASS " if cond else "FAIL ") + text)
    return cond


def sector(a, b):
    s = bytearray(512)
    s[:4] = b"\0AB0"
    s[4] = 1
    s[8:11], s[12:15] = bytes(a), bytes(b)
    s[28:32] = (binascii.crc32(bytes(s[:28])) & 0xffffffff).to_bytes(4, "big")
    s[100:104] = b"tail"   # U-Boot leftovers: must stay
    return bytes(s)


def valid(s):
    def legal(x):
        return x[0] <= 15 and x[1] <= 7 and x[3] == 0 and (x[1] == 0 if x[2] == 1 else x[2] == 0)

    def boot(x):
        return x[0] > 0 and (x[2] == 1 or x[1] > 0)
    return (s[:4] == b"\0AB0" and s[4] == 1 and s[6:8] == b"\0\0" and s[16:28] == bytes(12)
            and int.from_bytes(s[28:32], "big") == binascii.crc32(s[:28]) & 0xffffffff
            and legal(s[8:12]) and legal(s[12:16]) and (boot(s[8:12]) or boot(s[12:16])))


def after(s, cmd):
    n = bytearray(s)
    if cmd == "arm":
        n[8:11] = bytes([15, 7, 0])
    else:
        o = 8 if cmd == "a" else 12
        n[o + 1], n[o + 2] = 0, 1
    n[28:32] = (binascii.crc32(bytes(n[:28])) & 0xffffffff).to_bytes(4, "big")
    return bytes(n)


def bootimg(tok):
    h = bytearray(4096)
    h[:8] = b"ANDROID!"
    h[48:48 + len(tok)] = tok.encode()
    return bytes(h)


def world(d, sec, fua="1\n", wc="write back\n", csd=(0x14, 0x1f, 0x01)):
    def w(p, data, mode="w"):
        p = os.path.join(d, p)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        open(p, mode).write(data)
    c = "sysclass/mmcblk0"
    w(c + "/device/type", "MMC\n")
    w(c + "/queue/logical_block_size", "512\n")
    w(c + "/dev", "179:0\n")
    w(c + "/mmcblk0p5/uevent", "MAJOR=179\nMINOR=5\nDEVNAME=mmcblk0p5\nDEVTYPE=partition\nPARTN=5\nPARTNAME=misc\n")
    w(c + "/mmcblk0p5/start", "49152\n")
    for n, name in ((13, "boot_a"), (14, "boot_b")):
        w(c + f"/mmcblk0p{n}/uevent", f"PARTN={n}\nPARTNAME={name}\n")
        w(c + f"/mmcblk0p{n}/dev", f"179:{n}\n")
    w("sysblock/mmcblk0/queue/fua", fua)
    w("sysblock/mmcblk0/queue/write_cache", wc)
    os.makedirs(os.path.join(d, "devices/mmc_host/mmc0/mmc0:0001"))
    os.symlink("../../devices/mmc_host/mmc0/mmc0:0001", os.path.join(d, "sysblock/mmcblk0/device"))
    b = bytearray(512)
    b[166], b[167], b[222] = csd
    w("debug/mmc0/mmc0:0001/ext_csd", b.hex() + "\n")
    with open(os.path.join(d, "disk.img"), "wb") as f:
        f.truncate(AB_OFF + 512 + 4096)
        f.seek(AB_OFF - 512)
        f.write(b"\xa5" * 512 + sec + b"\x5a" * 512)
    w("boot_a.img", bootimg(TOKEN), "wb")
    w("boot_b.img", bootimg(TOKEN), "wb")
    w("kmsg", "")


def disk(d):
    data = open(os.path.join(d, "disk.img"), "rb").read()
    return data[AB_OFF:AB_OFF + 512], hashlib.sha256(data[:AB_OFF] + data[AB_OFF + 512:]).hexdigest()


CHECK = ("open /sys/block/mmcblk0/queue/fua", "open /sys/block/mmcblk0/queue/write_cache",
         "readlink /sys/block/mmcblk0/device", "open /sys/kernel/debug/mmc0/mmc0:0001/ext_csd")


def run(sec, args, env=None, **kw):
    with tempfile.TemporaryDirectory() as d:
        world(d, sec, **kw)
        _, rest0 = disk(d)
        e = {"PATH": "/usr/bin:/bin", "LD_PRELOAD": SHIM, "SHIM_ROOT": d}
        e.update(env or {})
        r = subprocess.run([BIN, *args], env=e, capture_output=True, text=True)
        s, rest = disk(d)
        tr = open(os.path.join(d, "trace")).read().splitlines() if os.path.exists(os.path.join(d, "trace")) else []
        return r.returncode, s, rest == rest0, r.stdout + r.stderr, tr


def order_ok(tr, wrote):
    """the check runs after the device checks and the sector read, and right before the write open; it is not
    read again after the write open"""
    idx = [i for i, l in enumerate(tr) if l.startswith(CHECK)]
    sysc = [i for i, l in enumerate(tr) if l.startswith("open /sys/class/block/")]
    rd = [i for i, l in enumerate(tr) if l.startswith("pread disk")]
    wo = [i for i, l in enumerate(tr) if l == "open /dev/mmcblk0 w"]
    if not idx or not rd or not sysc:
        return False
    if min(idx) < max(sysc) or min(idx) < rd[0]:
        return False
    if wrote:
        return bool(wo) and max(idx) < wo[0] and all(not l.startswith(("open /sys/", "readlink /sys/"))
                                                     for l in tr[max(idx) + 1:wo[0]])
    return not wo


T = TOKEN
CASES = {   # name: (sector, argv, cmd for after(), the other slot is a successful fallback)
    "mark b, A{14,0,1} B{15,7,0}": (sector((14, 0, 1), (15, 7, 0)), ["mark-successful", "--expect", "b", "--token", T], "b", True),
    "mark a, A{15,7,0} B{14,0,1}": (sector((15, 7, 0), (14, 0, 1)), ["mark-successful", "--expect", "a", "--token", T], "a", True),
    "arm a, A{15,0,1} B{14,0,1}": (sector((15, 0, 1), (14, 0, 1)), ["arm-trying", "--slot", "a"], "arm", True),
    "mark a, both trying A{15,6,0} B{14,7,0}": (sector((15, 6, 0), (14, 7, 0)), ["mark-successful", "--expect", "a", "--token", T], "a", False),
    "mark a, A{15,7,0} B disabled": (sector((15, 7, 0), (0, 0, 0)), ["mark-successful", "--expect", "a", "--token", T], "a", False),
    "mark b, A disabled B{15,7,0}": (sector((0, 0, 0), (15, 7, 0)), ["mark-successful", "--expect", "b", "--token", T], "b", False),
}

print("== G0: the precondition holds: the write, and the order of the calls ==")
for name, (s, argv, cmd, fb) in CASES.items():
    rc, got, rest, out, tr = run(s, argv)
    ok(rc == 0 and got == after(s, cmd) and valid(got) and rest and order_ok(tr, True)
       and "reliable write" not in out, f"{name}: written, verified, the check between the sector read and the write open")
rc, got, rest, out, tr = run(CASES["mark a, A{15,7,0} B{14,0,1}"][0], ["status"])
ok(rc == 0 and "libavb-would-boot: a" in out and not any(l.startswith(CHECK) for l in tr), "status: no reliable-write reads")

print("== G1: a value that cannot be read (every try): arm and a mark with a fallback refuse, nothing written; "
      "a mark without a fallback marks with the warning ==")
FAULTS = {
    "open queue/fua": {"SHIM_FAIL_OPEN": "queue/fua"},
    "read queue/fua": {"SHIM_FAIL_READ": "queue/fua"},
    "open queue/write_cache": {"SHIM_FAIL_OPEN": "write_cache"},
    "read queue/write_cache": {"SHIM_FAIL_READ": "write_cache"},
    "readlink device": {"SHIM_FAIL_READLINK": "mmcblk0/device"},
    "open ext_csd": {"SHIM_FAIL_OPEN": "ext_csd"},
    "read ext_csd": {"SHIM_FAIL_READ": "ext_csd"},
}
for fname, env in FAULTS.items():
    for name, (s, argv, cmd, fb) in CASES.items():
        rc, got, rest, out, tr = run(s, argv, env)
        tries = sum(1 for l in tr if l.startswith(CHECK[0]))
        if fb:
            ok(rc == 1 and got == s and rest and order_ok(tr, False) and tries == 3
               and "refusing: eMMC reliable write not confirmed" in out, f"{fname} fails, {name}: refused, nothing written (3 tries)")
        else:
            ok(rc == 0 and got == after(s, cmd) and rest and order_ok(tr, True) and tries == 3
               and "WARNING: eMMC reliable write not confirmed" in out, f"{fname} fails, {name}: marked anyway, warning")
        rc, got, rest, out, tr = run(s, argv + ["--dry-run"], env)
        ok(got == s and rest and not any(l == "open /dev/mmcblk0 w" for l in tr) and rc == (1 if fb else 0),
           f"{fname} fails, {name} --dry-run: rc {rc}, nothing written")
    rc, got, rest, out, tr = run(CASES["arm a, A{15,0,1} B{14,0,1}"][0], ["status"], env)
    ok(rc == 0 and got == CASES["arm a, A{15,0,1} B{14,0,1}"][0], f"{fname} fails: status unchanged (rc 0)")

print("== G2: a value that cannot be read once or twice (a transient): the next try reads it, the write goes on ==")
for fname, env in FAULTS.items():
    for n in (1, 2, 3):
        e = {k: v + f":{n}" for k, v in env.items()}
        s, argv, cmd, fb = CASES["mark a, A{15,7,0} B{14,0,1}"]
        rc, got, rest, out, tr = run(s, argv, e)
        if n < 3:
            ok(rc == 0 and got == after(s, cmd) and order_ok(tr, True), f"{fname} fails {n}x: marked on try {n + 1}")
        else:
            ok(rc == 1 and got == s, f"{fname} fails {n}x (every try): refused")

print("== G3: a wrong value (each value of the rule), the device path ==")
WRONG = {"fua 0": dict(fua="0\n"), "write through": dict(wc="write through\n"), "EN_REL_WR off": dict(csd=(0x10, 0x1f, 1)),
         "WR_REL_SET 0x0f": dict(csd=(0x14, 0x0f, 1)), "REL_WR_SEC_C 0": dict(csd=(0x14, 0x1f, 0))}
for wname, kw in WRONG.items():
    for name, (s, argv, cmd, fb) in CASES.items():
        rc, got, rest, out, tr = run(s, argv, **kw)
        want = (rc == 1 and got == s) if fb else (rc == 0 and got == after(s, cmd))
        ok(want and rest and order_ok(tr, not fb), f"{wname}, {name}: {'refused' if fb else 'marked anyway'}")

print("== G4: a value that changes between the check and the write (write_cache set to write through when the "
      "disk is opened for writing) ==")
for name, (s, argv, cmd, fb) in list(CASES.items())[:3]:
    rc, got, rest, out, tr = run(s, argv, {"SHIM_CHANGE_ON_WOPEN": "sysblock/mmcblk0/queue/write_cache=write through\n"})
    reread = any(l.startswith(CHECK) for l in tr[next(i for i, l in enumerate(tr) if l == "open /dev/mmcblk0 w"):])
    ok(rc == 0 and got == after(s, cmd) and not reread,
       f"{name}: written (the tool cannot see a change after its last read; no re-read after the write open)")

print("== G5: a write error after the check (the precondition holds) ==")
for name, (s, argv, cmd, fb) in list(CASES.items())[:3]:
    new = after(s, cmd)
    for mode, want in (("eio", "old2"), ("torn:13", "old2"), ("torn:0", "old2"), ("corrupt", "old2")):
        rc, got, rest, out, tr = run(s, argv, {"SHIM_PWRITE": mode})
        ok(rc == 2 and got == s and rest, f"{name}, pwrite {mode}: rc 2, the original sector on disk (restored)")
    rc, got, rest, out, tr = run(s, argv, {"SHIM_FSYNC_EIO": "1"})
    ok(rc == 0 and got == new, f"{name}, fsync EIO (data written): rc 0, the new sector (proved by read-back)")
    rc, got, rest, out, tr = run(s, argv, {"SHIM_READBACK_EIO": "2"})
    ok(rc == 0 and got == new, f"{name}, read-back EIO x2: retried, rc 0")
    rc, got, rest, out, tr = run(s, argv, {"SHIM_READBACK_EIO": "100"})
    ok(rc == 3 and "DO NOT REBOOT" in out, f"{name}, every read-back fails: rc 3 (state unknown, do not reboot)")
    torn = []
    for k in (1, 8, 9, 10, 11, 13, 14, 15, 28, 29, 30, 31, 32, 300, 511):
        rc, got, rest, out, tr = run(s, argv, {"SHIM_PWRITE": f"die:{k}"})
        torn.append((k, got == s, got == new, valid(got)))
        if not (rc == -9 or rc == 9) or not rest:
            ok(False, f"{name}, killed after {k} bytes: rc {rc}")
    rc, got, rest, out, tr = run(s, argv, {"SHIM_PWRITE": "die:0"})
    ok(got == s, f"{name}, killed before the first byte: the old sector")
    rc, got, rest, out, tr = run(s, argv, {"SHIM_PWRITE": "die:512"})
    ok(got == new and valid(got), f"{name}, killed after the 512th byte: the new sector")
    mid = [t for t in torn if not t[1] and not t[2]]
    ok(all(not t[3] for t in mid), f"{name}, killed in the middle (a non-atomic medium): {len(mid)} torn sectors, "
       f"0 valid (each has a bad CRC = no bootable slot, RULES hard rule 1); old/new at k = "
       f"{[t[0] for t in torn if t[1] or t[2]]}")

print("== G6: the test stand-ins without --file are refused before any device access ==")
for args in (["status", "--sysfs-root", "/tmp"], ["mark-successful", "--expect", "a", "--token", T, "--sysfs-root", "/tmp"],
             ["arm-trying", "--slot", "a", "--boot-file", "/tmp/x"], ["mark-successful", "--expect", "a", "--token", T, "--boot-file", "/tmp/x"]):
    rc, got, rest, out, tr = run(CASES["mark a, A{15,7,0} B{14,0,1}"][0], args)
    ok(rc == 1 and got == CASES["mark a, A{15,7,0} B{14,0,1}"][0] and not tr and "only with --file" in out,
       f"{' '.join(args[:1] + args[-2:-1])} without --file: rc 1, no open at all")

print(f"\n{N} checks, {F} failed")
print("RESULT:", "ALL PASS" if not F else f"{F} FAILURES")
sys.exit(1 if F else 0)
