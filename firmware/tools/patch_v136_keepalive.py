#!/usr/bin/env python3
"""V136: relax the second keep-alive limit (applied on top of V135).

The heartbeat watchdog (0x1000a5ae..) uses two limits: 5 s normally
(0x1000a5c8, raised to 60 s in V135) and 15 s while audio is active
(0x1000a632: c.lui a5,4 / addi a5,a5,-0x568 = 15000). With only the first
raised, an upload was cancelled 16 s after the app's last ping. This raises
the second to 60 s too, so the app can ping every 20 s at all times.

Also bumps the reported firmware version 135 -> 136 (0x10006a58).

Usage: patch_v136_keepalive.py <unpacked V135 dir> <output dir>
  (output dir must already contain the updater_*.bin files)
"""
import struct
import sys

from capstone import CS_ARCH_RISCV, CS_MODE_RISCV32, CS_MODE_RISCVC, Cs

BASE = 0x10000000
APP_OFF = 0x2400
WATCHDOG_MS = 60 * 1000
A5 = 15

src, dst = sys.argv[1], sys.argv[2]
plain = bytearray(open(src + "/unpacked_flash_plain.bin", "rb").read())
md = Cs(CS_ARCH_RISCV, CS_MODE_RISCV32 | CS_MODE_RISCVC)


def off(a):
    return a - BASE + APP_OFF


def dis(a, n):
    return [(i.mnemonic, i.op_str)
            for i in md.disasm(bytes(plain[off(a):off(a) + n]), a)]


def addi(rd, rs1, imm):
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (rd << 7) | 0x13


def put(a, data, expect):
    got = dis(a, len(data))
    assert got == expect, (hex(a), got, expect)
    plain[off(a):off(a) + len(data)] = data


hi = (WATCHDOG_MS + 0x800) >> 12
lo = WATCHDOG_MS - (hi << 12)
assert 1 <= hi < 32
c_lui_a5 = 0x6001 | (A5 << 7) | (hi << 2)
put(0x1000A632, struct.pack("<HI", c_lui_a5, addi(A5, A5, lo)),
    [("c.lui", "a5, 4"), ("addi", "a5, a5, -0x568")])
put(0x10006A58, struct.pack("<I", addi(A5, 0, 0x88)),
    [("addi", "a5, zero, 0x87")])

open(dst + "/unpacked_flash_plain.bin", "wb").write(plain)
for a, n in ((0x1000A5C8, 6), (0x1000A632, 8), (0x10006A58, 4)):
    for i in md.disasm(bytes(plain[off(a):off(a) + n]), a):
        print(f"  {i.address:#x}: {i.mnemonic} {i.op_str}")
