#!/usr/bin/env python3
"""Torn-sector count for uc-pxx-bootctl (host only). For every pair of legal slot values (priority 0..15 x
{trying with tries 0..7, successful}), it runs the tool (a host build, --file mode) for mark-successful --expect a,
--expect b and arm-trying --slot a, takes each sector the tool writes, and builds every torn sector: the old sector
with any non-empty proper subset of the changed bytes taken from the new one (this covers every prefix and every
other byte-level tear of the one 512-byte write). It counts the torn sectors that are valid (magic, version,
reserved, CRC32 big-endian, legal slots) and bootable. Usage: torn.py HOST_BINARY"""
import binascii, itertools, os, subprocess, sys, tempfile

BIN = os.path.abspath(sys.argv[1])
TOKEN = "ucpxx-abc123"


def legal(x):
    return x[0] <= 15 and x[1] <= 7 and x[3] == 0 and (x[1] == 0 if x[2] == 1 else x[2] == 0)


def boot(x):
    return x[0] > 0 and (x[2] == 1 or x[1] > 0)


def crc_ok(s):
    return int.from_bytes(s[28:32], "big") == binascii.crc32(bytes(s[:28])) & 0xffffffff


def valid(s):
    return (s[:4] == b"\0AB0" and s[4] == 1 and s[6:8] == b"\0\0" and s[16:28] == bytes(12) and crc_ok(s)
            and legal(s[8:12]) and legal(s[12:16]))


def sector(a, b):
    s = bytearray(512)
    s[:4] = b"\0AB0"
    s[4] = 1
    s[8:11], s[12:15] = bytes(a), bytes(b)
    s[28:32] = (binascii.crc32(bytes(s[:28])) & 0xffffffff).to_bytes(4, "big")
    return bytes(s)


slots = [(p, t, 0) for p in range(16) for t in range(8)] + [(p, 0, 1) for p in range(16)]
hdr = bytearray(4096)
hdr[:8] = b"ANDROID!"
hdr[48:48 + len(TOKEN)] = TOKEN.encode()
stats = {"states": 0, "writes": 0, "torn": 0, "torn valid": 0, "torn bootable": 0, "torn good magic, bad CRC": 0,
         "old or new not valid and bootable": 0}
per = {"a": 0, "b": 0, "arm": 0}
with tempfile.TemporaryDirectory() as d:
    sp, bp = os.path.join(d, "s.bin"), os.path.join(d, "boot.img")
    open(bp, "wb").write(bytes(hdr))
    for a, b in itertools.product(slots, slots):
        s = sector(a, b)
        stats["states"] += 1
        for cmd, argv in (("a", ["mark-successful", "--expect", "a", "--token", TOKEN]),
                          ("b", ["mark-successful", "--expect", "b", "--token", TOKEN]),
                          ("arm", ["arm-trying", "--slot", "a"])):
            open(sp, "wb").write(s)
            r = subprocess.run([BIN, *argv, "--file", sp, "--boot-file", bp], capture_output=True)
            n = open(sp, "rb").read()
            if n == s:
                continue
            stats["writes"] += 1
            per[cmd] += 1
            boot_ok = lambda x: valid(x) and (boot(x[8:12]) or boot(x[12:16]))
            if r.returncode != 0 or not boot_ok(s) or not boot_ok(n):
                stats["old or new not valid and bootable"] += 1
            diff = [i for i in range(512) if s[i] != n[i]]
            for k in range(1, len(diff)):
                for sub in itertools.combinations(diff, k):
                    t = bytearray(s)
                    for i in sub:
                        t[i] = n[i]
                    stats["torn"] += 1
                    stats["torn valid"] += valid(t)
                    stats["torn bootable"] += valid(t) and (boot(t[8:12]) or boot(t[12:16]))
                    stats["torn good magic, bad CRC"] += t[:4] == b"\0AB0" and not crc_ok(t)
print("writes by command:", per)
for k, v in stats.items():
    print(f"{k}: {v}")
good = stats["torn valid"] == 0 and stats["torn bootable"] == 0 and stats["old or new not valid and bootable"] == 0
print("RESULT:", "as predicted (every torn sector has a bad CRC; old and new are valid and bootable)" if good else "UNEXPECTED")
sys.exit(0 if good else 1)
