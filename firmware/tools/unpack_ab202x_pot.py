#!/usr/bin/env python3
"""Unpack a Dialog-SUOTA-wrapped Bluetrum AB202x/AB205x (WISH) POT\\0 OTA image.

Static analysis / unpacking tool for A5DA1001_V132.bin and compatible
Bluetrum POT\\0 OTA packages. Extracts:
  - updater_boot.bin          (Section 2 stage-1 RV32IC boot stub, LVMG-decrypted)
  - updater_stage2.bin        (Section 2 stage-2 RV32IC "Pack"+LzmaDec updater, XUPD-decrypted)
  - unpacked_flash_plain.bin  (Section 1 XPKG-decrypted + LZMA-decompressed plaintext flash image)
  - boot.bin                  (Main image plaintext boot-code)
  - app.bin                   (Main image plaintext XCOD RV32IC application)
  - res.bin                   (Main image plaintext XRES resources)
"""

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


def unpack_pot(in_path: str, out_dir: str) -> None:
    with open(in_path, "rb") as f:
        raw = f.read()

    os.makedirs(out_dir, exist_ok=True)

    # 1. Optional Dialog DA1468x "pa" SUOTA wrapper (64B header + 64B 0xFF pad)
    pot_off = 0
    if raw[:2] == b"pa":
        payload_sz, suota_crc = struct.unpack_from("<II", raw, 4)
        ver = raw[12:28].split(b"\x00", 1)[0].decode("ascii", "replace")
        calc_crc = zlib.crc32(raw[64:]) & 0xFFFFFFFF
        print(
            f"[SUOTA 'pa'] ver={ver!r} payload_sz={payload_sz:#x} "
            f"crc32={suota_crc:#010x} match={calc_crc == suota_crc}"
        )
        pot_off = raw.find(b"POT\x00", 64, 512)
        if pot_off < 0:
            raise ValueError("POT\\0 magic not found after SUOTA header")
    elif raw[:4] != b"POT\x00":
        raise ValueError("Input is neither a 'pa' SUOTA image nor a 'POT\\0' image")

    pot = raw[pot_off:]
    pot_magic, pot_len = struct.unpack_from("<4sI", pot, 0)
    hdr_crc_calc = ab_crc16(pot[:0xFE])
    hdr_crc_stored = struct.unpack_from("<H", pot, 0xFE)[0]
    print(
        f"[POT\\0 @{pot_off:#x}] len={pot_len:#x} "
        f"hdr_crc16={hdr_crc_stored:#06x} match={hdr_crc_calc == hdr_crc_stored}"
    )

    # 2. Parse TLV chunks inside POT header (0x08..0x100)
    pos = 8
    chunks = {}
    while pos + 8 <= 0xFE:
        tag_raw = pot[pos : pos + 4]
        if tag_raw == b"\x00\x00\x00\x00":
            break
        clen = struct.unpack_from("<I", pot, pos + 4)[0]
        tag = bytes(b & 0x7F for b in tag_raw).rstrip(b"\x00").decode("ascii", "replace")
        chunks[tag] = pot[pos + 8 : pos + 8 + clen]
        print(f"  chunk {tag!r} @{pot_off + pos:#x} len={clen:#x}")
        pos += 8 + clen

    info = chunks["INFO"]
    platform = info[:4].decode("ascii", "replace")
    info_ver, info_id, info_unk = struct.unpack_from("<III", info, 4)
    efuse_match = struct.unpack_from("<I", info, 0x18)[0]
    print(
        f"  [INFO] platform={platform!r} ver={info_ver} "
        f"id={info_id:#010x} efuse_match={efuse_match:#010x} (0=>default 0x09d4c0cc)"
    )

    data_hdr = chunks["DATA"]
    sec1_off, sec1_len = struct.unpack_from("<II", data_hdr, 0x00)
    sec2_off, sec2_len = struct.unpack_from("<II", data_hdr, 0x18)
    xpkg_seed, unpacked_len, crc_xcod, crc_head = struct.unpack_from("<IIII", data_hdr, 0x30)
    xpkg_key = xpkg_seed ^ MAGICKEY_XPKG
    print(
        f"  [DATA] sec1 @{pot_off + sec1_off:#x} ({sec1_len:#x}B), "
        f"sec2 @{pot_off + sec2_off:#x} ({sec2_len:#x}B)"
    )
    print(
        f"  [DATA] xpkg_key={xpkg_key:#010x} unpacked_len={unpacked_len:#x} "
        f"crc_xcod={crc_xcod:#010x} crc_head={crc_head:#010x}"
    )

    # 3. Decrypt Section 2 (on-chip OTA updater: LVMG header + stage1 boot + XUPD stage2)
    sec2 = pot[sec2_off : sec2_off + sec2_len]
    s2_hdr = ab_lfsr_cipher(sec2[:0x40], MAGICKEY_LVMG)
    s2_hcrc_ok = ab_crc16(s2_hdr[:62]) == struct.unpack_from("<H", s2_hdr, 62)[0]
    hmagic, chipid, bootload, bootentry, bootoff, bootsz, bootcrc = struct.unpack_from(
        "<4s8sIIIIH", s2_hdr, 0
    )
    print(
        f"[Sec2 Updater] chip={chipid!r} hdr_crc_ok={s2_hcrc_ok} "
        f"boot@{bootoff:#x}({bootsz:#x}B, crc={bootcrc:#06x})"
    )

    updater_boot = bytearray()
    for off in range(bootoff, bootoff + bootsz, 512):
        k = MAGICKEY_LVMG ^ (0x00010001 * bootcrc) ^ (off >> 9)
        updater_boot.extend(ab_lfsr_cipher(sec2[off : off + 512], k))
    assert ab_crc16(updater_boot) == bootcrc, "Updater stage-1 boot CRC16 mismatch"

    s2_sz = struct.unpack_from("<I", sec2, 0x44)[0]
    s2_crc = struct.unpack_from("<H", sec2, 0x4C)[0]
    s2_start = bootoff + bootsz
    updater_stage2 = bytearray()
    for i in range(0, s2_sz, 512):
        updater_stage2.extend(
            ab_lfsr_cipher(sec2[s2_start + i : s2_start + i + 512], MAGICKEY_XUPD ^ (i >> 9))
        )
    assert ab_crc16(updater_stage2) == s2_crc, "Updater stage-2 CRC16 mismatch"
    print(f"[Sec2 Updater] stage2={s2_sz:#x}B crc={s2_crc:#06x} OK")

    with open(os.path.join(out_dir, "updater_boot.bin"), "wb") as f:
        f.write(updater_boot)
    with open(os.path.join(out_dir, "updater_stage2.bin"), "wb") as f:
        f.write(updater_stage2)

    # 4. Decrypt + LZMA-decompress Section 1 (main plaintext Bluetrum flash image)
    sec1 = pot[sec1_off : sec1_off + sec1_len]
    dec_lzma = bytearray()
    for idx, off in enumerate(range(0, len(sec1), 512), start=1):
        dec_lzma.extend(ab_lfsr_cipher(sec1[off : off + 512], xpkg_key ^ idx))

    lzma_alone = bytes(dec_lzma[:5]) + struct.pack("<q", -1) + bytes(dec_lzma[5:])
    unpacked = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE).decompress(lzma_alone)
    assert len(unpacked) == unpacked_len, f"Expected {unpacked_len}, got {len(unpacked)}"

    with open(os.path.join(out_dir, "unpacked_flash_plain.bin"), "wb") as f:
        f.write(unpacked)

    # 5. Parse and extract plaintext boot / app (XCOD) / res (XRES) + verify both DATA CRC32s
    mh_magic, mh_chip, _, _, mh_bootoff, mh_bootsz, mh_bootcrc = struct.unpack_from(
        "<4s8sIIIIH", unpacked, 0
    )
    assert ab_crc16(unpacked[:62]) == struct.unpack_from("<H", unpacked, 62)[0]
    assert ab_crc16(unpacked[mh_bootoff : mh_bootoff + mh_bootsz]) == mh_bootcrc
    rtcrc = struct.unpack_from("<H", unpacked, 0x80)[0]
    assert ab_crc16(unpacked[0x40:0x80]) == rtcrc

    with open(os.path.join(out_dir, "boot.bin"), "wb") as f:
        f.write(unpacked[mh_bootoff : mh_bootoff + mh_bootsz])

    for ri in range(4):
        roff, rsz, _, rcrc, r2, _ = struct.unpack_from("<IIIHBB", unpacked, 0x40 + ri * 16)
        if rsz == 0:
            continue
        rh_type, rh_hsz, rh_dsz, _, rh_crc = struct.unpack_from("<4sIIHH", unpacked, roff)
        assert ab_crc16(unpacked[roff : roff + 14]) == rh_crc
        rname = bytes(b & 0x7F for b in rh_type).decode("ascii", "replace")
        rdata = unpacked[roff + rh_hsz : roff + rh_hsz + rh_dsz]
        out_name = "app.bin" if rname == "XCOD" else ("res.bin" if rname == "XRES" else f"{rname}.bin")
        with open(os.path.join(out_dir, out_name), "wb") as f:
            f.write(rdata)
        print(f"[Unpacked] {rname} -> {out_name} ({len(rdata):#x}B, r2={r2})")

    # Verify both DATA CRC32s (re-encrypted flash layout with userkey=0)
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
    uk0 = MAGICKEY_XAPP ^ (0x00010001 * mh_bootcrc) ^ ab_calcuserkey(0)
    for ri in range(4):
        roff, rsz, _, _, r2, _ = struct.unpack_from("<IIIHBB", unpacked, 0x40 + ri * 16)
        if rsz == 0:
            continue
        rh_hsz, rh_dsz = struct.unpack_from("<II", unpacked, roff + 4)
        base_key = uk0 if r2 == 0 else 0
        rel_start = (roff + rh_hsz) - 0x2000
        for i in range(0, rh_dsz, 512):
            blk = i // 512
            bcrc = ab_crc16(enc_body[rel_start + i : rel_start + i + 512], blk + 1)
            enc_body[rel_start + i : rel_start + i + 512] = ab_lfsr_cipher(
                enc_body[rel_start + i : rel_start + i + 512], base_key ^ bcrc
            )
    c_body = mod1_crc32(enc_body)
    print(
        f"[Verify] head_crc32={c_head:#010x} (match={c_head == crc_head}), "
        f"body_crc32_userkey0={c_body:#010x} (match={c_body == crc_xcod})"
    )


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="Unpack Bluetrum AB202x POT\\0 OTA firmware")
    ap.add_argument("input", help="Path to .bin OTA image")
    ap.add_argument("-o", "--outdir", required=True, help="Output directory")
    args = ap.parse_args()
    unpack_pot(args.input, args.outdir)
