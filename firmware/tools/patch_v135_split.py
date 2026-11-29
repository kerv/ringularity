#!/usr/bin/env python3
"""V135 (experimental): gapless 5-minute file splits + relaxed keep-alive.

Applied on top of V134.

1. Gapless split. The encoder loop calls the "auto close" check
   (0x10005c24) after every frame it writes. V132 used it to stop the
   recording after 30 minutes via audio_sw(10), which also stops the mic.
   V135 sets the threshold to 5 minutes and replaces the stop with a call to
   a small routine at 0x10023e7c that closes the current file (rec_finish,
   0x10013ce0) and immediately opens the next one (rec_begin, 0x10013c2a).
   Both only touch storage state, so the mic and encoder keep running and
   the next frame lands in the new file. If a new file cannot be opened
   (storage full, 32 files on the ring, battery under 15%) the routine falls
   back to the normal stop, audio_sw(10), so the mic is switched off.

   Applies to every on-ring recording (hold while disconnected, 4 taps).

2. Keep-alive watchdog 5 s -> 60 s (0x1000a5c8). Stock firmware cancels an
   audio upload when the app has not sent a heartbeat (cmd 0x3E) for 5 s,
   which forces the app to ping every 2 s whenever it is connected.

Also bumps the reported firmware version 134 -> 135 (0x10006a58).

Usage: patch_v135_split.py <unpacked V134 dir> <output dir>
  (output dir must already contain the updater_*.bin files)
"""
import struct
import sys

from capstone import CS_ARCH_RISCV, CS_MODE_RISCV32, CS_MODE_RISCVC, Cs

BASE = 0x10000000
APP_OFF = 0x2400

SPLIT_MS = 5 * 60 * 1000        # 300,000
WATCHDOG_MS = 60 * 1000

REC_BEGIN = 0x10013C2A
REC_FINISH = 0x10013CE0
AUDIO_SW = 0x100059FA
STUB = 0x10023E7C               # right after the V133 4-tap routine

src, dst = sys.argv[1], sys.argv[2]
plain = bytearray(open(src + "/unpacked_flash_plain.bin", "rb").read())
md = Cs(CS_ARCH_RISCV, CS_MODE_RISCV32 | CS_MODE_RISCVC)
R = {"zero": 0, "ra": 1, "sp": 2, "a0": 10, "a2": 12, "a4": 14, "a5": 15}


def off(a):
    return a - BASE + APP_OFF


def dis(a, n):
    return [(i.mnemonic, i.op_str)
            for i in md.disasm(bytes(plain[off(a):off(a) + n]), a)]


def lui(rd, imm20):
    return ((imm20 & 0xFFFFF) << 12) | (R[rd] << 7) | 0x37


def itype(op, f3, rd, rs1, imm):
    return ((imm & 0xFFF) << 20) | (R[rs1] << 15) | (f3 << 12) | (R[rd] << 7) | op


def addi(rd, rs1, imm):
    return itype(0x13, 0, rd, rs1, imm)


def store(f3, rs2, rs1, imm):
    return (((imm >> 5) & 0x7F) << 25) | (R[rs2] << 20) | (R[rs1] << 15) | \
        (f3 << 12) | ((imm & 0x1F) << 7) | 0x23


def sw(rs2, rs1, imm):
    return store(2, rs2, rs1, imm)


def bne(rs1, rs2, d):
    return (((d >> 12) & 1) << 31) | (((d >> 5) & 0x3F) << 25) | \
        (R[rs2] << 20) | (R[rs1] << 15) | (1 << 12) | \
        (((d >> 1) & 0xF) << 8) | (((d >> 11) & 1) << 7) | 0x63


def jal(rd, d):
    assert -(1 << 20) <= d < (1 << 20) and d % 2 == 0
    return (((d >> 20) & 1) << 31) | (((d >> 1) & 0x3FF) << 21) | \
        (((d >> 11) & 1) << 20) | (((d >> 12) & 0xFF) << 12) | (R[rd] << 7) | 0x6F


def split(v):
    hi = (v + 0x800) >> 12
    return hi, v - (hi << 12)


def put(a, data, expect):
    got = dis(a, len(data))
    assert got == expect, (hex(a), got, expect)
    plain[off(a):off(a) + len(data)] = data


def w(x):
    return struct.pack("<I", x)


# ---- 1. split routine
def at(i):
    return STUB + 4 * i


REC_FLAG = 0x16768 + 0x6EE     # 1 while a file is open
REC_UNITS = 0x16768 + 0x70C    # units written to the open file
prog = [
    addi("sp", "sp", -16),                      # 0
    sw("ra", "sp", 12),                         # 1
    jal("ra", REC_FINISH - at(2)),              # 2 close current file
    jal("ra", REC_BEGIN - at(3)),               # 3 open the next one
    bne("a0", "zero", at(11) - at(4)),          # 4 opened -> done
    # Could not open a new file. Mark an empty file as open so the normal
    # stop path runs end to end (mic off, status cleared, nothing saved
    # twice: rec_finish discards a file with 0 units).
    lui("a5", 0x17),                            # 5
    store(1, "zero", "a5", REC_UNITS - 0x17000),  # 6 sh zero,units
    addi("a4", "zero", 1),                      # 7
    store(0, "a4", "a5", REC_FLAG - 0x17000),   # 8 sb 1,flag
    addi("a0", "zero", 10),                     # 9
    jal("ra", AUDIO_SW - at(10)),               # 10 normal stop
    itype(0x03, 2, "ra", "sp", 12),             # 11 lw ra,12(sp)
    addi("sp", "sp", 16),                       # 12
    itype(0x67, 0, "zero", "ra", 0),            # 13 ret
]
code = b"".join(w(x) for x in prog)
o = off(STUB)
assert plain[o - 4:o] != b"\0\0\0\0", "V133 routine missing before stub"
assert not any(plain[o:o + len(code) + 16]), "stub target not free"
assert STUB + len(code) < 0x10024000
plain[o:o + len(code)] = code

# ---- threshold: 5 minutes (V134 had 4 h here)
hi, lo = split(SPLIT_MS)
assert -0x800 <= lo - 1 and lo < 0x800
put(0x10005C3A, w(lui("a2", hi)), [("lui", "a2, 0xdbc")])
put(0x10005C3E, w(addi("a5", "a2", lo - 1)), [("addi", "a5, a2, -0x601")])
put(0x10005C4E, w(addi("a2", "a2", lo)), [("addi", "a2, a2, -0x600")])
# ---- 'li a0,10; jal audio_sw' -> 'jal ra, STUB'
put(0x10005C56, w(jal("ra", STUB - 0x10005C56)),
    [("c.li", "a0, 0xa"), ("c.jal", "-0x25e")])

# ---- 2. watchdog 5000 -> 60000 ms: c.lui a5,hi ; addi a5,a5,lo
hi, lo = split(WATCHDOG_MS)
assert 1 <= hi < 32
c_lui_a5 = 0x6001 | (R["a5"] << 7) | (hi << 2)
put(0x1000A5C8, struct.pack("<H", c_lui_a5) + w(addi("a5", "a5", lo)),
    [("c.lui", "a5, 1"), ("addi", "a5, a5, 0x388")])

# ---- 3. version 134 -> 135
put(0x10006A58, w(addi("a5", "zero", 0x87)), [("addi", "a5, zero, 0x86")])

open(dst + "/unpacked_flash_plain.bin", "wb").write(plain)

print(f"--- split routine @ {STUB:#x}")
for i in md.disasm(bytes(plain[o:o + len(code)]), STUB):
    print(f"  {i.address:#x}: {i.mnemonic} {i.op_str}")
for name, a, n in (("auto-close check", 0x10005C3A, 0x24),
                   ("watchdog", 0x1000A5C6, 0x0C),
                   ("version", 0x10006A58, 4)):
    print(f"--- {name}")
    for i in md.disasm(bytes(plain[off(a):off(a) + n]), a):
        print(f"  {i.address:#x}: {i.mnemonic} {i.op_str}")
