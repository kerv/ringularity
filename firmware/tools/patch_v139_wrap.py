#!/usr/bin/env python3
"""V139: let a recording run past the end of the audio storage (on V137).

The audio storage (0x20000-0x774000, ~62 min) is filled linearly. A new
file may start back at 0x20000 once the files there have been uploaded and
deleted (find-space, 0x10013804, tries the write pointer first and then
0x20000), but a file cannot continue across the end: when the write pointer
reaches the limit the write fails ("audio write fail full") and the encoder
loop stops the recording. Seen on the ring: a continuous recording stopped
at 59:42 although every finished file had already been uploaded.

The per-frame auto-close check (0x10005c24) reads the recording duration
through 0x100142a6 and splits the file at 5 minutes (V135). This replaces
that call with a routine at 0x10023eb4 that returns the real duration,
unless less than 4 KB is left before the limit, in which case it returns a
huge value. That forces a split while there is still room to flush
(a write needs up to 0x400 bytes), and because find-space rejects regions
under 4 KB, the next file starts at 0x20000. If that area is not free the
existing fallback stops the recording as before.

Also bumps the reported firmware version 137 -> 139 (0x10006a58). (138 was a
failed experiment, see patch_v138_clk24.py.)

Usage: patch_v139_wrap.py <unpacked V137 dir> <output dir>
  (output dir must already contain the updater_*.bin files)
"""
import struct
import sys

from capstone import CS_ARCH_RISCV, CS_MODE_RISCV32, CS_MODE_RISCVC, Cs

BASE = 0x10000000
APP_OFF = 0x2400
STUB = 0x10023EB4              # after the V135 split routine
HOOK = 0x10005C28              # jal duration getter, inside the check
REC = 0x16768                  # recorder state
DUR, LIMIT, WRITE = REC + 0x708, REC + 0x6FC, REC + 0x6F8
R = {"zero": 0, "ra": 1, "a0": 10, "a3": 13, "a4": 14, "a5": 15}

src, dst = sys.argv[1], sys.argv[2]
plain = bytearray(open(src + "/unpacked_flash_plain.bin", "rb").read())
md = Cs(CS_ARCH_RISCV, CS_MODE_RISCV32 | CS_MODE_RISCVC)


def off(a):
    return a - BASE + APP_OFF


def dis(a, n):
    return [(i.mnemonic, i.op_str)
            for i in md.disasm(bytes(plain[off(a):off(a) + n]), a)]


def w(x):
    return struct.pack("<I", x)


def lui(rd, imm20):
    return ((imm20 & 0xFFFFF) << 12) | (R[rd] << 7) | 0x37


def itype(op, f3, rd, rs1, imm):
    return ((imm & 0xFFF) << 20) | (R[rs1] << 15) | (f3 << 12) | (R[rd] << 7) | op


def rtype(f7, rs2, rs1, f3, rd):
    return (f7 << 25) | (R[rs2] << 20) | (R[rs1] << 15) | (f3 << 12) | \
        (R[rd] << 7) | 0x33


def bne(rs1, rs2, d):
    return (((d >> 12) & 1) << 31) | (((d >> 5) & 0x3F) << 25) | \
        (R[rs2] << 20) | (R[rs1] << 15) | (1 << 12) | \
        (((d >> 1) & 0xF) << 8) | (((d >> 11) & 1) << 7) | 0x63


def jal(rd, d):
    assert -(1 << 20) <= d < (1 << 20) and d % 2 == 0
    return (((d >> 20) & 1) << 31) | (((d >> 1) & 0x3FF) << 21) | \
        (((d >> 11) & 1) << 20) | (((d >> 12) & 0xFF) << 12) | (R[rd] << 7) | 0x6F


def put(a, data, expect):
    got = dis(a, len(data))
    assert got == expect, (hex(a), got, expect)
    plain[off(a):off(a) + len(data)] = data


def lw(rd, addr):
    return itype(0x03, 2, rd, "a5", addr - 0x17000)


# the stock getter we replace: c.lui a5,0x17 / lw a0,-0x190(a5) / c.jr ra
assert dis(0x100142A6, 8) == [("c.lui", "a5, 0x17"),
                              ("lw", "a0, -0x190(a5)"), ("c.jr", "ra")]
assert DUR - 0x17000 == -0x190

prog = [
    lui("a5", 0x17),
    lw("a0", DUR),                       # a0 = duration (ms)
    lw("a4", LIMIT),
    lw("a3", WRITE),
    rtype(0x20, "a3", "a4", 0, "a4"),    # a4 = limit - write
    itype(0x13, 5, "a4", "a4", 12),      # srli a4,a4,12
    bne("a4", "zero", 8),                # >= 4 KB left: real duration
    lui("a0", 0x7FFFF),                  # else force the split
    itype(0x67, 0, "zero", "ra", 0),     # ret
]
code = b"".join(w(x) for x in prog)
o = off(STUB)
assert plain[o - 4:o] != b"\0\0\0\0", "V135 routine missing before stub"
assert not any(plain[o:o + len(code) + 16]), "stub target not free"
assert STUB + len(code) < 0x10024000
plain[o:o + len(code)] = code

put(HOOK, w(jal("ra", STUB - HOOK)), [("jal", "0xe67e")])
put(0x10006A58, w(itype(0x13, 0, "a5", "zero", 0x8B)),
    [("addi", "a5, zero, 0x89")])

open(dst + "/unpacked_flash_plain.bin", "wb").write(plain)
print(f"--- routine @ {STUB:#x}")
for i in md.disasm(bytes(plain[o:o + len(code)]), STUB):
    print(f"  {i.address:#x}: {i.mnemonic} {i.op_str}")
print("--- check")
for i in md.disasm(bytes(plain[off(0x10005C24):off(0x10005C46)]), 0x10005C24):
    print(f"  {i.address:#x}: {i.mnemonic} {i.op_str}")
