#!/usr/bin/env python3
"""Test uc-pxx-bootctl against captured real AvbABData sectors (optional) plus synthetic bad cases.
Each output is checked independently here (not by the tool's own logic). The eMMC reliable-write
precondition runs against made-up /sys folders (--sysfs-root, test only, with --file).
Usage: test.py <binary> [sector-dir...]
The folders hold files *.bin with a real sector at offset 0 or 2048. Without folders only the synthetic cases run.
Runs the binary directly; for aarch64 pass a qemu wrapper. Run heavy (qemu) runs on the build host."""
import binascii, glob, os, subprocess, sys, tempfile

BIN = sys.argv[1]
ROOTS = sys.argv[2:]
TOKEN = "ucpxx-abc123"


def crc_ok(b):
    return int.from_bytes(b[28:32], "big") == binascii.crc32(b[:28]) & 0xffffffff


def legal(s):
    p, t, ok, r = s
    if p > 15 or t > 7 or r:
        return False
    return t == 0 if ok == 1 else ok == 0


def bootable(s):
    return s[0] > 0 and (s[2] == 1 or s[1] > 0)


def valid(b):
    A, B = b[8:12], b[12:16]
    return (b[:4] == b"\0AB0" and b[4] == 1 and b[6:8] == b"\0\0" and b[16:28] == bytes(12)
            and crc_ok(b) and legal(A) and legal(B) and (bootable(A) or bootable(B)))


def pick(b):  # libavb: highest priority among bootable slots, A on tie
    a, bb = bootable(b[8:12]), bootable(b[12:16])
    if a and bb:
        return 1 if b[12] > b[8] else 0
    return 0 if a else 1 if bb else -1


def bootimg(name):
    h = bytearray(4096)
    h[:8] = b"ANDROID!"
    h[48:48 + len(name)] = name.encode()
    return bytes(h)


SYSROOT = None   # a made-up /sys for the reliable-write precondition (--sysfs-root); None = the check is skipped


def run(sector, *args, boot=None):
    with tempfile.TemporaryDirectory() as d:
        p = os.path.join(d, "s.bin")
        open(p, "wb").write(sector)
        extra = []
        if boot is not None:
            bp = os.path.join(d, "boot.img")
            open(bp, "wb").write(boot)
            extra = ["--boot-file", bp]
        if SYSROOT is not None:
            extra += ["--sysfs-root", SYSROOT]
        r = subprocess.run([BIN, *args, "--file", p, *extra], capture_output=True, text=True)
        return r.returncode, open(p, "rb").read(), r.stderr.strip()


def only_changed(before, after, allowed):
    return all(i in allowed for i in range(512) if before[i] != after[i])


def expect_mark(before, rc, after, token_ok=True):
    A = before[8:12]
    if not valid(before) or pick(before) != 0 or not bootable(A):
        return rc == 1 and after == before, "refuse, untouched (invalid / libavb would not boot A / A unbootable)"
    if A[2] == 1:
        return rc == 0 and after == before, "already successful: no change"
    if not token_ok:
        return rc == 1 and after == before, "token mismatch: refuse, untouched"
    good = (rc == 0 and valid(after) and after[8:12] == bytes([A[0], 0, 1, 0])
            and after[12:16] == before[12:16] and only_changed(before, after, (9, 10, 28, 29, 30, 31)))
    return good, "A->{prio,0,1,0}, B untouched, only bytes 9,10,28-31 changed"


def expect_arm(before, rc, after):
    B = before[12:16]
    if not valid(before) or not (B[2] == 1 and B[1] == 0 and 1 <= B[0] <= 14):
        return rc == 1 and after == before, "refuse, untouched (invalid / B not a successful fallback)"
    if before[8:11] == bytes([15, 7, 0]):
        return rc == 0 and after == before, "already armed: no change"
    good = (rc == 0 and valid(after) and after[8:12] == bytes([15, 7, 0, 0]) and after[12:16] == B
            and pick(after) == 0 and only_changed(before, after, (8, 9, 10, 28, 29, 30, 31)))
    return good, "A->{15,7,0}, B untouched, A boots next"


fails = 0
seen, files = set(), []
for r in ROOTS:
    for f in sorted(glob.glob(os.path.join(r, "**", "*.bin"), recursive=True)):
        d = open(f, "rb").read()
        for off in (0, 2048):
            s = d[off:off + 512]
            if len(s) == 512 and s[:4] == b"\0AB0" and s not in seen:
                seen.add(s)
                files.append((f + ("@2048" if off else ""), s))
print(f"{len(files)} distinct real sectors")


def check(name, s):
    global fails
    good_boot = bootimg(TOKEN)
    rc, after, err = run(s, "mark-successful", "--expect", "a", "--token", TOKEN, boot=good_boot)
    ok, rule = expect_mark(s, rc, after)
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} mark  {name:38s} A{tuple(s[8:11])} B{tuple(s[12:15])} rc={rc} -> "
          f"A{tuple(after[8:11])} B{tuple(after[12:15])}  [{rule}]")
    if not ok:
        print("     stderr:", err)
    rc, after, err = run(s, "mark-successful", "--expect", "a", "--token", TOKEN, boot=bootimg("ucpxx-other"))
    ok, rule = expect_mark(s, rc, after, token_ok=False)
    fails += not ok
    if not ok:
        print(f"FAIL mark-wrong-token {name}: rc={rc} [{rule}] {err}")
    rc, after, err = run(s, "mark-successful", "--expect", "a", boot=good_boot)   # no --token
    ok = after == s and (rc == 1 or (rc == 0 and s[10] == 1 and valid(s) and pick(s) == 0))
    fails += not ok
    if not ok:
        print(f"FAIL mark-no-token {name}: rc={rc} {err}")
    rc, after, err = run(s, "arm-trying", "--slot", "a")
    ok, rule = expect_arm(s, rc, after)
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} arm   {name:38s} A{tuple(s[8:11])} B{tuple(s[12:15])} rc={rc} -> "
          f"A{tuple(after[8:11])} B{tuple(after[12:15])}  [{rule}]")
    if not ok:
        print("     stderr:", err)
    for args in (["mark-successful", "--expect", "a", "--token", TOKEN, "--dry-run"],
                 ["arm-trying", "--slot", "a", "--dry-run"], ["status"]):
        rc, after, _ = run(s, *args, boot=good_boot)
        if after != s:
            print(f"FAIL {args[0]} dry-run/status modified {name}"); fails += 1


for f, s in files:
    check(os.path.basename(f), s)

base = next((s for f, s in files if s[8:12] == bytes([15, 7, 0, 0]) and s[12:16] == bytes([14, 0, 1, 0])), None)
if base is None:   # no captured sector given: build the A-trying {15,7,0} / B-successful {14,0,1} base
    base = bytearray(512)
    base[:4] = b"\0AB0"
    base[4] = 1
    base[8:12] = bytes([15, 7, 0, 0])
    base[12:16] = bytes([14, 0, 1, 0])
    base[28:32] = (binascii.crc32(bytes(base[:28])) & 0xffffffff).to_bytes(4, "big")
    base = bytes(base)


def mk(**slots):
    b = bytearray(base)
    for k, v in slots.items():
        o = 8 if k == "A" else 12 if k == "B" else int(k[1:])
        if isinstance(v, int):
            b[o] = v
        else:
            b[o:o + len(v)] = bytes(v)
    b[28:32] = (binascii.crc32(bytes(b[:28])) & 0xffffffff).to_bytes(4, "big")
    return bytes(b)


le = base[:28] + (binascii.crc32(base[:28]) & 0xffffffff).to_bytes(4, "little") + base[32:]
synth = {
    "LE crc": le,
    "bad magic": mk(o1=ord("X")),
    "version 2": mk(o4=2),
    "reserved 20 set": mk(o20=1),
    "A succ1 tries1 (brick state)": mk(A=[15, 1, 1, 0]),
    "B succ1 tries1 (brick state)": mk(B=[14, 1, 1, 0]),
    "B higher prio": mk(A=[14, 7, 0, 0], B=[15, 0, 1, 0]),
    "A prio 0 tries 3": mk(A=[0, 3, 0, 0]),
    "no bootable slot": mk(A=[15, 0, 0, 0], B=[14, 0, 0, 0]),
    "A tries 8": mk(A=[15, 8, 0, 0]),
    "A slot reserved byte": mk(A=[15, 7, 0, 1]),
    "tie 15/15 A trying": mk(B=[15, 0, 1, 0]),
    "A exhausted {15,0,0} (R1: refuse)": mk(A=[15, 0, 0, 0]),
    "A exhausted, tie B 15 succ (R1)": mk(A=[15, 0, 0, 0], B=[15, 0, 1, 0]),
    "A trying 5": mk(A=[15, 5, 0, 0]),
    "A trying 1": mk(A=[15, 1, 0, 0]),
    "A already successful": mk(A=[15, 0, 1, 0]),
    "A retired, B succ (arm ok)": mk(A=[0, 0, 0, 0]),
    "B trying (arm refuse)": mk(A=[15, 0, 1, 0], B=[14, 3, 0, 0]),
    "B prio 15 succ (arm refuse)": mk(A=[14, 0, 1, 0], B=[15, 0, 1, 0]),
    "B unbootable (arm refuse)": mk(A=[15, 0, 1, 0], B=[0, 0, 0, 0]),
}
for name, s in synth.items():
    check("synthetic: " + name, s)

for args, label in ((["mark-successful", "--expect", "b", "--token", TOKEN], "--expect b on A-trying"),
                    (["mark-successful", "--token", TOKEN], "missing --expect"),
                    (["arm-trying", "--slot", "b"], "arm --slot b"),
                    (["arm-trying"], "arm without --slot"),
                    (["bogus"], "unknown command")):
    rc, after, _ = run(base, *args, boot=bootimg(TOKEN))
    ok = rc == 1 and after == base
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} refuse: {label}")

# token edge cases: not an Android image, token too long, empty token
for boot, tok, label in ((bytes(4096), TOKEN, "boot file not ANDROID!"),
                         (bootimg(TOKEN), "x" * 16, "token 16 chars (too long)"),
                         (bootimg(""), "", "empty token")):
    rc, after, _ = run(base, "mark-successful", "--expect", "a", "--token", tok, boot=boot)
    ok = rc == 1 and after == base
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} token: {label}")

# --expect b (the both-slot build, MAINLINE-STEP2-DESIGN §10 L4): the same rules with the slots swapped,
# and the token is compared with the stand-in of boot_b. Checked here by an independent model.
def expect_mark_b(before, rc, after, token_ok=True):
    B = before[12:16]
    if not valid(before) or pick(before) != 1 or not bootable(B):
        return rc == 1 and after == before, "refuse, untouched (invalid / libavb would not boot B / B unbootable)"
    if B[2] == 1:
        return rc == 0 and after == before, "already successful: no change"
    if not token_ok:
        return rc == 1 and after == before, "token mismatch: refuse, untouched"
    good = (rc == 0 and valid(after) and after[12:16] == bytes([B[0], 0, 1, 0])
            and after[8:12] == before[8:12] and only_changed(before, after, (13, 14, 28, 29, 30, 31)))
    return good, "B->{prio,0,1,0}, A untouched, only bytes 13,14,28-31 changed"


synth_b = dict(synth)
synth_b.update({
    "B trying 7, A successful 14 (step 2 first boot of B)": mk(A=[14, 0, 1, 0], B=[15, 7, 0, 0]),
    "B trying 1, A successful 14": mk(A=[14, 0, 1, 0], B=[15, 1, 0, 0]),
    "B successful 15, A successful 14": mk(A=[14, 0, 1, 0], B=[15, 0, 1, 0]),
    "B trying 14 below A successful 15": mk(A=[15, 0, 1, 0], B=[14, 7, 0, 0]),
    "B trying 15, A retired": mk(A=[0, 0, 0, 0], B=[15, 7, 0, 0]),
    "B trying tie 15/15": mk(A=[15, 0, 1, 0], B=[15, 7, 0, 0]),
    "B exhausted {15,0,0}, A successful 14": mk(A=[14, 0, 1, 0], B=[15, 0, 0, 0]),
})
for name, s in list(synth_b.items()) + [(os.path.basename(f), s) for f, s in files]:
    for boot, tok_ok in ((bootimg(TOKEN), True), (bootimg("ucpxx-other"), False)):
        rc, after, err = run(s, "mark-successful", "--expect", "b", "--token", TOKEN, boot=boot)
        ok, rule = expect_mark_b(s, rc, after, token_ok=tok_ok)
        fails += not ok
        print(f"{'PASS' if ok else 'FAIL'} markb {name:38s} token {'ok ' if tok_ok else 'bad'} A{tuple(s[8:11])} "
              f"B{tuple(s[12:15])} rc={rc} -> A{tuple(after[8:11])} B{tuple(after[12:15])}  [{rule}]")
        if not ok:
            print("     stderr:", err)
    rc, after, _ = run(s, "mark-successful", "--expect", "b", boot=bootimg(TOKEN))   # no --token
    ok = after == s and (rc == 1 or (rc == 0 and s[14] == 1 and valid(s) and pick(s) == 1))
    fails += not ok
    if not ok:
        print(f"FAIL markb-no-token {name}: rc={rc}")
    rc, after, _ = run(s, "mark-successful", "--expect", "b", "--token", TOKEN, "--dry-run", boot=bootimg(TOKEN))
    if after != s:
        print(f"FAIL markb dry-run modified {name}"); fails += 1

# ---- the eMMC reliable-write precondition (owner 2026-11-20), through --sysfs-root ----
# A made-up /sys: queue/fua, queue/write_cache, the card link and the debugfs EXT_CSD of units 2 and 4.
def mkroot(d, fua="1\n", wc="write back\n", csd=(0x14, 0x1f, 0x01), text=None, link="../../../mmc0:0001",
           host="mmc0", card="mmc0:0001"):
    q = os.path.join(d, "sys/block/mmcblk0/queue")
    os.makedirs(q)
    if fua is not None:
        open(os.path.join(q, "fua"), "w").write(fua)
    if wc is not None:
        open(os.path.join(q, "write_cache"), "w").write(wc)
    if link is not None:
        os.symlink(link, os.path.join(d, "sys/block/mmcblk0/device"))
    x = os.path.join(d, "sys/kernel/debug", host, card)
    os.makedirs(x)
    if text is None and csd is not None:
        b = bytearray(512)
        b[166], b[167], b[222] = csd
        text = b.hex() + "\n"
    if text is not None:
        open(os.path.join(x, "ext_csd"), "w").write(text)
    return d


_g = bytearray(512)
_g[166], _g[167], _g[222] = 0x14, 0x1f, 0x01
GOOD_CSD = _g.hex() + "\n"   # the EXT_CSD text of units 2 and 4 (the bytes of the rule)


def fallback(s):  # a successful fallback: priority > 0 and successful
    return s[0] > 0 and s[2] == 1


tmp = tempfile.TemporaryDirectory()
good_root = mkroot(os.path.join(tmp.name, "good"))

# 1. the precondition holds: every check above gives the same result as without it
print("\n== --sysfs-root, the precondition holds (units 2 and 4): the same results as without the check ==")
SYSROOT = good_root
before = fails
for name, s in synth.items():
    check("relwrite ok: " + name, s)
for name, s in synth_b.items():
    rc, after, err = run(s, "mark-successful", "--expect", "b", "--token", TOKEN, boot=bootimg(TOKEN))
    ok, rule = expect_mark_b(s, rc, after)
    fails += not ok
    if not ok:
        print(f"FAIL relwrite ok markb {name}: rc={rc} [{rule}] {err}")
for csd, label in (((0x15, 0x1f, 0x01), "WR_REL_PARAM 0x15"), ((0x04, 0x1f, 0x01), "WR_REL_PARAM 0x04"),
                   ((0xff, 0x1f, 0x01), "WR_REL_PARAM 0xff")):
    SYSROOT = mkroot(os.path.join(tmp.name, "ok-%02x" % csd[0]), csd=csd)
    rc, after, err = run(base, "mark-successful", "--expect", "a", "--token", TOKEN, boot=bootimg(TOKEN))
    ok, rule = expect_mark(base, rc, after)
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} relwrite ok: {label} (EN_REL_WR set with other bits): marks")
upper = bytearray(512)
upper[166], upper[167], upper[222] = 0x14, 0x1f, 0x01
upper[0] = 0xab
SYSROOT = mkroot(os.path.join(tmp.name, "upper"), text=upper.hex().upper() + "\n")
rc, after, err = run(mk(A=[15, 0, 1, 0]), "arm-trying", "--slot", "a")
ok = rc == 0 and after[8:11] == bytes([15, 7, 0])
fails += not ok
print(f"{'PASS' if ok else 'FAIL'} relwrite ok: EXT_CSD in upper-case hex: arms")
print(f"{'PASS' if fails == before else 'FAIL'} the precondition holds: all results as without --sysfs-root")

# 2. the precondition fails: each refusal; arm never writes; mark writes only when the other slot is not a
#    successful fallback (then it marks as before, with the warning); dry runs never write; status is unchanged.
bad_roots = {
    "queue/fua 0": dict(fua="0\n"),
    "queue/fua missing": dict(fua=None),
    "queue/fua empty": dict(fua=""),
    "queue/fua '1 1'": dict(fua="1 1\n"),
    "write_cache write through": dict(wc="write through\n"),
    "write_cache missing": dict(wc=None),
    "write_cache 'write back ' (trailing space)": dict(wc="write back \n"),
    "no card link": dict(link=None),
    "card link to mmcblk0 (not mmcN:RCA)": dict(link="../../mmcblk0", card="mmcblk0"),
    "card link to mmc0: (no RCA)": dict(link="../../../mmc0:", card="mmc0:"),
    "card link to mmc0:00g1 (not hex)": dict(link="../../../mmc0:00g1", card="mmc0:00g1"),
    "card link of 269 characters (cut by the read)": dict(link="./" * 130 + "mmc0:0001"),
    "EXT_CSD under another host (mmc1)": dict(host="mmc1"),
    "no EXT_CSD file (debugfs not mounted)": dict(csd=None),
    # each malformed text holds the good values of bytes 166, 167 and 222, so only the format check refuses it
    "EXT_CSD not hex": dict(text="zz" * 512 + "\n"),
    "EXT_CSD with one non-hex digit (byte 0)": dict(text="z" + GOOD_CSD[1:]),
    "EXT_CSD with one non-hex digit (byte 511)": dict(text=GOOD_CSD[:1023] + "g\n"),
    "EXT_CSD 1022 hex digits": dict(text=GOOD_CSD[:1022] + "\n"),
    "EXT_CSD 1026 hex digits": dict(text=GOOD_CSD[:1024] + "00\n"),
    "EXT_CSD without the newline": dict(text=GOOD_CSD[:1024]),
    "EXT_CSD with a second newline": dict(text=GOOD_CSD + "\n"),
    "EXT_CSD with a space for the newline": dict(text=GOOD_CSD[:1024] + " "),
    "EXT_CSD empty": dict(text=""),
    "EN_REL_WR off (WR_REL_PARAM 0x10)": dict(csd=(0x10, 0x1f, 0x01)),
    "EN_REL_WR off (WR_REL_PARAM 0x00)": dict(csd=(0x00, 0x1f, 0x01)),
    "WR_REL_SET 0x0f": dict(csd=(0x14, 0x0f, 0x01)),
    "WR_REL_SET 0x00": dict(csd=(0x14, 0x00, 0x01)),
    "WR_REL_SET 0x3f": dict(csd=(0x14, 0x3f, 0x01)),
    "REL_WR_SEC_C 0": dict(csd=(0x14, 0x1f, 0x00)),
    "REL_WR_SEC_C 2": dict(csd=(0x14, 0x1f, 0x02)),
}
# the states that would be written (by the model above): mark a, mark b, arm; and some refusals and no-ops
states = dict(synth_b)
states.update({
    "both trying A15/B14 (a libavb reset), mark a": mk(A=[15, 6, 0, 0], B=[14, 7, 0, 0]),
    "A trying, B disabled {0,0,0}": mk(A=[15, 7, 0, 0], B=[0, 0, 0, 0]),
    "A trying, B successful prio 0 {0,0,1}": mk(A=[15, 7, 0, 0], B=[0, 0, 1, 0]),
    "B trying, A disabled": mk(A=[0, 0, 0, 0], B=[15, 7, 0, 0]),
    "B trying, A trying 14": mk(A=[14, 7, 0, 0], B=[15, 3, 0, 0]),
    "B trying, A successful prio 0": mk(A=[0, 0, 1, 0], B=[15, 7, 0, 0]),
})
print("\n== --sysfs-root, the precondition fails: refused (arm; mark with a successful fallback) or marked anyway "
      "(mark without one) ==")
counts = {"refused": 0, "marked anyway": 0, "not reached": 0}
for label, kw in bad_roots.items():
    SYSROOT = mkroot(os.path.join(tmp.name, "bad-%d" % len(os.listdir(tmp.name))), **kw)
    bad = 0
    for name, s in states.items():
        for slot, model, other in (("a", expect_mark, s[12:16]), ("b", expect_mark_b, s[8:12])):
            # would the mark write without the check (the model above)
            would_write = (valid(s) and pick(s) == "ab".index(slot) and bootable(s[8 + 4 * "ab".index(slot):])
                           and s[8 + 4 * "ab".index(slot) + 2] == 0)
            rc, after, err = run(s, "mark-successful", "--expect", slot, "--token", TOKEN, boot=bootimg(TOKEN))
            if would_write and fallback(other):
                ok = rc == 1 and after == s and "reliable write not confirmed" in err
                counts["refused"] += ok
            elif would_write:
                ok, _ = model(s, rc, after)
                ok = ok and "WARNING: eMMC reliable write not confirmed" in err
                counts["marked anyway"] += ok
            else:
                ok, _ = model(s, rc, after)
                ok = ok and "reliable write" not in err
                counts["not reached"] += ok
            if not ok:
                bad += 1
                print(f"FAIL [{label}] mark {slot} {name}: rc={rc} {err}")
            rc, after, err = run(s, "mark-successful", "--expect", slot, "--token", TOKEN, "--dry-run",
                                 boot=bootimg(TOKEN))
            if after != s or (would_write and fallback(other) and rc != 1):
                bad += 1
                print(f"FAIL [{label}] mark {slot} --dry-run {name}: rc={rc} changed={after != s}")
        would_arm = valid(s) and fallback(s[12:16]) and s[12] <= 14 and s[8:11] != bytes([15, 7, 0])
        rc, after, err = run(s, "arm-trying", "--slot", "a")
        if would_arm:
            ok = rc == 1 and after == s and "reliable write not confirmed" in err
            counts["refused"] += ok
        else:
            ok, _ = expect_arm(s, rc, after)
            counts["not reached"] += ok
        if not ok:
            bad += 1
            print(f"FAIL [{label}] arm {name}: rc={rc} {err}")
        rc, after, err = run(s, "arm-trying", "--slot", "a", "--dry-run")
        if after != s or (would_arm and rc != 1):
            bad += 1
            print(f"FAIL [{label}] arm --dry-run {name}: rc={rc}")
        rc, after, out = run(s, "status")
        if after != s or "reliable write" in out or (rc != 0) != (not valid(s)):
            bad += 1
            print(f"FAIL [{label}] status {name}: rc={rc}")
    fails += bad
    print(f"{'PASS' if not bad else 'FAIL'} refusal: {label}")
print(f"     runs by outcome: {counts}")

# 3. the test stand-ins are refused without --file (before any device access; status and dry runs only)
SYSROOT = None
for args, label in ((["status", "--sysfs-root", good_root], "--sysfs-root without --file (status)"),
                    (["mark-successful", "--expect", "a", "--token", TOKEN, "--dry-run", "--sysfs-root", good_root],
                     "--sysfs-root without --file (mark, dry run)"),
                    (["status", "--boot-file", "/nonexistent"], "--boot-file without --file (status)"),
                    (["mark-successful", "--expect", "a", "--token", TOKEN, "--dry-run", "--boot-file", "/nonexistent"],
                     "--boot-file without --file (mark, dry run; review N-2)")):
    r = subprocess.run([BIN, *args], capture_output=True, text=True)
    ok = r.returncode == 1 and "only with --file" in r.stderr and not r.stdout
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} refuse: {label}")
tmp.cleanup()

print("\nRESULT:", "ALL PASS" if not fails else f"{fails} FAILURES")
sys.exit(1 if fails else 0)
