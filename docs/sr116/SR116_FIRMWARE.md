# SR116 Firmware Recon & Modding Assessment

_Last updated: 2026-11-27. Companion to `SR116_README.md` / `SR116_PROTOCOL.md`._

## TL;DR

- **The vendor publishes NO downloadable firmware** for the SR116. The public OTA
  API returns "no package" for this device, and the LoraFit APK bundles no image.
  So there is no official `.img` to grab and inspect.
- **But the ring is almost certainly moddable.** LoraFit flashes firmware with the
  stock Dialog/Renesas **SUOTA** library using **plain, CRC-only images — there is
  no signature or encryption anywhere in the vendor's OTA path.** That strongly
  implies secure boot is OFF and a custom image built from the Renesas SmartBond
  SDK would boot. (Matches the original hypothesis: "my bet is it's unsigned.")
- **Open question = exact chip.** The ring does on-device Opus (16 kHz), which rules
  out the tiny DA14585. Most likely a **DA1469x** (Cortex-M33, audio-capable). One
  live read of the SUOTA_VERSION characteristic (or the chip marking inside the
  ring) nails it. The chip decides whether secure boot is even *possible*.

---

## 1. Device identity (read live over BLE, 2026-11-27)

From `deviceInfo` (cmd `0x25`) payload `[98 00][XX XX XX XX XX XX][da a5][01 a0]`
(all little-endian):

| Field | Bytes | Value |
| :-- | :-- | :-- |
| firmware_version (u16) | `98 00` | **152** (`0x0098`) |
| mac_address (6B) | `XX XX XX XX XX XX` | `XX:XX:XX:XX:XX:XX` |
| manufacturer_code (u16) | `da a5` | `0xA5DA` = **42458** |
| product_model (u16) | `01 a0` | `0xA001` = **40961** |

Our app now reads and exposes this (`SR116Service.fwVersion/deviceMac/
manufacturerCode/productModel/projectCode`).

> Note: `manufacturer_code` here (0xA5DA) is a *device-info* field and is **not** the
> same as the BLE advertisement company id 0x594A ("JY") noted elsewhere. The OTA
> `code` uses this device-info field.

## 2. The vendor OTA pipeline (fully reverse-engineered from LoraFit 1.1.18)

### Request (how LoraFit checks for firmware)
Retrofit iface `ou.checkoutOtaVersion` → `OtaVersionPresenter`/`iaa`:

```
GET https://api.lorafitwq.com/api/app/ota/getNewOtaPackage
      ?deviceVersion=<firmware_version>     # e.g. "152" (c97.m = String.valueOf fw)
      &code=<projectCode>                   # "<product_model>-<manufacturer_code>", decimal
      &auditStatus=1
```

**projectCode construction** (this was the key unknown; now solved):
`AddDeviceActivity.onVidPidChanged(vid,pid)` stores
`SP["check_device_proj_"+MAC] = pid + "-" + vid`, where
`vid = parseInt(manufacturer_code_hex,16)` and `pid = parseInt(product_model_hex,16)`.
→ For this ring: **`projectCode = "40961-42458"`**.

### Result we actually got (queried the live endpoint directly)
```
{"code":200,"message":"Request successful","data":{"wifi":null,"ble":null},"success":true}
```
`ble = null` for every variant tried (deviceVersion 0/1/152; code in decimal, hex,
and reversed order; auditStatus 0/1/2/3). The server **always 200s** (never rejects a
code), so it isn't validating — it simply **has no BLE OTA package** for the SR116.
Conclusion: **no vendor firmware is downloadable.**

### Flash path (what LoraFit would do if a package existed)
`JianYunOtaActivity`: download `ble_download_url` → `OtaUpdateClient.start(ctx, mac,
filePath, listener)` + `setAutoReboot(true)`. No config override → uses Dialog
`com.dialog.otacore` **defaults**: `memoryType = 19` (EXTERNAL_SPI), `miso=5, mosi=6`,
`imageBank=0`. The image is flashed **verbatim** — no decrypt, no re-sign.

## 3. Signedness — the core finding

The bundled `com.dialog.otacore` library (Dialog's official SUOTA SDK) supports three
image-header formats, auto-selected by a 2-byte big-endian magic in `HeaderInfo.create`:

| Magic | = dec | Header | Chip family | Size |
| :-- | :-- | :-- | :-- | :-- |
| `0x5171` ("Qq") | 20849 | HeaderInfo69x | **DA1469x** (M33) | 34 B |
| `0x7051` ("pQ") | 28753 | HeaderInfo58x | **DA14585/586** (M0) | 64 B |
| `0x7061` ("pa") | 28769 | HeaderInfo68x | **DA1468x** (M0+) | 36 B |

**Every header contains only:** payloadSize, payloadCRC, timestamp, version string.
There is **no signature, hash, or key field.** `getSignature()` just returns the fixed
magic constant. The only integrity check is CRC (`CHECK_HEADER_CRC=true`,
`INVALID_FIRMWARE_CRC`, `CRC_MISMATCH`).

→ **The vendor's entire firmware-update path is unsigned, unencrypted, CRC-only
SUOTA.** If this ring enforced secure boot, the images would need signature/encryption
sections and LoraFit's flow would have to handle them — it does not. So secure boot is
almost certainly disabled, and a custom CRC-correct image should flash and boot.

**Confirmed by the DA1469x boot ROM behaviour** (Renesas DA1469x Secure Booting docs):
> "The booter, in secure mode, checks the image security section … and verifies an
> **Ed25519** signature. **If the image is not secure then the booter checks for `'Qq'`
> at the beginning of the image header.**"

`'Qq'` = `0x51 0x71` = **20849** — *exactly* the magic `HeaderInfo69x` uses above. So the
only DA1469x image format LoraFit can build/flash **is the non-secure one**. Secure boot
on DA1469x isn't a default: it requires deliberately burning Ed25519 keys + a Config
Script entry into one-time-programmable (OTP) memory on the production line (blank OTP =
non-secure). A cheap consumer vendor that ships plain `'Qq'` SUOTA images has no reason
to have done that — doing so would break their own OTA.

(100% certainty still needs the on-device secure-boot OTP flag, which is not readable
over BLE — only via SmartSnippets OTP Header view with SWD access, and SWD may itself be
OTP-locked. But every software signal points to **unsigned / non-secure**.)

## 4. Which chip? (the one remaining unknown)

- **Not DA14585/586.** On-device Opus 16 kHz encoding is far beyond an M0 @ 16 MHz /
  96 KB RAM. (The SR08 health ring that atc1441/LibRing modded IS a DA14585 — but it
  does no audio.)
- **Most likely DA1469x** (DA14695/7/9): Cortex-M33 @ 96 MHz, up to 512 KB RAM, PDM
  mic + audio path, QSPI flash. Fits a 2024+ Opus voice-recorder ring. (atc1441's Mi
  Band 4 CFW runs on a DA14697 — same family.)
- **Possibly DA1468x.** Less likely but audio-capable.

**How to settle it (pick one, next time the ring is in hand):**
1. ~~BLE read of SUOTA_VERSION char~~ — **TRIED 2026-11-28, dead end.** The ring
   exposes the full stock Dialog SUOTA char set on `fef5` (SERV_STATUS
   `5f78df94…`, MEM_DEV `8082caa8…`, GPIO_MAP `724249f0…`, MEM_INFO `6c53db25…`,
   PATCH_LEN `9d84b9a3…`, PATCH_DATA `457871e8…`, VERSION `64b4e8b5…`,
   PD_CHAR_SIZE `42c3dfdd…`, MTU `b7de1eea…`), but **SUOTA_VERSION and MEM_INFO
   both read back 0 bytes** (property read=true, empty payload). This firmware
   doesn't populate them; MEM_INFO only fills after a MEM_DEV write that begins
   DFU (not attempted — it risks entering update mode). So there is **no passive
   BLE chip-version tell.** (The complete stock char set does reconfirm this is
   textbook unsigned Dialog SUOTA.)
2. Open the ring and read the chip marking (definitive, invasive).
3. Pull the FCC internal photos once `2BSR6-SR116` is indexed (not yet available).
4. Untried passive option: read the DIS PnP ID (`180a`/`2a50`) — but the BLE adv
   company id is `0x594A` ("JY"), so the PnP vendor is likely the ring maker, not
   the silicon vendor; low expected value.

## 5. Getting an actual firmware image (since none is published)

Options, roughly easiest → hardest:
1. **Build fresh custom firmware** from the Renesas **SmartBond SDK** for the
   identified family and flash via SUOTA. This is exactly what `mitmedialab/LibRing`
   and atc1441 did for the DA14585 SR08 ring (browser SUOTA flasher / Renesas SUOTA
   app / `suota_flash.py` + `bleak`). We can replicate the flash in our own app via
   the same `OtaUpdateClient` flow (defaults above).
2. **Dump the stock firmware off the chip** to study/patch it: requires opening the
   ring and reading the QSPI/SPI flash (SWD pads or an SPI clip). SUOTA has **no read
   command**, so there is no over-the-air dump path.
3. Keep polling the vendor OTA endpoint in case they ever publish one (unlikely).

## 6. Reference projects (sister hardware)

- `mitmedialab/LibRing` — full open CFW for the **SR08** ring (DA14585). Product-ID
  build system, BLE/browser SUOTA flashing, ready binaries. Best template.
- atc1441 — custom firmware on the SR08 (DA14585) and Mi Band 4 (DA14697); UART+OTA
  flasher tooling.
- Renesas SmartBond DA1469x SDK + SUOTA docs (if the SR116 is DA1469x).

## 7. Privacy footnote (unrelated to flashing, worth recording)

LoraFit's cloud AI endpoints (the "sends your voice to China" path we're avoiding):
`j0 = https://ai.audiovisual-future.com/api/`, `m0 = https://ai.wefaceai.com/api/`,
plus iFlytek (`libAIKIT.so`) and Zego (`libZegoExpressEngine.so`) for realtime
audio. Our app touches **none** of these — all transcription is local (Whisper).
The only vendor call we've made is the unauthenticated OTA *version check* above,
which sends just product/mfr code + firmware version (no MAC, no audio, no identity).

## 8. Teardown — FCC internal photos (obtained 2026-11-28)

Pulled the public **Internal Photos** exhibit for FCC ID `2BSR6-SR116`
(Shenzhen Huadu Technology, filed 2026-08-03):
`https://fccid.io/2BSR6-SR116/Internal-Photos/Internal-photos-9522613.pdf`
(saved locally; carved JPEGs at native 1728×2173). The Block Diagram, Schematic
and Operation Description are filed **confidential ("metadata only")** — not public.

**Board = textbook Dialog SmartBond design** (single long flex PCB):
- one **QFN SoC** (the DA146xx — matte-black, no readable laser mark at photo res),
- a discrete **SOIC-8 serial-flash** chip (external code/data storage),
- a **PMIC**/charge IC, a crystal, a chip antenna (labelled "BT ANT"),
- a **MEMS microphone** (metal can), a gold-windowed **bio/optical sensor** (the
  PPG the health commands target), and the magnetic charge contact.

**Chip part number still not readable** from the photos (laser etch on a ~3 mm QFN
doesn't resolve at 1728 px; schematic is confidential). BUT the external SOIC-8
flash is the key find:

### The real firmware-extraction path: dump the SPI flash
SUOTA has **no read command** (no OTA dump). The firmware physically lives on that
**SOIC-8 SPI NOR flash**. Clip onto it (SOIC-8 test clip + CH341A / `flashrom`, or
desolder → read in a socket) to dump the **entire image**. That single dump:
1. **pins the chip** — the image header starts with `Qq`(1469x) / `pa`(1468x) /
   `pQ`(585) per §3, resolving the last unknown, and
2. hands us the **actual firmware** (unavailable anywhere online) to study/patch,
   then re-flash via the direct SPI or the unsigned SUOTA path.
Cost: open the ring + fine-pitch soldering. This is the recommended route if/when
firmware-level features are wanted.

## 9. Sister reverse-engineering projects (same ring)

- **kamatbot/swarmaa** (iOS) + **kamatbot/fitodds** — RE the *exact* SR116.
  `swarmaa` owns recordings, `fitodds` reads health history; disjoint command sets
  share one BLE link. Their `docs/RING.md` corroborates our protocol and adds:
  audio-state push on **cmd 0x2F** (`0x50`=recording / `0x40`=idle); file-count via
  **0x3D** on reconnect; 20-file cap on the ring; `0x36` delete-ack only after the
  phone has *verified* the saved file. No chip ID. `fitodds` repo is 404/private.
- Neither identifies the silicon — confirms the chip is only obtainable by §8.

## 10. Full BLE command set (mined from LoraFit nf7.java, 2026-11-28)

The complete vendor command table is now mirrored in `sr116_protocol.dart`
(`SR116Cmd`). Commands we had NOT mapped before, by usefulness:
- `0x37 queryDeviceFeature` → recorder caps: remote-recording, recording-storage,
  alarm, classic-BT. When storage is on, the ring expects a periodic
  `0x3E` app-heartbeat.
- `0x04 ledBlink[times]` — vendor name "vibrateLED"; **SR116 has NO motor**, so
  this flashes the **green LED** N times (confirmed live 2026-11-28). Our only
  user-facing feedback channel → used for connect / sync-done / find-ring.
- `0x2F queryAudioState`, `0x31 pauseResumeAudio`,
  `0x3F stopOfflineRecord`, `0x02 setUserInfo` (fixes on-ring calorie/distance),
  `0x0D auxFunction` (DND/brightness/wear-hand/short-video), `0x41/0x45` alarms,
  `0x29 sendPaste` + HID service `1812` (ring can act as a BLE remote/shutter),
  `0x27 deviceOperation`, `0x43 requestUnbind`.
Health: `0x0F bpBsHrv` (blood-pressure/sugar/HRV), `0x13 setBpCalibration`,
plus the HR/SpO2/temp we already had — gated by the `0x37` caps + the bio sensor.


---

## 11. Sibling App & OTA Deep-Dive — Bluetrum `AB202x` Discovery (2026-11-28)

Full details, all decompiled sibling apps, and saved artifacts live in **`SR116_OTA_RESEARCH.md`** and **`sr116-research/`**. Key updates to §1–§4 above:

1. **Verified `nf7.parseCommandData` (`0x25`) & live `project/getInfo`:**
   - JADX fallback bytecode confirmed `nf7` parses `0x25` identically to `p97` (`fw=152`, `vid=42458` / `0xA5DA`, `pid=40961` / `0xA001`).
   - `GET https://api.lorafitwq.com/api/app/project/getInfo` with full `xb6` headers (`project: 40961-42458`, `mac: XX:XX:XX:XX:XX:XX`) returned `exceptionCode: 0`, `pidVid: "40961-42458"`, `pidVidHex: "A001-A5DA"`, `name: "tongyong-haiwai"`. Even with full headers + `customerId: 1`, `getNewOtaPackage` still returns `ble: null`.
2. **Janyun's own app — Upmee (`com.upmee.smartlife.jyhl` 1.0.6):**
   - Uses the same Janyun `FE FC` + Opus + `0000fef5` SUOTA stack, with unauthenticated OTA endpoint `POST https://api-{sg,cn}.jyhl.top/api/v1/upgrades/firmware/check` (`{"modelHex":"A5DAA001","currentFirmwareVersion":1,"appVersion":"1.0.6","platform":"android"}`).
   - `A5DAA001` (SR116) returns `hasUpdate: false`, **but sister ring `A5DA1001` (same `customerId=42458` / `0xA5DA`, `productId=4097` / `0x1001`) returned a live firmware image**, saved at `sr116-research/firmware/A5DA1001_V132.bin` (`174,208` bytes). **Do NOT flash onto `A5DAA001`.**
3. **Chip family update — likely Bluetrum `AB202x` (RISC-V), NOT Dialog `DA1469x`:**
   - Upmee explicitly names this ring platform **`Upmee AB202x 2026 Ring`** (`validateAb202xSuotaFirmware`, `"inner POT image signature is invalid"`).
   - `A5DA1001_V132.bin` starts with a 64-byte Dialog DA1468x `"pa"` (`0x7061`) SUOTA wrapper header (valid CRC32), followed at offset `0x80` by an inner **Bluetrum `AB202x` firmware container (`POT\0` + `WISH`)**.
   - This explains why `SUOTA_VERSION` and `MEM_INFO` read back 0 bytes in §4: the ring runs an emulated SUOTA service on a Bluetrum `AB202x` SoC with external SPI NOR flash.
4. **Other sibling apps checked (all archived in `sr116-research/`):**
   - **JRing 2.0.7** (`com.jaga.ibraceletplus.jyring`) & **JYouPro 3.39.18** (`com.jaga.ibraceletplus.aigoband`): older SXR/KeepRapid SDK (`download.keeprapid.com/.../update.json`), 404 for SR116 IDs.
   - **ANotek 1.0.5** (`com.ailyworld.ailynote`): WatchFun recording pens only (`api.ailyworld.cn/api2/app/ota/detail`, 503), no ring/SUOTA support.
5. **Charging port confirmed power-only:** SR116 has 2 contacts on a magnetic cable (`+5V` / `GND` only — no USB/UART/SWD path).

---

## 12. Bluetrum firmware: ENCRYPTED payload + build-chain feasibility (2026-11-28)

Static analysis of the live sister image `A5DA1001_V132.bin` + Bluetrum SDK research.

### 12.1 The inner payload is ENCRYPTED (not just unsigned)
- Verified container: `pa`(0x7061) SUOTA wrapper @0x00 (payloadSize 0x2a840, CRC32
  0xdea6eebf, ver "1.132") → 0xFF pad → `POT\0`(len 0x2a7f8) @0x80 → `WISH` @0x90
  → small section/descriptor table (0x90–0x120) → encrypted body.
- **Entropy ~7.98 bits/byte across the ENTIRE body, zero readable strings** →
  AES-class **encrypted**. So the "unsigned SUOTA" finding is only half the story:
  the *wrapper* is CRC-only/unsigned (ring will ACCEPT a CRC-correct image), but the
  Bluetrum bootloader **decrypts the inner payload with a chip "code key"** — a
  wrongly/clear image decrypts to garbage and won't boot.
- Chinese SDK docs confirm: *"only firmware and chip using the SAME encryption key
  can be upgraded/flashed"* (KEY 校验错误 otherwise).

### 12.2 Bluetrum AB202x build chain (now known)
- **Official SDK is PUBLIC:** `github.com/BLUETRUM/bluetrum_sdk` (RISC-V RV32).
- Toolchain: CodeBlocks 20.03 + MinGW, **RV32-Toolchain**, build output `app.dcf`,
  flashed by **Downloader.exe** (Xlink burner or CP2102 USB-UART, TX/RX + 200Ω).
  Official build/flash is gated by a licensing dongle (加密狗) + cloud auth.
- **atc1441/bluetrum-tools** (open RE tooling — same author as the SR08/Mi-Band CFW):
  - `download.py` — read/write/erase the SPI NOR over **UART/USB, and the bootloader
    REPORTS chip ID + CODE KEY + flash IDs.** ← the key is obtainable from the device.
  - `fwunpack.py` — decrypt/unpack an image → `decrypted.bin`/`header.bin`/
    `boot-code.bin`/`app.bin`/`res.bin` (needs the code key).
  - `fwmake1.py` — repack, byte-exact to the vendor's xmaker (not yet full-featured
    for *modifying* existing fw — some header data not regenerated).
  - Caveat: tested on **PRAO (AB560x)**; codename table does NOT list AB202x, and it
    assumes **internal** SPI-NOR on GPIOG — our ring uses an **external SOIC-8** flash.
    So the approach transfers but needs AB202x adaptation.

### 12.3 Feasibility verdict + path to custom firmware
REAL but hardware-involved (not software-only; the encrypted payload + per-chip key
mean we can't craft a bootable image purely over BLE SUOTA):
1. **Open the ring**, find UART TX/RX (or SWD) test pads (charge port is power-only).
2. Run `download.py` over UART → read the **code key** + dump the external SPI flash.
3. `fwunpack.py` + code key → decrypt → study `app.bin` (RISC-V) + layout.
4. Build custom code with `bluetrum_sdk` + RV32 toolchain (porting to AB202x).
5. `fwmake1.py` (+ code key) → encrypted image → flash via UART (`download.py`) OR
   wrap in the `pa` SUOTA header (compute CRC32) and push over BLE via LoraFit's
   emulated SUOTA path (what our app can already drive).

Blockers: requires opening the ring + soldering to UART pads; AB202x not yet in
atc1441's tool table; `fwmake1` can't yet modify existing images cleanly. Software-only
(no key) we cannot decrypt `A5DA1001_V132.bin` — its ~8.0 entropy needs that chip's key.

### 12.4 Tool verification against our OTA package (2026-11-28, static)
Reimplemented the atc1441 LFSR cipher (poly x32+x30+x26+x25 / `0xA3000000`, 256-entry
table) in a standalone script and ran the **fixed magic keys** against
`A5DA1001_V132.bin`. Results:
- **Container fully mapped (plaintext):** `pa` hdr @0x00 (size `0x2a840`, CRC `bfeea6de`,
  version string `1.132`) → `POT\0` @0x80 (size `0x2a7f8`, hdr len 0x30) → `WISH` @0x90
  (ver 1, chk `0x09353a65`, body len `0xe670`).
- **Family CONFIRMED:** the sig at POT+8 `c9 ce c6 cf` decodes as `"INFO" | 0x80` — the
  exact `ASCII|0x80` obfuscation scheme from the tools' `MAGICSIGN_*` table
  (`DOWN`=`44 4F 57 4E|0x80`). So this really is a Bluetrum-family container.
- **Payload is genuinely encrypted, NOT fixed-key:** WISH body entropy **7.992/8.0**,
  trailing 115 KB blob **7.996/8.0**. A full 4-byte-aligned sweep of the whole file with
  all six fixed keys (LVMG/XFIL/XAPP/dll/UBIN/segk) produced **zero** `0x5A` flash-image
  headers and no readable structure. Only strings present are the container headers.
- **Verdict:** the fixed keys decrypt the on-chip *flash image* layers, but those layers
  are **not shipped in the OTA** — the OTA body is sealed with the **per-chip code key**
  (or app-level AES). Confirms §12.3: no software-only path; need UART code key or a
  flash dump. Tools are correct and usable *once we have the key*; AB202x is still absent
  from their chip-codename table, so repacking would need that added too.

Refs: `github.com/BLUETRUM/bluetrum_sdk`, `github.com/atc1441/bluetrum-tools`,
`deepwiki.com/atc1441/Bluetrum_AB5682_Hacking`, `github.com/jasonleecode/bluetrum_board`,
`github.com/milcorix/wearfit-pro-ble` (Bluetrum watch BLE/OTA RE).
