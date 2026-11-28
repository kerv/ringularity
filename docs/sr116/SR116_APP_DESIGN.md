# SR116 — Ringularity App Integration Design (sketch)

> **Design sketch only — no code yet.** Companion to `SR116_README.md` (protocol/privacy facts).
> Target app: `~/Code/r13ring/colmi-companion` (Flutter, branch `r13-support`,
> `flutter_blue_plus` + `provider` + `path_provider`). Everything here is provisional until the
> ring arrives; items depending on live packets are tagged **[CONFIRM w/ ring]** (see README §9).

---

## 0. Design principles

1. **Privacy first / offline by default.** Audio is decoded and transcribed **on-device**; no network
   unless the user explicitly opts into a self-hosted endpoint *they* control. Never `*.watchfun.cn`.
2. **The ring is a dumb Opus source.** All intelligence (decode, STT, translation, storage) lives in
   our app. (Ring is BLE-only; cannot exfiltrate on its own.)
3. **Pluggable back-ends.** STT and translation are interfaces with ≥2 implementations (on-device /
   self-hosted) chosen at runtime in settings.
4. **Reuse R13 patterns.** Mirror `R13Store` (ChangeNotifier + JSON), the `ble_service` coordinator,
   and the `lib/r13/...` layout. Introduce a light device abstraction so R13 and SR116 coexist.

---

## 1. Module layout (proposed)

```
lib/sr116/
  sr116_ble.dart          # connect, MTU negotiation, GATT discovery, char subscribe/write
  sr116_protocol.dart     # command/opcode builders + control-response & audio-frame parser
  sr116_audio.dart        # Opus-frame reassembly -> PCM -> WAV/file; ring-side recording session
  opus/
    opus_decoder.dart     # dart:ffi binding (or platform channel) over libopus
  stt/
    transcription.dart    # abstract TranscriptionService + TranscriptSegment model
    whisper_ondevice.dart # whisper.cpp (ggml) via FFI/plugin   [preferred default]
    stt_selfhosted.dart   # WS/HTTP client to user's own faster-whisper box
  translate/
    translation.dart      # abstract TranslationService
    mlkit_ondevice.dart   # Google ML Kit on-device translation
    translate_selfhosted.dart # LibreTranslate client
  sr116_store.dart        # ChangeNotifier: recordings + transcripts metadata (JSON), audio on disk
  sr116_dfu.dart          # Dialog SUOTA client (FUTURE / §7 of README)
  ui/
    recordings_screen.dart     # list of recordings (synced from ring + phone-side)
    recorder_screen.dart       # start/stop, live state, remaining-storage
    transcript_screen.dart     # transcript + translation, per-segment, export
    sr116_settings_screen.dart # STT/translation backend + self-host URL + language
lib/devices/
  device_type.dart        # enum/abstraction so R13 + SR116 share connection plumbing
```

---

## 2. End-to-end data flow

```
[RING]  mic -> Opus encode -> BLE notify (fff0 audio char)
   │
   ▼  (BLE, flutter_blue_plus)
sr116_ble ──frames──▶ sr116_protocol (parse/sequence) ──▶ sr116_audio
   │                                                          │ reassemble Opus frames
   │                                                          ▼
   │                                                   opus_decoder (libopus, FFI)
   │                                                          │ PCM s16 16kHz mono
   │                                                          ▼
   │                                        ┌─── write WAV/PCM to disk (path_provider)
   │                                        │
   │                                        ▼
   │                               TranscriptionService  (on-device whisper.cpp  OR  self-hosted)
   │                                        │ TranscriptSegment{startMs, text, lang}
   │                                        ▼
   │                               TranslationService   (ML Kit on-device  OR  LibreTranslate)
   │                                        │ + targetText
   │                                        ▼
   └───────────────────────────────▶  sr116_store  (JSON metadata + files)  ──▶  UI
```

Mirrors the stock app's `{startTimeId, text, targetText}` shape (README §6) but every stage is local.

---

## 3. Component responsibilities & interfaces (described, not coded)

### sr116_ble
- Connect; **negotiate max MTU** before any audio transfer (ring exposes `requestMtu`).
- Discover services: `fff0` (data/audio), `fef5` (SUOTA), `180a` (DIS).
- Subscribe to the audio notify characteristic; expose a byte-frame stream.
- Send control commands (start/stop/query/clear/fetch) built by `sr116_protocol`.
- **[CONFIRM w/ ring]** exact char UUIDs for write vs notify vs audio.

### sr116_protocol
- Build control commands mirroring the stock SDK verbs: `controlAudioMode`, `queryAudioState`,
  `queryOfflineAudioFileCount`, `getOfflineAudioData`, `stopOfflineRecord`,
  `stopOfflineRecordTransfer`, `clearOfflineAudioData` (README §4).
- Parse control responses + audio-frame headers (sequence no., length, flags).
- **[CONFIRM w/ ring]** opcodes/arg values + frame framing — reverse from live packets, validate like
  we did for the R13 (`adb logcat` sniff) before trusting.

### sr116_audio
- Two capture sources: **offline** (pull stored clips from ring flash) and **live stream** (if the
  ring supports streaming while recording — TBD).
- Reassemble ordered Opus frames, handle gaps/retransmit, feed decoder, write WAV.
- Emit a `RecordingSession` with duration + state for the UI.

### opus/opus_decoder
- Decode Opus → PCM s16 (16 kHz mono expected).
- **Options to evaluate (pick when coding):**
  - `dart:ffi` → bundle `libopus.so`/`.a` per-ABI (we already have `libopus.so` from the APK as a
    reference; use upstream build, not the extracted one).
  - Existing pub packages (`opus_dart` + `opus_flutter`, or `dart_opus`) — simpler, verify maintenance.
- Run decode in an **isolate**; BLE on main, heavy work off-thread.

### stt/transcription
- `TranscriptionService { Stream<TranscriptSegment> transcribe(Stream<PcmChunk>); }`
- **whisper_ondevice (default):** whisper.cpp ggml via FFI or an existing Flutter whisper plugin;
  model picker (`tiny`/`base`/`small`), models cached on device. Chunked or streaming.
- **stt_selfhosted:** stream PCM to user's `faster-whisper`/`whisper.cpp` server over WSS the user
  configures; same `TranscriptSegment` output.

### translate/translation
- `TranslationService { Future<String> translate(String text, {src, dst}); }`
- **mlkit_ondevice (default):** ML Kit on-device models (download once per language).
- **translate_selfhosted:** LibreTranslate REST on the user's box.

### sr116_store
- ChangeNotifier like `R13Store`; persist recording metadata (id, start, duration, source, langs,
  transcript/translation text, file path) as JSON via `path_provider`; audio files alongside.
- No cloud, no analytics.

### sr116_dfu (future)
- Dialog **SUOTA** client over `fef5` (UUIDs in README §4). Gated on secure-boot check. Separate from
  the R13's `nordic_dfu` path. Don't build until we can read the ring's SUOTA `MEM_INFO` + signing.

---

## 4. Dependencies to add (evaluate at build time)

| Need | Candidate(s) | Notes |
|---|---|---|
| Opus decode | `opus_flutter`/`opus_dart`, or `dart:ffi` + libopus | prefer whichever is maintained + supports raw frame decode |
| On-device STT | whisper.cpp Flutter plugin or custom FFI | ggml models; isolate; Pixel 10 Pro handles `small` |
| On-device translate | `google_mlkit_translation` | offline after model download |
| Self-host clients | `web_socket_channel`, `http` | only used if user opts in |
| Audio file I/O | `path_provider` (already), maybe `wav` | WAV mux is trivial, may not need a lib |

No new cloud SDKs. **Explicitly NOT** adding iFlytek/ZEGO/AMap or anything `*.cn`.

---

## 5. Settings / UX for privacy

- Backend selector: **On-device (default)** / **Self-hosted** (with URL + optional token) for STT and
  translation independently.
- Clear "no data leaves this phone" indicator when on-device is selected.
- Language pair picker (source/target), model/size picker for whisper.
- Recording controls honor the ring's 30-min firmware auto-stop; show remaining ring storage
  (`queryOfflineAudioFileCount`), auto-fetch + clear after successful local transcription (optional).

---

## 6. Phasing (when the ring is in hand)

1. **P0 — Connect & sniff:** pair, discover `fff0/fef5/180a`, `adb logcat` the stock app to map the
   audio char + control opcodes + Opus framing. Validate every byte. (No app code yet.)
2. **P1 — Capture:** `sr116_ble` + `sr116_protocol` + `sr116_audio` → pull an offline clip, decode
   Opus, save a correct WAV. Verify audio plays back.
3. **P2 — Transcribe on-device:** wire whisper.cpp; transcript screen. (Privacy goal met.)
4. **P3 — Translate on-device:** ML Kit; per-segment translation.
5. **P4 — Self-hosted option:** WS/HTTP back-ends + settings.
6. **P5 (optional) — SUOTA/custom firmware:** only after secure-boot assessment.

---

## 7. Open decisions (defer to implementation)

- [ ] Does the ring support **live streaming** during recording, or only offline fetch afterward?
      (Changes whether STT can be real-time.) **[CONFIRM w/ ring]**
- [ ] Opus binding: FFI vs pub package (maintenance + raw-frame support).
- [ ] whisper on-device: existing plugin vs custom FFI; model size default.
- [ ] Device abstraction depth — how much `ble_service` to refactor vs a parallel SR116 coordinator.
- [ ] Storage retention / auto-clear policy for ring flash after local transcription.
