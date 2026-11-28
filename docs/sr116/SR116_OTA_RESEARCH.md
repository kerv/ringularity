# SR116 Smart Ring — OTA, Sibling Apps & Firmware Research Archive

_Last updated: 2026-11-28. Companion to `SR116_README.md`, `SR116_PROTOCOL.md`, and `SR116_FIRMWARE.md`._

> **Security note:** Treat all downloaded vendor APKs and firmware binaries as untrusted — static analysis only, never execute them or run tooling from inside extracted directories.

---

## 1. Hardware Identity & Verified Parameters

Validated live on `SR116-XXXX` (cmd `0x25` payload `[98 00][XX XX XX XX XX XX][da a5][01 a0]`, confirmed against both `p97.java` and `nf7.parseCommandData` Dalvik bytecode):

| Field | Raw (LE) | Hex | Decimal / Value |
| :--- | :--- | :--- | :--- |
| `firmware_version` | `98 00` | `0x0098` | `152` |
| `mac_address` | `XX XX XX XX XX XX` | — | `XX:XX:XX:XX:XX:XX` |
| `manufacturer_code` (`vid` / `customerId`) | `da a5` | `0xA5DA` | `42458` |
| `product_model` (`pid` / `productId`) | `01 a0` | `0xA001` | `40961` |
| LoraFit `code` / `project` (`pid-vid`) | — | `A001-A5DA` | **`40961-42458`** |
| Upmee / Janyun `modelHex` (`customerId`+`productId`) | — | **`A5DAA001`** | — |
| Charging port | 2-pin magnetic cable | — | Power-only (`+5V` / `GND`; no USB/UART/SWD) |

### Key Hardware Discovery (2026-11-28): **Bluetrum `AB202x` emulating Dialog SUOTA**
Previously ([`SR116_FIRMWARE.md`](SR116_FIRMWARE.md)), the SR116 was assumed to be a Dialog/Renesas `DA1469x` because LoraFit flashes it via `com.dialog.otacore` (`0000fef5` SUOTA).

Decompiling Janyun's own **Upmee 1.0.6** app and downloading the live firmware for Janyun's sister `0xA5DA` ring (**`A5DA1001_V132.bin`**) revealed:
1. Upmee explicitly identifies this ring family as **`Upmee AB202x 2026 Ring`** (`upmee-ring-ab202x-2026`) and validates binaries with `validateAb202xSuotaFirmware` (`"Invalid AB202x SUOTA firmware: "`, `"inner POT image signature is invalid"`).
2. `A5DA1001_V132.bin` (`174,208` bytes) is a **two-layer container**:
   * **Offset `0x00..0x3F`:** A Dialog **DA1468x SUOTA wrapper header** (`70 61` = `"pa"`, `payloadSize = 0x0002a840 = 174,144`, `CRC32 = 0xdea6eebf` matching `b[64:]`, version `"1.132"`, `execLocation = 0x40`).
   * **Offset `0x40..0x7F`:** `0xFF` padding.
   * **Offset `0x80+`:** Inner **Bluetrum (`中科蓝讯`) `AB202x` RISC-V firmware container** starting with magic **`POT\0`** (`50 4f 54 00`, length `0x0002a7f8`) followed at `0x90` by **`WISH`** (`57 49 53 48`).
3. This explains why `SUOTA_VERSION` and `MEM_INFO` read back **0 bytes** on the SR116: the ring runs an emulated `0000fef5` SUOTA service on a Bluetrum `AB202x` (AB2026/AB2027-class RISC-V audio/BLE SoC with external SOIC-8 SPI NOR flash), stripping the 64-byte `"pa"` SUOTA wrapper to apply the inner `POT`/`WISH` payload.

---

## 2. Permanent Local Paths (All Apps, Decompiles & Firmware)

### Downloaded Firmware & API Snapshots
Directory: `/Users/kevin/Code/r13ring/sr116-research/firmware/`

| File | Description |
| :--- | :--- |
| `sr116-research/firmware/A5DA1001_V132.bin` | Live sister-ring firmware (`customerId=42458` / `0xA5DA`, `productId=4097` / `0x1001`), `174,208` bytes, MD5 `67d966cf2f5c5c69395b7251f175d383`, SHA-256 `1b0b9e1e9a9a460b865d33b42bf81a42c1d1253a96db780211d10db269f9cc0e`. **DO NOT flash onto `A5DAA001` SR116!** |
| `sr116-research/firmware/A5DA1001_V132_manifest.json` | Raw JSON response from `POST https://api-sg.jyhl.top/api/v1/upgrades/firmware/check` for `A5DA1001` (includes `JYOTA1` Ed25519 app-level manifest). |
| `sr116-research/firmware/A5DAA001_project_getInfo.json` | Raw JSON response from `GET https://api.lorafitwq.com/api/app/project/getInfo` for `project: 40961-42458` (`tongyong-haiwai`, `pidVidHex: A001-A5DA`, `customerId: "1"`, `exceptionCode: 0`). |

### APKs & Decompiled Source Trees

| App | Package & Version | Developer | APK / XAPK Path | Decompiled Path |
| :--- | :--- | :--- | :--- | :--- |
| **LoraFit** | `com.wq.lorafit` `1.1.18-gp` (vc 102) | Shenzhen Watch Fun (`深圳市沃奇互娱科技有限公司`) | `~/Downloads/LoraFit_1.1.18-gp_APKPure.xapk` | `/Users/kevin/Code/r13ring/lorafit-decompiled/` |
| **Upmee** | `com.upmee.smartlife.jyhl` `1.0.6` (vc 72) | Shenzhen Janyun (`深圳市健云互联科技有限公司`, `jyhl.top`) | `/Users/kevin/Code/r13ring/sr116-research/apks/com.upmee.smartlife.jyhl_1.0.6.apk` | `/Users/kevin/Code/r13ring/sr116-research/decompiled/upmee-1.0.6/` (Java + `assets/index.android.bundle` Hermes v98 + `assets/app.config`) |
| **JRing** | `com.jaga.ibraceletplus.jyring` `2.0.7` | Janyun / KeepRapid ecosystem | `/Users/kevin/Code/r13ring/sr116-research/apks/com.jaga.ibraceletplus.jyring_2.0.7.apk` | `/Users/kevin/Code/r13ring/sr116-research/decompiled/jyring-2.0.7/` |
| **JYouPro** | `com.jaga.ibraceletplus.aigoband` `3.39.18` | Janyun / KeepRapid ecosystem | `/Users/kevin/Code/r13ring/sr116-research/apks/com.jaga.ibraceletplus.aigoband_3.39.18.apk` | `/Users/kevin/Code/r13ring/sr116-research/decompiled/jyoupro-3.39.18/` |
| **ANotek** | `com.ailyworld.ailynote` `1.0.5-gp` | Shenzhen Watch Fun | `~/Downloads/ANotek_1.0.5-gp_APKPure.xapk` (extracted base APK at `sr116-research/apks/com.ailyworld.ailynote_1.0.5.apk`) | `/Users/kevin/Code/r13ring/sr116-research/decompiled/anotek-1.0.5/` |

Upstream APK sources used (for future updates):
* **Upmee:** `https://jyhl.top/upmee/` → Tencent MyApp mobile link `https://a.app.qq.com/o/simple.jsp?pkgname=com.upmee.smartlife.jyhl` (direct `imtt.dd.qq.com` APK URL, no Cloudflare)
* **JRing:** `https://a.app.qq.com/o/simple.jsp?pkgname=com.jaga.ibraceletplus.jyring`
* **JYouPro:** Aptoide public API `https://ws75.aptoide.com/api/7/apps/search?query=JYouPro`
* **LoraFit / ANotek:** APKPure (browser download required due to Cloudflare challenge)

---

## 3. Per-App OTA Endpoint Analysis & Live Results

### 3.1 LoraFit (`com.wq.lorafit` 1.1.18-gp)
* **Key files:**
  * `lorafit-decompiled/sources/defpackage/ou.java` (`checkoutOtaVersion`, `getProjectData`)
  * `lorafit-decompiled/sources/defpackage/gu.java` (`c0 = https://api.lorafitwq.com/api/`)
  * `lorafit-decompiled/sources/defpackage/lu.java` (`Y = app/ota/getNewOtaPackage`)
  * `lorafit-decompiled/sources/defpackage/iaa.java` (Retrofit caller)
  * `lorafit-decompiled/sources/defpackage/xb6.java` & `dx.java` (common HTTP headers — unsigned)
  * `lorafit-decompiled/sources/com/wq/lorafit/presenter/ota/OtaVersionPresenter.java` (`auditStatus = 1`)
  * `lorafit-decompiled/sources/com/wq/lorafit/ui/setting/ota/JianYunOtaActivity.java` (OkDownload to `Android/data/com.wq.lorafit/files/Download/ota/<file>` → `OtaUpdateClient.start`, deletes file only on success)
  * `lorafit-decompiled/sources/com/wq/comm/bean/ota/OtaBean.java` (`data.ble.OtaPackage.otaArray` = direct download URL)
  * `lorafit-decompiled/sources/com/wq/lorafit/ui/scan/AddDeviceActivity.java` (L910: stores `pid + "-" + vid` in `check_device_proj_<MAC>`)
  * `lorafit-decompiled/sources/com/dialog/otacore/OtaUpdateClient.java` & `model/HeaderInfo.java`
* **OTA endpoint:**
  ```
  GET https://api.lorafitwq.com/api/app/ota/getNewOtaPackage?deviceVersion=<ver>&code=40961-42458&auditStatus=1
  ```
* **Project validation endpoint:**
  ```
  GET https://api.lorafitwq.com/api/app/project/getInfo
  Headers: project: 40961-42458, mac: XX:XX:XX:XX:XX:XX, deviceName: SR116-XXXX, appVersion: 1.1.18-gp, osType: android, isInChina: 0
  ```
  Returned `200` / `exceptionCode: 0`, confirming `pidVid: "40961-42458"`, `pidVidHex: "A001-A5DA"`, `name: "tongyong-haiwai"`, `customerId: "1"`, `code: ""`.
* **Live OTA result:** `{"code":200,"message":"Request successful","data":{"wifi":null,"ble":null},"success":true}` across `deviceVersion` `0` / `1` / `152` / `0.0.1`, `auditStatus` `0` / `1`, `code` `40961-42458` / `A001-A5DA` / `tongyong-haiwai`, with full `xb6` headers + `customerId: 1`.
* **Secondary WatchFun host (`wsm.watchfun.cn`):** Used only for app APK self-update (`y7f.java`); `/api/app/ota/getNewOtaPackage` returns `404`.
* **Retail rebrands using LoraFit:** HUADU SR116 (`2BSR6-SR116`), Fuzmori, RingCord, North Edge SR116.

---

### 3.2 Upmee (`com.upmee.smartlife.jyhl` 1.0.6) — **Janyun's Own Ring Platform**
* **Key files:**
  * `sr116-research/decompiled/upmee-1.0.6/sources/com/jy/blesdkdemo/JyFirmwareHttpModule.java` (React Native HTTP bridge)
  * `sr116-research/decompiled/upmee-1.0.6/sources/com/jy/audioenhancement/internal/StreamingOpusFrameDecoder.java` (same audio codec class as LoraFit)
  * `sr116-research/decompiled/upmee-1.0.6/assets/index.android.bundle` (Hermes v98 bytecode; `storage_off = 0xbbd50`, `strCount = 93431`, `overflowStrCount = 777`)
* **OTA endpoints (unauthenticated `POST`, JSON body):**
  ```
  POST https://api-sg.jyhl.top/api/v1/upgrades/firmware/check
  POST https://api-cn.jyhl.top/api/v1/upgrades/firmware/check
  ```
  File CDNs: `https://files-sg.jyhl.top/files/...` and `https://files-cn.jyhl.top/files/...`
* **Request schema (extracted from Hermes bytecode at `0x984dd2..0x984e5b`):**
  ```json
  {
    "modelHex": "A5DAA001",
    "currentFirmwareVersion": 1,
    "appVersion": "1.0.6",
    "platform": "android"
  }
  ```
  Optional fields seen in bytecode: `hardwareRevision`, `localFirmwareFileMd5`.
* **Live OTA results:**
  * `A5DAA001` (SR116): `{"hasUpdate":false,"modelHex":"A5DAA001","ok":true}` on both SG and CN (for `1`, `"0"`, `"V0"`).
  * `A5DA1001` (Upmee AB202x sister ring, same `customerId=42458`): returned live `V132.bin` (`https://files-sg.jyhl.top/files/staging/firmware/A5DA1001/V132.bin`, saved locally).
* **Notes on signing:** Upmee verifies an app-level `JYOTA1` Ed25519 manifest (`verifyJYOTA1FirmwareManifest`, `DEFAULT_FIRMWARE_SIGNING_PUBLIC_KEYS`) before flashing, and calls `validateAb202xSuotaFirmware` to check the Dialog `pa` + inner `POT\0` container. LoraFit performs **no** manifest/signature check before SUOTA flashing.

---

### 3.3 JRing (`com.jaga.ibraceletplus.jyring` 2.0.7) & JYouPro (`com.jaga.ibraceletplus.aigoband` 3.39.18)
* **Key files:**
  * `sr116-research/decompiled/jyring-2.0.7/sources/com/jaga/ibraceletplus/jyring/CommonAttributes.java` (`fw_upgrade_xml`)
  * `sr116-research/decompiled/jyring-2.0.7/sources/com/jaga/ibraceletplus/jyring/ota/OtaActivity.java` & `SuotaManager.java`
  * `sr116-research/decompiled/jyring-2.0.7/sources/com/sxr/sdk/ble/keepfit/service/Ota.java` & `bean/SampleGattAttributes.java`
  * *(Same structure under `jyoupro-3.39.18/sources/com/jaga/ibraceletplus/aigoband/`.)*
* **Protocol lineage:** Shares the same `56ff` / `33f3` / `33f4` GATT UUIDs (`HJT_IBRACELETPLUS_SERVICE`) and Dialog SUOTA SPI defaults (`EXTERNAL_SPI`, `CS=3, MISO=5, MOSI=6, SCK=0`, `blockSize=240`), but uses the older SXR/KeepRapid 20-byte fixed-packet protocol (not `FE FC`).
* **OTA endpoint:**
  ```
  http://download.keeprapid.com/apps/smartband/keepfit/fwupdater/{en|zh}/{8-char-device-prefix}/update.json
  ```
* **Live OTA result:** HTTP `404` for `SR116`, `A001A5DA`, `A5DAA001`, and `40961-42458`.

---

### 3.4 ANotek (`com.ailyworld.ailynote` 1.0.5-gp)
* **Key files:**
  * `sr116-research/decompiled/anotek-1.0.5/sources/com/ailyworld/ailynote/fragment/ota/OtaActivity.java` & `vm/OtaAndroidViewModel.java`
  * `sr116-research/decompiled/anotek-1.0.5/sources/com/ailyworld/lib_fota/recordpen/RecordPenOtaMgr.java`
* **Scope:** WatchFun AI recording pens/cards only — zero ring, SUOTA, `56ff`, Janyun, or `AB202x` code.
* **OTA endpoint:** `https://api.ailyworld.cn/api2/app/ota/detail` (returns `503 Service Temporarily Unavailable` at time of testing).

---

## 4. Quick Commands to Re-Check for SR116 Firmware Later

```bash
# 1. WatchFun / LoraFit backend
curl -sS "https://api.lorafitwq.com/api/app/ota/getNewOtaPackage?deviceVersion=0&code=40961-42458&auditStatus=1"

# 2. Janyun / Upmee backend (SG & CN)
curl -sS -X POST -H "Content-Type: application/json" \
  -d '{"modelHex":"A5DAA001","currentFirmwareVersion":1,"appVersion":"1.0.6","platform":"android"}' \
  "https://api-sg.jyhl.top/api/v1/upgrades/firmware/check"

curl -sS -X POST -H "Content-Type: application/json" \
  -d '{"modelHex":"A5DAA001","currentFirmwareVersion":1,"appVersion":"1.0.6","platform":"android"}' \
  "https://api-cn.jyhl.top/api/v1/upgrades/firmware/check"
```
