#!/usr/bin/env python3
"""V137 (experimental): faster uploads while recording (on top of V136).

The BLE transmit loop (0x1000c1c4) throttles audio upload while a recording
is running (status bit 0x10, checked by 0x1000c04c): one packet per pass
instead of four, and at least 200 ms between passes
(0x1000c1e6: addi s0,zero,0xc8). Measured on the ring: a 5-minute file takes
4 min 46 s to upload during a recording against 39 s when idle, so a backlog
never drains while recording continues.

This lowers the wait to 50 ms (about 4x faster). The one-packet-per-pass
limit is left alone.

Also bumps the reported firmware version 136 -> 137 (0x10006a58).

Usage: patch_v137_upload.py <unpacked V136 dir> <output dir>
  (output dir must already contain the updater_*.bin files)
"""
import struct
import sys

from capstone import CS_ARCH_RISCV, CS_MODE_RISCV32, CS_MODE_RISCVC, Cs

BASE = 0x10000000
APP_OFF = 0x2400
GAP_MS = 50
S0, A5 = 8, 15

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


def put(a, word, expect):
    got = dis(a, 4)
    assert got == expect, (hex(a), got, expect)
    plain[off(a):off(a) + 4] = struct.pack("<I", word)


put(0x1000C1E6, addi(S0, 0, GAP_MS), [("addi", "s0, zero, 0xc8")])
put(0x10006A58, addi(A5, 0, 0x89), [("addi", "a5, zero, 0x88")])

open(dst + "/unpacked_flash_plain.bin", "wb").write(plain)
for a in (0x1000C1E2, 0x1000C1E6, 0x1000C1EA, 0x10006A58):
    m, o = dis(a, 4)[0]
    print(f"  {a:#x}: {m} {o}")
