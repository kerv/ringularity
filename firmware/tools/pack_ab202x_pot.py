#!/usr/bin/env python3
"""Repack a Dialog-SUOTA-wrapped Bluetrum AB202x/AB205x (WISH) POT\\0 OTA image.

Companion to unpack_ab202x_pot.py. Takes a template .bin (for static metadata in
the 'pa' / POT\\0 headers) and an unpacked directory containing:
  - unpacked_flash_plain.bin  (or updated app.bin/boot.bin/res.bin rebuilt inside it)
  - updater_boot.bin
  - updater_stage2.bin

Compresses the plaintext flash image with LZMA1 (lc=0, lp=0, pb=2, dict=16KB, EOS),
LFSR-encrypts Section 1 (XPKG) and Section 2 (LVMG + XUPD), recomputes all internal
Bluetrum flash CRCs (if --recompute-flash-crcs is set) plus POT\\0 CRC16, DATA
post-flash CRC32s (default userkey=0), and outer Dialog 'pa' SUOTA CRC32.

WARNING: Static analysis / repack testing tool only. Never flash an A5DA1001 image
onto an A5DAA001 (SR116) ring.
"""

from __future__ import annotations

import argparse
import lzma
import os
import struct
import zlib

MAGICKEY_LVMG = 0x474D564C  # "LVMG"
MAGICKEY_XAPP = 0x50504158  # "XAPP"
MAGICKEY_XUPD = 0x44505558  # "XUPD"
MAGICKEY_XPKG = 0x474B5058  # "XPKG"

_LFSR_TABLE = list(range(256))
for _i, _reg in enumerate(_LFSR_TABLE):
    for _ in range(8):
        _reg = (_reg >> 1) ^ (0xA3000000 if _reg & 1 else 0)
    _LFSR_TABLE[_i] = _reg


def ab_crc16(data: bytes, init: int = 0xFFFF) -> int:
    crc = init & 0xFFFF
    for byte in data:
        crc ^= byte << 8
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


def ab_lfsr_cipher(data: bytes, key: int) -> bytes:
    out = bytearray(data)
    for i in range(len(out)):
        out[i] ^= key & 0xFF
        key = (key >> 8) ^ _LFSR_TABLE[key & 0xFF]
    return bytes(out)


def ab_calcuserkey(userkey: int) -> int:
    kb = userkey.to_bytes(4, "little")
    return (ab_crc16(kb, 0x4850) << 16) | ab_crc16(kb, 0x6870)


def mod1_crc32(data: bytes, init: int = 0xFFFFFFFF) -> int:
    return (zlib.crc32(data, init ^ 0xFFFFFFFF) ^ 0xFFFFFFFF) & 0xFFFFFFFF


def recompute_plain_flash_crcs(plain: bytearray) -> None:
    """Recompute internal CRC16s in a plaintext Bluetrum flash image after edits."""
    bootoff, bootsz = struct.unpack_from("<II", plain, 0x14)
    bootcrc = ab_crc16(plain[bootoff : bootoff + bootsz])
    struct.pack_into("<H", plain, 0x1C, bootcrc)
    struct.pack_into("<H", plain, 0x3E, ab_crc16(plain[:62]))

    active_regions = [
        ri for ri in range(4) if struct.unpack_from("<I", plain, 0x40 + ri * 16 + 4)[0] != 0
    ]
    for idx_r, ri in enumerate(active_regions):
        roff, rsz, r1, _, r2, r3 = struct.unpack_from("<IIIHBB", plain, 0x40 + ri * 16)
        rh_type, rh_hsz, rh_dsz, rh_wtw = struct.unpack_from("<4sIIH", plain, roff)
        # Recompute per-sector CRC16 table at roff+16..roff+rh_hsz
        dataoff = roff + rh_hsz
        is_last = idx_r == len(active_regions) - 1
        dataend = ((dataoff + rh_dsz + 0xFFF) & ~0xFFF) if is_last else ((dataoff + rh_dsz + 0x1FF) & ~0x1FF)
        nblks = (rh_dsz + 511) // 512
        for blk in range(nblks):
            bcrc = ab_crc16(plain[dataoff + blk * 512 : dataoff + (blk + 1) * 512], blk + 1)
            struct.pack_into("<H", plain, roff + 16 + blk * 2, bcrc)
        # Recompute region header CRC16 and region table entry CRC16 (last region zero-padded to 4KB boundary)
        struct.pack_into("<H", plain, roff + 14, ab_crc16(plain[roff : roff + 14]))
        padded_region = bytes(plain[dataoff : dataoff + rh_dsz]) + b"\x00" * (dataend - (dataoff + rh_dsz))
        rcrc = ab_crc16(padded_region)
        struct.pack_into("<H", plain, 0x40 + ri * 16 + 12, rcrc)

    struct.pack_into("<H", plain, 0x80, ab_crc16(plain[0x40:0x80]))


def compute_post_flash_crcs(unpacked: bytes, userkey: int = 0) -> tuple[int, int]:
    mh_bootoff, mh_bootsz, mh_bootcrc = struct.unpack_from("<IIH", unpacked, 0x14)
    rtcrc = struct.unpack_from("<H", unpacked, 0x80)[0]

    enc_head = bytearray(unpacked[:0x1000])
    enc_head[0:0x40] = ab_lfsr_cipher(enc_head[0:0x40], MAGICKEY_LVMG)
    enc_head[0x40:0x80] = ab_lfsr_cipher(enc_head[0x40:0x80], MAGICKEY_XAPP ^ (0x00010001 * rtcrc))
    for off in range(mh_bootoff, mh_bootoff + mh_bootsz, 512):
        idx = ((off - mh_bootoff) >> 9) + 1
        enc_head[off : off + 512] = ab_lfsr_cipher(
            enc_head[off : off + 512], MAGICKEY_LVMG ^ (0x00010001 * mh_bootcrc) ^ idx
        )
    c_head = mod1_crc32(enc_head)

    enc_body = bytearray(unpacked[0x2000:])
    uk = MAGICKEY_XAPP ^ (0x00010001 * mh_bootcrc) ^ ab_calcuserkey(userkey)
    for ri in range(4):
        roff, rsz, _, _, r2, _ = struct.unpack_from("<IIIHBB", unpacked, 0x40 + ri * 16)
        if rsz == 0:
            continue
        rh_hsz, rh_dsz = struct.unpack_from("<II", unpacked, roff + 4)
        base_key = uk if r2 == 0 else 0
        rel_start = (roff + rh_hsz) - 0x2000
        for i in range(0, rh_dsz, 512):
            blk = i // 512
            bcrc = ab_crc16(enc_body[rel_start + i : rel_start + i + 512], blk + 1)
            enc_body[rel_start + i : rel_start + i + 512] = ab_lfsr_cipher(
                enc_body[rel_start + i : rel_start + i + 512], base_key ^ bcrc
            )
    c_body = mod1_crc32(enc_body)
    return c_head, c_body


def build_sec2(boot_plain: bytes, stage2_plain: bytes, hdr_tail_2b: bytes = b"\xda\xd6") -> bytes:
    bootcrc = ab_crc16(boot_plain)
    s2crc = ab_crc16(stage2_plain)
    hdr62 = bytearray(62)
    struct.pack_into(
        "<4s8sIIIIH",
        hdr62,
        0,
        b"\x5a\x01\x00\xa5",
        b"WISH\x01\x00\x01\x00",
        0x10800,
        0x10800,
        0x200,
        len(boot_plain),
        bootcrc,
    )
    hdr62[0x3C:0x3E] = hdr_tail_2b
    hdr64 = bytes(hdr62) + struct.pack("<H", ab_crc16(hdr62))

    sec2 = bytearray(0x200)
    sec2[0:0x40] = ab_lfsr_cipher(hdr64, MAGICKEY_LVMG)
    struct.pack_into("<IIII", sec2, 0x40, 0, len(stage2_plain), 0, s2crc)

    for off in range(0x200, 0x200 + len(boot_plain), 512):
        k = MAGICKEY_LVMG ^ (0x00010001 * bootcrc) ^ (off >> 9)
        sec2.extend(ab_lfsr_cipher(boot_plain[off - 0x200 : off - 0x200 + 512], k))

    for i in range(0, len(stage2_plain), 512):
        sec2.extend(ab_lfsr_cipher(stage2_plain[i : i + 512], MAGICKEY_XUPD ^ (i >> 9)))

    return bytes(sec2)


def compress_lzma_raw(data: bytes) -> bytes:
    flt = [
        {
            "id": lzma.FILTER_LZMA1,
            "lc": 0,
            "lp": 0,
            "pb": 2,
            "dict_size": 0x4000,
            "mode": lzma.MODE_NORMAL,
            "mf": lzma.MF_BT4,
            "nice_len": 128,
        }
    ]
    alone = lzma.compress(data, format=lzma.FORMAT_ALONE, filters=flt)
    # FORMAT_ALONE = 5B props + 8B unpacked_size(-1) + EOS-terminated stream -> strip 8B size
    return alone[:5] + alone[13:]


def pack_pot(
    template_path: str,
    unpacked_dir: str,
    out_path: str,
    version: str | None = None,
    userkey: int = 0,
    recompute_flash_crcs: bool = False,
) -> None:
    with open(template_path, "rb") as f:
        tmpl = f.read()

    pot_off = tmpl.find(b"POT\x00", 64, 512)
    if pot_off < 0:
        raise ValueError("Template does not contain POT\\0 after Dialog 'pa' header")

    with open(os.path.join(unpacked_dir, "unpacked_flash_plain.bin"), "rb") as f:
        plain_flash = bytearray(f.read())
    with open(os.path.join(unpacked_dir, "updater_boot.bin"), "rb") as f:
        upd_boot = f.read()
    with open(os.path.join(unpacked_dir, "updater_stage2.bin"), "rb") as f:
        upd_stage2 = f.read()

    if recompute_flash_crcs:
        recompute_plain_flash_crcs(plain_flash)

    # Extract original xpkg_seed and Sec2 header tail from template
    tmpl_pot = tmpl[pot_off:]
    data_off = tmpl_pot.find(b"\xc4\xc1\xd4\xc1", 8, 0xFE)
    if data_off < 0:
        raise ValueError("Template missing DATA|0x80 chunk")
    data_payload_off = data_off + 8
    xpkg_seed = struct.unpack_from("<I", tmpl_pot, data_payload_off + 0x30)[0]
    tmpl_sec2_off = struct.unpack_from("<I", tmpl_pot, data_payload_off + 0x18)[0]
    tmpl_s2_hdr = ab_lfsr_cipher(tmpl_pot[tmpl_sec2_off : tmpl_sec2_off + 0x40], MAGICKEY_LVMG)
    hdr_tail_2b = tmpl_s2_hdr[0x3C:0x3E]

    raw_lzma = compress_lzma_raw(bytes(plain_flash))
    pad_len = (-len(raw_lzma)) % 512
    sec1_plain = raw_lzma + (b"\x00" * pad_len)
    xpkg_key = xpkg_seed ^ MAGICKEY_XPKG
    sec1_enc = bytearray()
    for idx, off in enumerate(range(0, len(sec1_plain), 512), start=1):
        sec1_enc.extend(ab_lfsr_cipher(sec1_plain[off : off + 512], xpkg_key ^ idx))

    sec2_enc = build_sec2(upd_boot, upd_stage2, hdr_tail_2b=hdr_tail_2b)
    c_head, c_body = compute_post_flash_crcs(bytes(plain_flash), userkey=userkey)

    pot_hdr = bytearray(tmpl_pot[:0x200])
    sec1_off = 0x200
    sec1_len = len(sec1_enc)
    sec2_off = sec1_off + sec1_len
    sec2_len = len(sec2_enc)
    pot_len_after_8 = (0x200 - 8) + sec1_len + sec2_len

    struct.pack_into("<I", pot_hdr, 4, pot_len_after_8)
    struct.pack_into("<II", pot_hdr, data_payload_off + 0x00, sec1_off, sec1_len)
    struct.pack_into("<II", pot_hdr, data_payload_off + 0x18, sec2_off, sec2_len)
    struct.pack_into("<IIII", pot_hdr, data_payload_off + 0x30, xpkg_seed, len(plain_flash), c_body, c_head)
    # DATA+0x20: 4x inverted CRC32 over the encrypted sections.
    #   [0] = all of Sec2, [1] = unidentified (left from template; likely Sec2/updater-related),
    #   [2] = Sec2 stage-2 (after header + stage-1 boot), [3] = all of Sec1.
    struct.pack_into("<I", pot_hdr, data_payload_off + 0x20, mod1_crc32(sec2_enc))
    struct.pack_into("<I", pot_hdr, data_payload_off + 0x28, mod1_crc32(sec2_enc[0x200 + len(upd_boot) :]))
    struct.pack_into("<I", pot_hdr, data_payload_off + 0x2C, mod1_crc32(sec1_enc))
    struct.pack_into("<H", pot_hdr, 0xFE, ab_crc16(pot_hdr[:0xFE]))

    pad_before_pot = tmpl[64:pot_off]
    payload_after_pa = bytearray(pad_before_pot) + pot_hdr + sec1_enc + sec2_enc
    pa_hdr = bytearray(tmpl[:64])
    if version is not None:
        vb = version.encode("ascii")
        if len(vb) > 15:
            raise ValueError("SUOTA version string must be <= 15 ASCII bytes")
        pa_hdr[12:28] = vb + b"\x00" + (b"\xff" * (15 - len(vb)))
    suota_crc = zlib.crc32(payload_after_pa) & 0xFFFFFFFF
    struct.pack_into("<II", pa_hdr, 4, len(payload_after_pa), suota_crc)

    out_bytes = bytes(pa_hdr) + bytes(payload_after_pa)
    with open(out_path, "wb") as f:
        f.write(out_bytes)

    print(
        f"[Packed] {out_path} ({len(out_bytes)}B) | "
        f"lzma={len(raw_lzma):#x}B -> sec1={sec1_len:#x}B | sec2={sec2_len:#x}B"
    )
    print(
        f"[CRCs]   pa_crc32={suota_crc:#010x} pot_crc16={struct.unpack_from('<H', pot_hdr, 0xFE)[0]:#06x} "
        f"head_crc32={c_head:#010x} body_crc32={c_body:#010x}"
    )


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="Repack Bluetrum AB202x POT\\0 OTA firmware")
    ap.add_argument("template", help="Template .bin OTA image (e.g. A5DA1001_V132.bin)")
    ap.add_argument("unpacked_dir", help="Directory from unpack_ab202x_pot.py")
    ap.add_argument("-o", "--output", required=True, help="Output .bin path")
    ap.add_argument("--version", help="Optional SUOTA 'pa' version string (<=15 ASCII chars)")
    ap.add_argument("--userkey", type=lambda s: int(s, 0), default=0, help="Chip userkey (default: 0)")
    ap.add_argument(
        "--recompute-flash-crcs",
        action="store_true",
        help="Recompute internal boot/XCOD/XRES/header CRC16s in unpacked_flash_plain.bin",
    )
    args = ap.parse_args()
    pack_pot(
        args.template,
        args.unpacked_dir,
        args.output,
        version=args.version,
        userkey=args.userkey,
        recompute_flash_crcs=args.recompute_flash_crcs,
    )
