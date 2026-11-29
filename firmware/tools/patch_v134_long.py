#!/usr/bin/env python3
"""V134: lift the 30-minute on-ring recording limit (applied on top of V133).

Stock V132 stops an on-ring recording once it passes 1,800,000 ms
(0x10005c3a: lui a2,0x1b7 / addi a5,a2,0x73f / ... / addi a2,a2,0x740 for the
log line). This raises the limit to 4 hours. In practice recordings now run
until the ring's audio storage (0x20000-0x754000, ~7.2 MB, ~62 min of Opus at
2 kB/s) is full; the firmware then closes the recording through the normal
stop path (0x10017b72 "offline write fail, close record" -> audio sw 10), so
it is saved. 4 h also stays under the upload format's 65,535-packet limit
(~4.4 h per file).

Also bumps the reported firmware version 133 -> 134 (0x10006a58).

Usage: patch_v134_long.py <unpacked V133 dir> <output dir>
  (output dir must already contain the updater_*.bin files)
"""
import struct
import sys

from capstone import CS_ARCH_RISCV, CS_MODE_RISCV32, CS_MODE_RISCVC, Cs

BASE = 0x10000000
APP_OFF = 0x2400  # app image offset inside unpacked_flash_plain.bin

LIMIT_MS = 4 * 60 * 60 * 1000  # 14,400,000 = 0xDBBA00

src, dst = sys.argv[1], sys.argv[2]
plain = bytearray(open(src + "/unpacked_flash_plain.bin", "rb").read())
app = open(src + "/app.bin", "rb").read()
assert plain[APP_OFF:APP_OFF + len(app)] == app, "app offset mapping wrong"
md = Cs(CS_ARCH_RISCV, CS_MODE_RISCV32 | CS_MODE_RISCVC)


def off(a):
    return a - BASE + APP_OFF


def insn(a):
    i = next(md.disasm(bytes(plain[off(a):off(a) + 4]), a))
    return i.mnemonic, i.op_str


def lui(rd, imm20):
    return ((imm20 & 0xFFFFF) << 12) | (rd << 7) | 0x37


def addi(rd, rs1, imm):
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (rd << 7) | 0x13


def put(a, word, expect_before):
    got = insn(a)
    assert got == expect_before, (hex(a), got, expect_before)
    plain[off(a):off(a) + 4] = struct.pack("<I", word)


A2, A5 = 12, 15
hi = (LIMIT_MS + 0x800) >> 12          # lui part, rounded for signed addi
lo = LIMIT_MS - (hi << 12)             # signed 12-bit remainder
assert -0x800 <= lo - 1 and lo < 0x800

put(0x10005C3A, lui(A2, hi), ("lui", "a2, 0x1b7"))
put(0x10005C3E, addi(A5, A2, lo - 1), ("addi", "a5, a2, 0x73f"))   # limit - 1
put(0x10005C4E, addi(A2, A2, lo), ("addi", "a2, a2, 0x740"))       # log value
# reported version 133 -> 134
put(0x10006A58, addi(A5, 0, 0x86), ("addi", "a5, zero, 0x85"))

open(dst + "/unpacked_flash_plain.bin", "wb").write(plain)
for a in (0x10005C3A, 0x10005C3E, 0x10005C42, 0x10005C4E, 0x10006A58):
    m, o = insn(a)
    print(f"  {a:#x}: {m} {o}")
print(f"limit = {LIMIT_MS} ms ({LIMIT_MS / 3600000:g} h)")
