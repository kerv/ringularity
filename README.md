# Ringularity — SR116 Smart Ring Companion

An unofficial, open-source, **privacy-first** companion app for the **HUADU SR116 "AI Voice Recorder" smart ring** (FCC ID `2BSR6-SR116`).

The stock app (LoraFit) sends your voice recordings and health data to servers in China for transcription. Ringularity does everything **locally on your phone** — recordings are decoded and transcribed on-device with Whisper, and nothing leaves the handset.

> This started as a fork of [SneakyZippy/Colmi_Rxx_flutter_companion](https://github.com/SneakyZippy/colmi_r12_flutter_companion) (Colmi R12 support), which is itself based on the Yawell/Colmi reverse-engineering community. The Colmi R-series code has since been removed; this branch targets the SR116 only. The R13 + SR116 history is preserved in this repo's git log if it's ever needed.

## ✨ Features

- **🎙️ On-ring voice recording** — record on the ring (4-tap), sync the Opus clips over BLE, and the app decodes + transcribes them **100% locally** (Whisper `base`). Recordings are cleared from the ring once synced.
- **🔒 Local-only transcription** — no cloud, no China, no account. Audio never leaves the phone.
- **❤️ Health monitoring** — on-demand and periodic (5-min) Heart Rate & SpO₂, with history graphs (min / avg / max / resting + trend charts).
- **👣 Activity** — steps, distance, calories, and a sleep hypnogram.
- **⏰ Auto-sync** — on connect, the app sets the ring's clock, pulls new recordings (auto-transcribing them), and syncs HR/SpO₂/sleep history.
- **🎨 Clean dark UI** — tabbed shell: Record / Health / Activity / Settings.

## 📡 The SR116 Ring

| | |
| :--- | :--- |
| **Device** | HUADU (Shenzhen Huadu) SR116 "AI Voice Recorder Smart Ring" |
| **Chipset** | Dialog / Renesas DA14xxx (SUOTA DFU) |
| **BLE** | GATT service `56ff` (write→`33f3`, notify←`33f4`) = command + audio channel |
| **Audio** | Opus, 16 kHz mono, 40-byte / 20 ms frames (~16 kbps) |
| **Framing** | `FE FC | cmd(u16) | totalPkts(u16) | curPkt(u16) | len(u16) | data` (little-endian, magic `0xFCFE`) |

Full protocol notes live in [`docs/sr116/SR116_README.md`](docs/sr116/SR116_README.md) and [`docs/sr116/SR116_PROTOCOL.md`](docs/sr116/SR116_PROTOCOL.md).

## 🛠️ Tech Stack

- **Framework:** Flutter / Dart
- **Bluetooth:** `flutter_blue_plus`
- **State:** `provider`
- **Audio:** `opus_dart` / `opus_flutter` (decode), `whisper_ggml` (on-device transcription)
- **Charts:** custom `CustomPainter` (trend charts, hypnogram, score rings)

## 🚀 Dev Setup

Prerequisites: Flutter SDK (3.0+) and a physical Android device (BLE + native Opus/Whisper don't run on emulators).

```bash
flutter pub get
flutter run
```

### ⚠️ Requirements & Permissions

- **Android 12+.** `BLUETOOTH_SCAN` / `BLUETOOTH_CONNECT` in the manifest; Location Services ON for scanning. `RECORD_AUDIO` is declared (for optional phone-mic live mode, currently unused). `minSdk` is forced to 21 for the Opus/Whisper native libs.
- The SR116 is an **open BLE peripheral** (no bonding/pairing) — anything in range can connect when your phone isn't. Auto-sync-and-clear keeps recordings from lingering on the ring.

## 🔐 Privacy

This is the whole point: your voice recordings and health data stay on your phone. Transcription runs locally via Whisper. There is no telemetry, no account, and no outbound network call for your personal data.

## Disclaimer

Hobby / reverse-engineering project. Not affiliated with HUADU, Shenzhen Huadu, or LoraFit. **Not a medical device.** Use at your own risk.
