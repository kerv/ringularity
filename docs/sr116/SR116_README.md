# SR116 Smart Ring — Reverse-Engineering Notes & Integration Plan

> Status: **pre-hardware intel.** All findings below are from static reverse-engineering of the
> companion app (LoraFit) decompiled 2026-11-23. The ring itself has **not arrived yet**
> (expected ~Dec 2026), so nothing here is validated against live BLE packets. Items that need
> the physical ring to confirm are marked **[CONFIRM w/ ring]**.

Companion project to the R13 work (see `docs/R13_RING.md` and the ECTRI notes). Where the R13 is
an OnMicro health ring, the SR116 is a **voice-recording** ring on a different, more capable chip.

---

## 1. Identification

| Field | Value |
|---|---|
| Product | HUADU SR116 "AI Voice Recorder Smart Ring" |
| Manufacturer | Shenzhen Huadu Technology Co., Ltd. |
| FCC ID | `2BSR6-SR116` (filing public 2026-08) |
| Radio | BLE only, 2402–2480 MHz (**no Wi-Fi / no cellular** — see §6 privacy) |
| Companion app | **LoraFit**, Android pkg `com.wq.lorafit` (v1.1.18-gp), iOS `id6762742665` |
| App publisher | Shenzhen Watch Fun Internet Technology Co., Ltd. |
| Internal product class | `PRODUCT_TYPE_SCREENLESS_RECORD_BRACELET = 6` |
| Advertised features | On-ring voice recording, HR, SpO2, sleep, ~5-day battery, offline recording 30-min auto-stop |

---

## 2. Hardware (inferred)

### SoC / BLE chip — **Dialog / Renesas DA14xxx**
Confirmed by the presence of the official **Dialog SUOTA OTA SDK** in the app
(`com.dialog.otacore.config.OtaProfile`) with the full standard SUOTA characteristic set
(service `0000fef5`). This is the canonical OTA stack for Dialog **DA145xx / DA1469x** parts.

- **Significance vs R13:** The R13 is an OnMicro OM6621P using a *cloned* Nordic DFU. The SR116
  uses a *genuine Dialog* chip + Dialog SUOTA. DA1469x-class parts are the go-to for audio
  wearables (more RAM/flash, hardware for audio). Completely different firmware toolchain.
- **[CONFIRM w/ ring]** Exact part (DA14585 vs DA1469x) and whether **secure boot / signed images**
  are enabled — read `Firmware Revision` (DIS `0x2a26`) + FCC internal photos silkscreen.

### Sensors
- Heart rate, SpO2, HRV, sleep staging (health module parses `SleepData`/`SleepStage`).
- **Accelerometer: almost certainly present** (required for sleep/activity; whole ring category
  uses 3-axis parts — BMA/ICM/LSM). **BUT the BLE protocol exposes NO raw motion/accel/step data**
  — `com.watchfun.bleManager` has zero accelerometer references. Sleep arrives **pre-computed**.
  → Same wall as the R13: **no app-side path to better sleep staging.** (This was the original
  reason we looked at the SR116; answer is "it won't help for sleep staging.")
- Microphone + on-ring storage for offline recordings.

---

## 3. Companion app (LoraFit) architecture

Multi-device white-label platform app (supports watches, rings, glasses, record-bracelets).

**Vendor packages**
- `com.watchfun.bleManager` — BLE connection + device management (`device2.CardManager2` is the facade)
- `com.watchfun.health` — health data + charts (HR/SpO2/HRV/sleep)
- `com.watchfun.translatemodule` / `translatewebsocket` — live translation
- `com.watchfun.voiceclone`, `stream_player`, `aichatmodule` — audio/AI
- `com.wq.voicenotes` — **recording UI + capture service** (`RecordActivityV2`, `RecordingService`)
- `com.wq.trans` / `transcommon` / `phototrans` — translation; `com.wq.chatai` — AI chat

**Low-level device SDK** is obfuscated: `defpackage/c97.java` and `defpackage/ba7.java` (two device
variants) implement the actual GATT protocol behind interface `jx0` / listener `p4a`.

**Native libraries** (`config.armeabi_v7a.apk → lib/`)
- `libopus.so` — Opus codec (**ring audio**)
- `libjy_audio_enhancement_sdk.so` — noise reduction + `StreamingOpusFrameDecoder`
- `libAIKIT.so` — **iFlytek (科大讯飞)** AI engine (STT)
- `libZegoExpressEngine.so` — ZEGO real-time voice (online streaming)
- `libffmpegkit.so` + `libav*.so` + `libmp3lame.so` — transcode PCM→MP3
- `libAMapSDK_MAP_*.so` — AMap/Gaode (Chinese maps)

---

## 4. BLE protocol

### Services / characteristics
| Service | UUID | Purpose |
|---|---|---|
| Main data | `0000fff0-…` | Command + data + **audio transfer** (char UUIDs **[CONFIRM w/ ring]** — likely fff1 write / fff2 notify) |
| Device Information | `0000180a-…` | Manufacturer/Model/FW/Serial (`2a29/2a24/2a26/2a25`) |
| **SUOTA (DFU)** | `0000fef5-…` | Dialog OTA — full char map below |

**Dialog SUOTA characteristics** (from `OtaProfile.java`, standard Dialog set):
```
SUOTA_SERVICE            0000fef5-0000-1000-8000-00805f9b34fb
SUOTA_MEM_DEV            8082caa8-41a6-4021-91c6-56f9b954cc34
SUOTA_GPIO_MAP          724249f0-5ec3-4b5f-8804-42345af08651
SUOTA_MEM_INFO          6c53db25-47a1-45fe-a022-7c92fb334fd4
SUOTA_PATCH_LEN         9d84b9a3-000c-49d8-9183-855b673fda31
SUOTA_PATCH_DATA        457871e8-d516-4ca1-9116-57d0b17b9cb2
SUOTA_SERV_STATUS       5f78df94-798c-46f5-990a-b3eb6a065c88
SUOTA_VERSION           64b4e8b5-0de5-401b-a21d-acc8db3b913a
SUOTA_PATCH_DATA_SIZE   42c3dfdd-77be-4d9c-8454-8f875267fb3b
SUOTA_MTU               b7de1eea-823d-43bb-a3af-c4903dfce23c
SUOTA_L2CAP_PSM         61c8849c-f639-4765-946e-5c3419bebb2a
```

### Recording / audio API (from `defpackage/c97.java`, via `CardManager2`)
```
isSupportRecord()                 -> device advertises recording capability
controlAudioMode(int)             -> start/stop recording mode            [CONFIRM arg values]
queryAudioState()                 -> current recorder state
queryOfflineAudioFileCount()      -> number of stored recordings on ring
getOfflineAudioData()             -> begin BLE transfer of stored recording(s)
pauseOrResumeAudio(int)
stopOfflineRecord()               -> stop an in-progress on-ring recording
stopOfflineRecordTransfer()       -> abort BLE transfer
clearOfflineAudioData(int)        -> delete stored recording(s)
resetOfflineTransferState()
requestMtu(int)                   -> negotiate large MTU for audio throughput
setAppUUID(String) / writeCharacteristic(gatt, char, byte[])
```
Listener `p4a`: `onAudioStateChanged(i,i,i)`, `onOfflineRecordingInProgress()`,
`onOfflineRecordingCompleted()`.

### Audio format — **Opus frames over BLE → PCM**
- `StreamingOpusFrameDecoder` is a **JNI wrapper over libopus**:
  `decode(byte[] opusBuffer, int offsetBytes, int frameCount) -> short[]` (PCM s16).
- So the ring records → **encodes Opus** → streams frames over BLE → app decodes to PCM, saves
  `.pcm`, then ffmpeg `-f s16le -ar 16000 -ac 1` → MP3.
- **[CONFIRM w/ ring]** exact Opus config (sample rate/frame size/channels — almost certainly
  **16 kHz mono**, matching the phone-side path) and the per-frame BLE packet framing.

---

## 4b. ✅ CONFIRMED ON HARDWARE (2026-11-26 — recon + decompile)

Validated against the physical ring (`SR116-XXXX`, MAC `XX:XX:XX:XX:XX:XX`, battery 100%,
mfr ID `0x594A` = "JY"). **No pairing/bond required to connect & read GATT.** MTU negotiated **512**.

### Real GATT map (differs from the decompile's generic `fff0`!)
| Service | Characteristics | Role |
|---|---|---|
| **`56ff`** | `33f3` [Write/WriteNR], `33f4` [Notify] | **Primary command + audio channel** (write→`33f3`, notify←`33f4`) |
| **`ff12`** | `ff15` [Read/WriteNR], `ff14` [Notify] | Secondary channel (bulk? — resolve which carries audio empirically) |
| **`fef5`** | full Dialog SUOTA set | **DFU / custom firmware** (confirmed) |
| `1812` | HID | **button gestures** (taps → next/prev/camera as HID consumer control) |
| `180f` | `2a19` | battery |
| `180a` | `2a50` only (PnP: vid `0x05AC`, no model/FW strings) | — |
| `1800`/`1801` | name=`SR116-xxxx`, GATT | |

### Button gestures (from the device, user-confirmed)
`1 tap` = next video · `2 taps` = prev video · `3 taps` = open camera ·
**`4 taps` = START offline recording (standalone, no app!)** · `5 press-hold` = translation + live recording.
→ We can create a test clip with the ring alone, then just pull it.

### Packet framing (`buildPacket` in `p97.java`, little-endian)
```
FE FC | cmd(u16) | totalPackets(u16) | currentPacket(u16) | dataLen(u16) | data[dataLen]
└ magic 0xFCFE                                                        (10-byte header)
```
Health sensors use a second "JieTuo" framing (`len(u16) | cmd(u8) | childCmd(u8) | data`), not needed for audio.

### Opcode table (command field; audio family = `buildPacket`)
| Cmd | Hex | Builder | Meaning |
|---|---|---|---|
| 48 | `0x30` | `controlAudioMode(action)` → data `[action,0]` | start/stop recording mode |
| 52 | `0x34` | `getOfflineAudioData()` | **request offline audio transfer** ("3400") |
| 64 | `0x40` | stop transfer | **abort/clear residual transfer** ("4000") |
| 37 | `0x25` | `getDeviceInfo()` | device info |
| 9 | `0x09` | `getSportStatus()` data `[0,0]` | status |
| — | — | `queryOfflineAudioFileCount`, `clearOfflineAudioData` | (JieTuo/other — map when building) |

### Offline-audio transfer sequence (from `c97.java` + `p97.parseAudioPacketData`)
1. Write `0x40` (stop leftover transfer) to `33f3`, wait ~1s.
2. Write `0x34` (`FE FC 34 00 01 00 01 00 00 00`) to `33f3`.
3. Ring streams multi-packet notifications on `33f4`, each payload:
   ```
   [6-byte LE device timestamp] [ N × 40-byte Opus frames ]
   ```
   (`opus_frame_size = 40`; payload must be a multiple of 40; `totalPackets`/`currentPacket` track progress.)
4. Collect all 40-byte Opus frames across packets → decode via libopus → PCM **16 kHz mono** → WAV.

### ✅✅ FULLY VALIDATED END-TO-END (2026-11-26)
Pulled a real recording from the ring and decoded it to playable audio with **zero LoraFit / zero
network**:
- Wrote `0x40` then `0x34` to `33f3`; ring streamed **52 × cmd-`0x34` packets** on `33f4` (ff14 unused).
- Parsed `[6B timestamp][40B Opus frames]` → **624 Opus frames, 100% 40-byte aligned**.
- Decoded via libopus (16 kHz mono) → **624/624 frames OK → 12.48 s** audio, RMS 251 / peak 3838 (real voice).
- **Opus config confirmed: 16 kHz mono, 20 ms frames (320 samples), ~16 kbps** (40 B/frame).
- Tooling: `lib/sr116/sr116_recon.dart` (`_Mode.pullAudio`) captures the raw `33f4` stream to
  `app_flutter/sr116_33f4.raw`; `scratchpad/decode_sr116.py` parses + decodes with a bundled
  `libopus.0.dylib`. Audio char = **`33f4`** (not `ff14`).

**This is the complete offline pipeline — reversible with zero LoraFit / zero China contact.**
Remaining empirical checks: which notify char actually carries audio (`33f4` vs `ff14`), the
`controlAudioMode` action value that arms recording (may be unnecessary since 4-taps records
standalone), and the exact Opus frame duration (self-describing at decode).

---

## 5. Audio pipelines (two modes)

1. **Offline (on-ring) recording** — record stored on the ring (30-min safety auto-stop), later
   pulled over BLE as Opus → decoded locally → uploaded to **`https://offline.watchfun.cn`** for
   transcription/translation in the stock app.
2. **Online (phone-mic) recording** — `com.wq.voicenotes` uses Android `AudioRecord`
   (16 kHz / 16-bit / mono `s16le` PCM) and streams to **`wss://ai.watchfun.cn`** via
   `VoiceWebSocketManager` for live STT/translation. The ring here is just a trigger/remote.

---

## 5a. Recording length limits

| Limit | Value | Enforced by | Notes |
|---|---|---|---|
| On-ring (offline) clip | **30 min auto-stop** | **Ring firmware** (safety) | Per clip; multiple clips stored to ring flash (`queryOfflineAudioFileCount`). Total capacity **[CONFIRM w/ ring]** |
| Phone-side (online) session | **3 hours** (`setVadTime(10,800,000 ms)`) | App VAD timeout | Per continuous session |
| Transcription time | variable quota | **watchfun cloud** (`queryVoiceNodeLimitTime` → `totalTime`/`remainingDuration`) | **Freemium cap** — free allowance + VIP/paid (WeChat pay module `com.watchfun.pay`, `openAiVipQa`) |

**Key takeaway:** the limits are mostly **artificial, not technical**. The 30-min cap is a firmware
safety auto-stop; the transcription cap is a *cloud paywall*. In our own app with local STT there is
**no quota** — you're bounded only by phone storage (online) or ring flash + the 30-min firmware
auto-stop (offline; re-triggerable, or raisable via custom firmware per §7).

---

## 6. PRIVACY — what leaves the phone, and how to stop it

**The ring cannot reach the internet by itself** (BLE-only; no Wi-Fi/cellular per FCC). *All*
cloud dependency is in the **app**, which is the good news — our own app bypasses it entirely.

**Endpoints the stock LoraFit app contacts (all China-hosted):**
```
wss://ai.watchfun.cn         live voice / translation websocket   (audio leaves phone)
https://offline.watchfun.cn  offline recording upload + STT        (audio leaves phone)
https://h5.watchfun.cn       H5 content
https://web.lorafitwq.com    web portal
doc-zh.zego.im / ZEGO SDK    real-time voice relay
```
STT engine = **iFlytek** (`libAIKIT.so`); translation websocket signed with app `appId`+`apiSecret`
(MD5, `x-request-appid` header). i.e. recordings/translations are processed **server-side in China**.

### What the watchfun cloud actually does (so we can replace it)
We don't need to *keep using* `ai.watchfun.cn` — we need to reproduce its **function**. Documented
from `BaseWebSocketManagerIPV` / `VoiceWebSocketManager` (`wss://ai.watchfun.cn`):

- **It's a streaming ASR + machine-translation relay** (wraps iFlytek server-side).
- **Auth:** HTTP headers `x-request-appid`, `x-request-timestamp`, `x-request-sign`
  (`MD5(appId + apiSecret + timestamp)`), plus target host. (We skip all of this — we won't call it.)
- **Client → server:** a JSON `websocketConfigBean` (source/target languages, etc.), then **binary
  audio frames** (`send(byte[])`), plus `{"command":"ping",...}` keepalive.
- **Server → client:** JSON messages keyed by `startTimeId`/`messageId` with `text` (transcript) and
  `targetText` (translation); callbacks `onMessageContinuous` (partial/streaming) and
  `onMessageOnce` (final per utterance) carry `sourceLanguage`, `asrString`, `asrTransString`. Also a
  `type:"audio"` path returns TTS audio.

So the contract to reproduce = **audio in → {language, transcript, translation} out, streaming**.
That's a solved problem with local/self-hosted tools.

### Replacement plan — "local" = **on the phone** (preferred), with a self-hosted fallback
Because the ring is a dumb BLE Opus source, **our app owns the whole pipeline**. Priority is
**fully on-device** so nothing leaves the phone at all:

| Stage | Stock app (China) | **On-phone (preferred)** | Self-hosted on your Linux box |
|---|---|---|---|
| Capture | BLE Opus → app | **same** (bundle `libopus`) | same |
| Decode | libopus on-device | **same** | same |
| **STT** | iFlytek cloud | **whisper.cpp** (ggml, JNI/FFI; base/small multilingual) or **Vosk** (lighter, streaming) | `faster-whisper` / `whisper.cpp` server (HTTP/WS you control) |
| **Translation** | watchfun ws | **ML Kit on-device translation** (Google, offline models, ~30 MB/lang) | **LibreTranslate** / NLLB / Marian |
| Summary/AI | watchfun / OpenAI | optional on-device LLM | your own endpoint (self-host or your Claude/OpenAI key) |

**On-phone feasibility (your priority):** whisper.cpp runs well on modern Android (Pixel 10 Pro is
plenty) — `tiny`/`base` for near-real-time, `small` for accuracy at a few-second lag; `ggml` quantized
models are 40–500 MB. ML Kit translation is fully offline after a one-time per-language model
download. This covers the SR116's core use case (meeting record → transcript → translation) with
**zero network**.

**Self-hosted option (when you want bigger models / central storage):** a thin WS/HTTP service on
your Linux box running `faster-whisper` (GPU optional) + LibreTranslate; the app streams audio to
*your* host over HTTPS/WSS you control. We can even mirror the `{startTimeId, text, targetText}`
message shape above so the app code is near-identical to the stock flow — just pointed at your box.

Net: **nothing has to touch `*.watchfun.cn`.** The only things we lose by abandoning their app are
their cloud STT tuning and their OTA firmware feed (§7) — both replaceable.

---

## 7. Firmware / custom flashing

- DFU = **Dialog SUOTA** over service `fef5` (characteristics in §4). Well-documented, open protocol
  (Dialog/Renesas provide the SUOTA spec + Android reference app `SUOTA`/`ota-core`). We already have
  the exact UUIDs, so an SUOTA client is straightforward to implement.
- **Flashing custom firmware is plausible** but gated on two unknowns **[CONFIRM w/ ring]**:
  1. **Secure boot / signed images** — DA1469x supports signed FW. If HUADU enabled it, only
     vendor-signed images flash (dead end for custom code, like a locked bootloader). DA14585-class
     SUOTA is often unsigned (open, like the R13 was).
  2. Flash layout + image header format (SUOTA `MEM_DEV`/`MEM_INFO` report this at runtime).
- **Toolchain:** unlike OnMicro (NDA), Dialog/Renesas **DA14xxx SDK (SmartSnippets / e²studio) is
  publicly available**, plus open-source stacks exist. So *if* unsigned, custom firmware is more
  tractable than the R13 was.
- Approach mirrors the R13 playbook: dump/read current image + version, build or patch an image,
  package per SUOTA, flash via our own SUOTA client, keep recovery path. **Do nothing until we can
  read the ring's SUOTA `MEM_INFO` and FW revision and confirm signing.**

---

## 8. Ringularity integration plan (add SR116 support)

1. **Device detection:** match SR116 by advertised name + DIS Model Number (`0x2a24`); treat as a
   new device type alongside R13. Services present: `fff0` (data/audio), `fef5` (SUOTA), `180a`.
2. **Connect + MTU:** negotiate max MTU (`requestMtu`) for audio throughput before transfer.
3. **Recording control:** implement `controlAudioMode` / `queryAudioState` /
   `queryOfflineAudioFileCount` / `getOfflineAudioData` / `stopOfflineRecordTransfer` /
   `clearOfflineAudioData` once their opcodes are mapped **[CONFIRM w/ ring]**.
4. **Audio assembly:** reassemble Opus frames from notifications → decode via libopus (Flutter
   FFI / platform channel) → WAV/PCM.
5. **Transcription:** feed PCM to **local whisper.cpp** (preferred) or a **self-hosted** endpoint;
   never watchfun. Translation via on-device ML Kit or self-hosted LibreTranslate.
6. **Storage/UI:** store recordings + transcripts locally (reuse `R13Store` JSON pattern); add a
   meeting/notes screen.
7. **Health (optional):** the ring also does HR/SpO2/HRV/sleep over `fff0`; reuse the R13 parsing
   approach where the command set overlaps **[CONFIRM w/ ring]**.

---

## 9. Open questions — resolve when the ring arrives

- [ ] Exact DA14xxx part + **secure-boot/signing** status (FCC internal photos + SUOTA MEM_INFO).
- [ ] `fff0` characteristic map: which char is write vs notify vs audio stream.
- [ ] `controlAudioMode` / audio-command **opcode + argument** values.
- [ ] Opus config on the wire (sample rate / frame size / channels) + per-frame BLE framing.
- [ ] Offline recording file header/metadata format.
- [ ] Whether any health command set overlaps the R13 (unlikely — different SDK).
- [ ] Validate **every** byte-level finding against live packets (`adb logcat` sniff) before coding UI.

---

## 10. Reproduction / artifact locations

- APK: `~/Downloads/LoraFit_1.1.18-gp_APKPure.xapk` (xapk bundle: base `com.wq.lorafit.apk` +
  `config.armeabi_v7a.apk` native libs + `config.hdpi.apk`).
- Decompiler: `jadx 1.5.6` at `~/Code/r13ring/ectri-research/jadx/bin/jadx` (Java 17).
- Decompile cmd: `jadx -d <out> --no-res -j 4 com.wq.lorafit.apk` (173 partial-fail methods, normal).
- Working decompile was in the session scratchpad (**ephemeral** — re-run from the APK in Downloads
  to regenerate). Key files: `defpackage/c97.java`, `defpackage/ba7.java`,
  `com/watchfun/bleManager/device2/CardManager2.java`, `com/dialog/otacore/config/OtaProfile.java`,
  `com/jy/audioenhancement/internal/StreamingOpusFrameDecoder.java`,
  `com/wq/voicenotes/**`, `com/watchfun/translatemodule/**`.

> ⚠️ Treat the downloaded APK as untrusted: static analysis only, never execute it or run tooling
> from inside its extracted directory.
