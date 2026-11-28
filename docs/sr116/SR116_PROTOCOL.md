# SR116 — How LoraFit does everything (protocol cross-reference)

Authoritative cross-reference of the SR116 (HUADU/"JY" ring) BLE protocol, built from the decompiled
LoraFit app (`com.wq.lorafit`) + **live confirmation** on the ring. Companion to `SR116_README.md`.

## Which protocol class
The SR116 is the **JY ring**, handled by `defpackage/nf7.java` (`parseReceivedData` logs as *"JY RING"*,
validates header `0xFCFE`). **Not** `p97` ("JieTuo") — that's a different product line and uses **6-byte
BCD timestamps** + different command numbers, so its layouts do **not** apply here (important: don't copy
p97's step/sleep parsing). The JY ring uses **4-byte little-endian timestamps** (`readTimestamp4Bytes`).

## Transport
- GATT: service `56ff`, write → `33f3`, notify ← `33f4`. (SUOTA DFU on `fef5`; HID `1812`; battery `180f`.)
- Framing (LE): `FE FC | cmd(u16) | totalPackets(u16) | currentPacket(u16) | dataLen(u16) | data[dataLen]`.
- `nf7.parseReceivedData` checks the `0xFCFE` header, then dispatches `cmd` to `parseCommandData`.

## Command / result map
Legend: **✅ confirmed live**, 🟡 command confirmed in decompile (result format to verify), ⛔ layout in
`nf7.parseCommandData` which **jadx cannot decompile** (even with `--show-bad-code`) → decode empirically.

| Feature | Request (app→ring) | Result (ring→app) | Payload format | Status |
|---|---|---|---|---|
| Device info | `0x25` | `0x25` | id / mac / version bytes | ✅ seen |
| Battery | `0x06` `[0,0]` | `0x06` | `[pct, charging]` | 🟡 (also BLE `180f/2a19` ✅) |
| **Heart rate** | `0x07` | **`0x0B`** | `[4B LE ts][00 00][bpm]` | ✅ **72 bpm live** |
| **Blood oxygen** | `0x17` `[1]` | **`0x18`** | `[4B LE ts][00 00][pct]` | ✅ **98% live** |
| Temperature | `0x14` | ? | tenths °C (likely short) | 🟡 |
| HRV/BP (BpBsHrv) | `0x0F` `[mode,sub]` | ? | — | 🟡 |
| Steps (current) | `0x1D` | `0x1D` | `[4B ts][ steps / dist / cal … ]` | ⛔ **decode empirically** |
| Steps (per day) | `0x21` `[day]` | `0x21` | daily steps/dist/cal | ⛔ |
| **Sleep** | `0x22` `[day]` | `0x22` (data) / `0x2B` (empty) | stage segments | ⛔ **decode empirically** |
| Health record | `0x24` `[day]` | `0x24` / `0x2D` (empty) | mixed daily record | ⛔ |
| Sport status | `0x09` `[0,0]` | `0x09` | `[0,1]` state | ✅ seen |
| **Offline audio** | `0x34` | `0x34` (multi-packet) | `[6B ts][ N×40B Opus ]` 16 kHz mono 20 ms | ✅ **confirmed, decodes** |
| Stop transfer | `0x40` | — | — | ✅ |
| **Clear file** | `0x36` `[remaining u16]` | — | deletes the pulled file, ring advances | 🟡 (decompile) |
| File count | `0x3D` | `0x3D` | count | 🟡 |
| Set time / user / step-goal / alarms | `setTime` / `setUserInfo` / `setSportTarget` / `setAlarmList` | — | — | 🟡 |
| Vibrate LED | `0x04` `[times]` | — | — | 🟡 |

Result-only callbacks in the SDK: `onOfflineRecordingInProgress`, `onOfflineRecordingCompleted`,
`onOfflineAudioFileCount(i)`, `onOfflineAudioEmpty`, `onAudioStateChanged`.

## Feature pipelines

### Recordings (offline audio) — ✅ working
1. (optional) `0x40` to clear a residual transfer.
2. `0x3D` to get the stored file count.
3. For each file: `0x34` to request it → ring streams `0x34` packets (`[6B ts][40B Opus]×N`) →
   decode Opus (libopus, 16 kHz mono) → WAV. Then **`0x36` with remaining count** to delete it and
   advance to the next file. (Without the clear, `0x34` keeps returning the *first* file — that was the
   "all my recordings are the first one" bug.)
4. Ring reports `onOfflineAudioEmpty` when done.

### Heart rate / SpO2 — ✅ confirmed
App-triggered, **not continuous**. Send `0x07` (HR) / `0x17 [1]` (SpO2); the result arrives **~30–60 s
later** as a separate `0x0B` / `0x18` packet: `[4B LE timestamp][00 00][value]`. Green LED during HR,
red LED during SpO2. (My earlier "no health" probe failed because it waited only 20 s and listened on
the wrong characteristic — the hardware is fine.)

### Steps / Sleep — ⛔ layout not statically recoverable
The exact byte layouts live in `nf7.parseCommandData`, which **jadx cannot decompile** (verified with
`--show-bad-code` and confirmed `p97`'s layouts differ). Rather than guess (my first steps guess read
"2,000,000 steps" 😅), these are decoded **empirically** from real packets — the same method that nailed
the audio format:
- The app now logs the raw `0x1D` (steps) and `0x3D` (file count) packets (`debugPrint 'SR116 raw …'`).
- Walk ~50 steps → Refresh → capture `SR116 raw 0x1D` from `adb logcat` → decode offsets.
- Wear overnight → sync sleep (`0x22`) → decode stage segments from the real packet.

### Live / translation (mode 5)
In LoraFit the press-and-hold "translate" uses the **phone microphone** (the manual: *"online recording
does not utilize the ring's built-in microphone"*), streamed to their STT. Our app reproduces this
**on-device** (phone mic → whisper.cpp live) with no server. The ring's press-hold *as a trigger* would
need the gesture-event opcode (future RE); the in-app mic button works today.

## Honest status
- ✅ Fully reverse-engineered + working: **audio/recordings, heart rate, SpO2**, DFU (SUOTA), the command set.
- ⛔ Known gaps requiring one round of empirical capture: **steps and sleep byte layouts** (parser
  didn't decompile). Logging is in place; one walk + one overnight wear closes them.
