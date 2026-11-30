#!/usr/bin/env python3
"""V138 (FAILED experiment, kept for the record; no image is shipped):
record at the normal system clock (on top of V137).

Result on the ring (2026-11-29): recordings do not start at all with clock
index 1; the ring reports idle immediately. The microphone path evidently
needs the fast clock. Do not use.

When an on-ring recording starts, stock firmware raises the system clock
(0x10017d26: c.li a0,2 / jal 0x1001e5b2, logged as "voice start clk=48M")
and drops it back to index 1 when the recording stops (0x10017dd4). Measured
drain while recording is ~12 %/h with or without a phone connection, so the
cost is on the ring itself, and the faster clock (plus its PLL) is the
obvious suspect.

This keeps the clock at index 1 during recording. It is an experiment: if
the Opus encoder cannot keep up, or the microphone ADC depends on the fast
clock, recordings will have gaps or the wrong speed. Nothing outside the
recording start path changes; flashing back to V137 undoes it.

Also bumps the reported firmware version 137 -> 138 (0x10006a58).

Usage: patch_v138_clk24.py <unpacked V137 dir> <output dir>
  (output dir must already contain the updater_*.bin files)
"""
import struct
import sys

from capstone import CS_ARCH_RISCV, CS_MODE_RISCV32, CS_MODE_RISCVC, Cs

BASE = 0x10000000
APP_OFF = 0x2400
A0, A5 = 10, 15
CLK_INDEX = 1

src, dst = sys.argv[1], sys.argv[2]
plain = bytearray(open(src + "/unpacked_flash_plain.bin", "rb").read())
md = Cs(CS_ARCH_RISCV, CS_MODE_RISCV32 | CS_MODE_RISCVC)


def off(a):
    return a - BASE + APP_OFF


def dis(a, n):
    return [(i.mnemonic, i.op_str)
            for i in md.disasm(bytes(plain[off(a):off(a) + n]), a)]


def put(a, data, expect):
    got = dis(a, len(data))
    assert got == expect, (hex(a), got, expect)
    plain[off(a):off(a) + len(data)] = data


def c_li(rd, imm):
    assert 0 <= imm < 32
    return struct.pack("<H", 0x4001 | (rd << 7) | (imm << 2))


def addi(rd, rs1, imm):
    return struct.pack(
        "<I", ((imm & 0xFFF) << 20) | (rs1 << 15) | (rd << 7) | 0x13)


assert dis(0x10017D28, 4) == [("jal", "0x688a")]  # -> clock set 0x1001e5b2
put(0x10017D26, c_li(A0, CLK_INDEX), [("c.li", "a0, 2")])
put(0x10006A58, addi(A5, 0, 0x8A), [("addi", "a5, zero, 0x89")])

open(dst + "/unpacked_flash_plain.bin", "wb").write(plain)
for a, n in ((0x10017D26, 6), (0x10006A58, 4)):
    for i in md.disasm(bytes(plain[off(a):off(a) + n]), a):
        print(f"  {i.address:#x}: {i.mnemonic} {i.op_str}")
