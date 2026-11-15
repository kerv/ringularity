# R13 Smart Ring — Hardware, Protocol & Firmware Notes

Everything we've reverse-engineered about the Manridy/ECTRI **R13** smart ring,
the hardware it runs on, its Bluetooth protocol, and the firmware. This is the
reference behind the **Ringularity** app (`lib/r13/`).

> Status as of 2026-11-14. The ring was updated to firmware **V1.4.0** during
> this work. All findings verified against a real ring (MAC `D9:18:60:70:03:0E`)
> unless noted.

---

## 1. What this ring is

- **Product:** "R13" smart ring, sold under the **Manridy / ECTRI** (`com.manridy.ectri_man`) brand. Vendor backend: `open.manridy.top`.
- **Vendor firmware id:** `9042` (this is how the vendor server identifies the model).
- **Form factor:** ring with a small display (shows clock, battery, a camera "CA" screen, and a find-device battery icon). **No vibration motor.**
- **Sensors:** optical HR/SpO2/HRV, accelerometer (steps/sleep), skin-temperature (reported but unused on this unit).

### 1.1 The chip

The ring runs on an **OnMicro OM6621P** (昂瑞微) BLE SoC. Identified from the
firmware (the `OB_` BLE-stack string prefix is OnMicro's, and the firmware's
`VECTOR_TABLE[10] == 0x46533252` "run-on-flash" magic is OM6621-specific), then
confirmed against the OM6621P datasheet (RAM size matches the firmware's stack
pointer).

| | |
|---|---|
| Core | ARM Cortex-M4F, up to 128 MHz |
| RAM | 392 KB SRAM (+16 KB I-cache) |
| Flash | 1–2 MB SPI flash (XIP) |
| Radio | BLE 5.1, Nordic nRF51-compatible 2.4 GHz |
| Why it mimics Nordic | OnMicro chips are nRF-compatible, so the ring clones **Nordic's DFU service** (`fe59`) for updates |

Notes:
- The `fe59` DFU service made it *look* like a Nordic ring, but it is not — it's an OnMicro part cloning the Nordic DFU interface.
- The other Manridy rings are **different chips**: R1/R2/R3/R5/R6/MR6 use an "HB220-4" board (flash base `0x10000000`); EC01/EC02/BRT use genuine Nordic nRF52 (signed DFU). The R13 is its own platform. None share the R13's chip, so none of their symbols transfer.

---

## 2. BLE connection

| | |
|---|---|
| Command/write service | `f000efe0-0451-4000-0000-00000000b000` |
| Write characteristic | `f000efe1-...` |
| Notify characteristic | `f000efe3-...` |
| DFU service | `fe59` (Nordic Secure DFU clone), buttonless char `8ec90001-f315-...` |
| HID service | `1812` (standard BLE HID — used by gesture mode) |

All app commands are **20-byte** packets starting with `0xFC`. Notifications from
the ring echo the command byte first. See `lib/r13/r13_protocol.dart` for the
authoritative parser.

### 2.1 Command reference (host → ring)

| Command | Bytes | Purpose |
|---|---|---|
| Battery | `FC 0F 06` | Battery % + charging |
| Device info | `FC 0F 05` | Firmware version + vendor fw_id |
| Today activity | `FC 03 07` | Steps / distance / calories (NB: `FC 03 00` returns zeros) |
| Set clock | `FC 00 …` | BCD date/time |
| Health history | `FC <metric> <sub>` | sub: 0=last, 1=history, 2=count (steps: 2=count,4=data) |
| Live measure | `FC 09 <type>` | 2=HR, 6=SpO2, 9=stress, 11=HRV, 0=stop |
| Sleep tracking | `FC 0F 65 …` | **Rejected** (0x8F 0x65) — always-on, no setting |
| Camera mode | `FC 19 81` / `80` | Enter/exit camera remote ("CA" screen) |
| Find ring | `FC 10 00 01` | Lights the screen (no motor) |
| Gesture (HID) | `FC 5E 61 03 <m>` | 01=video,02=book,07=camera,0A=music (+checksum byte) |
| Time format | `FC 18 00 <h>` | 0=24h, 1=12h (**needs fw ≥ 1.4.0**) |
| User profile | `FC 06 …` | weight/height/sex/age |
| Goals | `FC 07 0D …` | step goal |
| Auto HR | `FC 22 …` | periodic HR interval |
| Auto SpO2 | `FC 63 …` | periodic SpO2 interval |

### 2.2 Health metric codes (`<metric>`)

`0A`=HR, `12`=SpO2, `5D`=stress, `64`=HRV, `40`=temperature, `0C`=sleep, `1A`=steps.

### 2.3 Protocol quirks (hard-won)

- **Steps need `FC 03 07`**; `FC 03 00` returns zeros.
- **History is drained on read** — pages of 63 records; must be persisted immediately. App keeps requesting pages until done.
- **Timestamps:** health records use BCD dates; hourly step records use big-endian unix seconds in local wall time; the battery packet's time is decimal, not BCD.
- **Live samples:** HR & SpO2 stream type-3 samples ~1/s during `FC 09`; HRV only updates via polling "last"; **stress always returns 0** (unsupported).
- **Sleep stages:** 1=deep, 2=light, 3=awake, 4=REM. Tracking is always on.
- **Data before the clock was first set is untrustworthy** (the ring shipped ~10 months off).

---

## 3. Feature support matrix (what actually works on R13)

| Feature | Status |
|---|---|
| Steps / distance / calories | ✅ |
| Heart rate, SpO2 (live + history) | ✅ |
| HRV (poll only) | ✅ |
| Sleep tracking + stages | ✅ always-on |
| Battery | ✅ |
| Light-up "find ring" | ✅ (no vibration — screen lights instead) |
| 12/24-hour clock | ✅ **on fw 1.4.0** (1.3.9 ignored it) |
| In-app firmware update | ✅ (see §5) |
| Stress | ❌ ring returns 0 (app shows a derived estimate) |
| Skin temperature | ❌ no data |
| Phone notifications / custom message to screen | ❌ `FC 08` rejected by firmware |
| Gesture control (HID remote) | ⚠️ works but detection is a single unreliable flick; disabled by default |
| Raw accelerometer stream (`FC 0F 12`) | ❌ returns zeros |

---

## 4. Firmware

- **Format:** ARM Cortex-M Thumb-2, ~240 KB, **loads at `0x404000`**, stack top `0x20010e60`, 36 peripheral IRQs.
- **Security:** **unsigned and unencrypted.** The DFU init packet (`firmware.dat`) is only 24 bytes — magic + version + CRC32 + size, no signature. The ring cannot distinguish vendor firmware from ours.
- **Symbols:** stripped. Only ~8 debug strings survive, which let us locate three functions by name:
  - `taskButton` — button/gesture handling (**the flick-detection code**)
  - `mrd_battery_get_average` — battery averaging
  - the BLE GAP event handler (the `OB_GAP_EVT_*` logs)
  - (developer tag left in logs: "liangzhi")

### 4.1 Memory map (from OM6621 SDK User Guide)

| Region | Range | Notes |
|---|---|---|
| ROM | `0x00100000`–`0x00114000` | Bootloader, BT stack, flash driver (in silicon) |
| Internal flash (cachable) | `0x00400000`–`0x00800000` | XIP; our app image lives here |
| — MBR | first 12 KB | **bootloader / main boot record — never overwrite** |
| — Application code | after MBR (app @ `0x404000`) | what DFU replaces |
| — Config area | BT address, device name, user config |
| — System info | 4 KB |
| Flash (non-cachable) | `0x50000000`–`0x51000000` | |
| RAM | `0x20000000`–`0x2000A000` (E) / 392 KB (P) | also aliased at `0x0` |
| EFUSE | 256 bits | user key (128b) + CP/FT calibration |

The "run on flash directly" vs "copy to SRAM" choice is set by
`VECTOR_TABLE[10]`: `0x46533252` ("R2SF") = run from flash. Our R13 firmware has
this value, so it executes in place from `0x404000`.

### 4.2 DFU package format

The vendor builds the update zip with OnMicro's `CreateFwTool.exe`:

```
CreateFwTool.exe pack firmware.bin APP <version> -o OmFw.zip
```

The zip contains `manifest.json`, `firmware.dat` (24-byte init command),
`firmware.bin` (raw image). Our R13 1.4.0 `.dat`:

```
55 DF BF 01 05 00 00 00 00 00 01 00 00 00 4D 54 00 A1 26 66 EC C1 03 00
```

Structure: `55 DF BF 01` magic · DFU version · control field · CRC32 · image
size. **This is reproducible without the vendor tool** — we can regenerate a
valid `.dat` for a modified `firmware.bin` ourselves.

---

## 5. Firmware updating (implemented in the app)

The ring uses standard **Nordic Secure DFU** (cloned). The app flashes it with
the `nordic_dfu` Flutter package, same options as the vendor app
(`keepBond`, buttonless secure DFU). See `lib/r13/r13_firmware.dart` and
**Settings → Firmware**.

Flow: read installed version (`FC 0F 05`) → query vendor (`POST
open.manridy.top/index.php/api//Goods/firmwareQuery` with `{"fw_id":"9042"}`) →
download zip → hand BLE link to DFU → flash with progress.

**Recovery / brick-safety:** DFU only replaces the **application** image; the MBR
bootloader (first 12 KB) is never touched. If a flash is interrupted, the ring
stays in DFU mode and can be re-flashed. **Verified: a full 1.4.0 flash
succeeded end-to-end and the ring recovered and reconnected.**

---

## 6. Modifying the firmware — feasibility

**It is technically open:** unsigned, unencrypted, recoverable, chip documented
(OM6621), memory map known, DFU format reproducible, flashing already working in
the app.

**What's hard:** the firmware is stripped (no symbols) and the full OnMicro SDK
(register headers, `CreateFwTool`) is **NDA-gated** — not publicly downloadable.
We have the SDK *User Guide* (`docs/vendor/OM6621E_SDK_User_Guide.txt`) with the
memory map, boot flow and DFU format, but not the peripheral register map or
display/font APIs.

Realistic difficulty:

| Mod | Effort |
|---|---|
| Flash a modified image | ✅ proven |
| Flip a constant / feature flag (if located) | 🟡 moderate — hand-disassembly to find it |
| Enable an existing-but-gated handler | 🟡 moderate — *if* the code exists in the binary |
| **Add a new screen showing an app message** | 🔴 **high** — needs the display driver + a new BLE command handler + text rendering, all RE'd from a stripped binary without the SDK's display API |

### 6.1 The "custom message screen" idea

Goal: keep all existing firmware functionality, add one screen that shows a
string sent from the app.

This is **not** low-lift, because the ring's notification command (`FC 08`) is
*rejected* by the firmware — the message-display path either isn't present or is
gated. Investigation plan (no flashing until each step is understood):

1. Locate the **BLE command dispatcher** in the disassembly (anchor via the GAP
   event handler we found) and see how `FC 08` is handled — is there a disabled
   handler, or none at all?
2. Determine whether **text/notification display code exists** in the image
   (the firmware already renders the clock, so font/draw routines exist).
3. If a gated handler exists → a small patch to enable it (moderate).
   If not → we must add a command handler that calls the display routines (hard).

Toolchain for any patch: disassemble at base `0x404000` (capstone), patch bytes,
regenerate `firmware.dat` (§4.2), repackage the zip, flash via the in-app
updater. Bootloader/MBR is never touched, so it stays recoverable.

---

## 7. Vendor resources

- **SDK User Guide (saved):** `docs/vendor/OM6621E_SDK_User_Guide.txt` (extracted from the V1.2 PDF).
- **Chip product page:** https://www.onmicro.com.cn/BLE/643.html (OM6621P)
- **Forum / tools (public):** https://bbs.onmicro.com.cn/OM6621E/184.html — Keil plugin, GCC build guide, `OmBleIspStudio` ISP tool, J-Link dump tool, config tools. **The SDK source itself requires an NDA.**
- **Firmware download (per model):** `POST https://open.manridy.top/index.php/api//Goods/firmwareQuery` with `{"fw_id":"<id>"}` → returns `version_info.iband_package` (zip URL).

---

## 8. App architecture (Ringularity)

See `lib/r13/`:
- `r13_protocol.dart` — commands + packet parser
- `r13_store.dart` — persisted series/sleep/profile (`r13_data.json`)
- `r13_controller.dart` — connection, history sync, live measurement, settings
- `r13_insights.dart` — sleep/activity/readiness scores, baselines
- `r13_firmware.dart` — vendor query + Nordic DFU flashing
- `ui/` — Today, Trends, Measure, Sleep, Settings, Firmware, Remote-test screens

Build/run: `PATH=$HOME/flutter/bin:$PATH flutter build apk --debug && adb install -r build/app/outputs/flutter-apk/app-debug.apk`. Ring packets log as `R13_PACKET [...]` in `adb logcat -s flutter`.
