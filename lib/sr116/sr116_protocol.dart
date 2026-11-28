// SR116 (HUADU / "JY" voice-recorder ring) BLE protocol.
//
// VALIDATED against real hardware on 2026-11-26 (pulled + decoded a 12.48s clip).
// Channel: GATT service `56ff`, write -> char `33f3`, notify <- char `33f4`.
// Framing (little-endian): FE FC | cmd(u16) | totalPackets(u16) |
//                          currentPacket(u16) | dataLen(u16) | data[dataLen]
// Magic 0xFCFE. Audio (cmd 0x34) payload = [6-byte device timestamp]
// followed by N x 40-byte Opus frames (16 kHz mono, 20 ms, ~16 kbps).
//
// NOTE: health commands (HR/SpO2/steps/sleep) use a separate "JieTuo" framing
// which THIS ring ignores — the SR116 has no working health sensing, so this
// module intentionally covers only device + audio.
import 'dart:typed_data';

/// GATT identifiers (16-bit short form).
class SR116Uuids {
  static const String commandService = '56ff';
  static const String writeChar = '33f3'; // Write / WriteWithoutResponse
  static const String notifyChar = '33f4'; // Notify (responses + audio)
  static const String suotaService = 'fef5'; // Dialog SUOTA (DFU)
  // SUOTA_VERSION characteristic: its value identifies the SmartBond generation
  // (-> chip family / image-header format). See SR116_FIRMWARE.md §3-4.
  static const String suotaVersionChar =
      '64b4e8b5-0de5-401b-a21d-acc8db3b913a';
  static const String secondaryService = 'ff12'; // ff14 notify / ff15 (unused for audio)
  static const String deviceNamePrefix = 'SR116';
}

/// Command opcodes (FE FC "nf7"/JY-ring family — the only family this ring
/// honours). Confirmed from the decompiled app + live hardware.
class SR116Cmd {
  static const int setTime = 0x01; // [6-byte LE unix seconds][0]
  static const int deviceInfo = 0x25; // 37
  static const int sportStatus = 0x09; // 9   data:[0,0]
  static const int controlAudioMode = 0x30; // 48  data:[action,0]
  static const int getOfflineAudio = 0x34; // 52  request offline transfer
  static const int clearOfflineAudio = 0x36; // 54  delete pulled file (data:[remaining u16])
  static const int stopTransfer = 0x40; // 64  abort / clear residual transfer
  static const int queryFileCount = 0x3D; // 61  how many offline files are stored
  // Health / activity (all FE FC):
  static const int heartRate = 0x07; // start HR measure -> result cmd 0x0B
  static const int spo2 = 0x17; // start SpO2 (data:[1]) -> result cmd 0x18
  static const int temperature = 0x14; // openCloseTemperature
  static const int setAutoHr = 0x1E; // [startH,startM,endH,endM,enable,intervalMin]
  static const int battery = 0x06; // data:[0,0]
  static const int stepInfo = 0x1D; // current steps -> result cmd 0x1D
  static const int stepCountDay = 0x21; // getStepCountInfo(day) data:[day]
  static const int sleepData = 0x22; // getSleepData(day) data:[day] (empty=0x2B)
  static const int healthRecord = 0x24; // getHealthRecord(day) (empty=0x2D)
  // Result-only cmds (device -> app):
  static const int resultHr = 0x0B;
  static const int resultSpo2 = 0x18;
}

/// Opus/audio parameters (confirmed by decode).
class SR116Audio {
  static const int sampleRate = 16000;
  static const int channels = 1;
  static const int opusFrameBytes = 40; // one Opus packet per 40 bytes
  static const int samplesPerFrame = 320; // 20 ms @ 16 kHz
}

/// Build a FE FC command packet.
Uint8List sr116BuildPacket(
  int cmd, {
  int total = 1,
  int current = 1,
  List<int> data = const [],
}) {
  final b = BytesBuilder();
  void u16(int v) {
    b.addByte(v & 0xff);
    b.addByte((v >> 8) & 0xff);
  }

  b.addByte(0xFE);
  b.addByte(0xFC);
  u16(cmd);
  u16(total);
  u16(current);
  u16(data.length);
  if (data.isNotEmpty) b.add(data);
  return b.toBytes();
}

/// Convenience builders for the offline-audio transfer sequence.
/// Correct order (per the vendor code): write [stopTransfer], wait ~1s, then
/// write [requestOfflineAudio]; the ring then streams cmd-0x34 notifications.
Uint8List sr116StopTransfer() => sr116BuildPacket(SR116Cmd.stopTransfer);
Uint8List sr116RequestOfflineAudio() =>
    sr116BuildPacket(SR116Cmd.getOfflineAudio);
Uint8List sr116ControlAudioMode(int action) =>
    sr116BuildPacket(SR116Cmd.controlAudioMode, data: [action, 0]);
Uint8List sr116DeviceInfo() => sr116BuildPacket(SR116Cmd.deviceInfo);

/// A fully-parsed FE FC packet.
class SR116Packet {
  SR116Packet(this.cmd, this.total, this.current, this.data);
  final int cmd;
  final int total;
  final int current;
  final Uint8List data;
  bool get isAudio => cmd == SR116Cmd.getOfflineAudio;
}

/// Incremental parser for the `33f4` notification stream. Handles packets that
/// span multiple notifications (and the occasional non-framed status blip) by
/// resyncing on the FE FC magic and trusting each header's length field.
class SR116StreamParser {
  final List<int> _buf = [];

  /// All 40-byte Opus frames collected from cmd-0x34 packets, in order.
  final List<Uint8List> opusFrames = [];

  /// Device timestamp (6-byte LE) from the most recent audio packet, if any.
  int? lastAudioTimestamp;

  /// Device timestamp from the FIRST audio packet of the current pull (when the
  /// recording started). Use this as the recording's real timestamp.
  int? firstAudioTimestamp;

  /// Feed raw notification bytes; returns any newly-completed packets.
  List<SR116Packet> add(List<int> bytes) {
    _buf.addAll(bytes);
    final out = <SR116Packet>[];
    while (_buf.length >= 10) {
      if (!(_buf[0] == 0xFE && _buf[1] == 0xFC)) {
        _buf.removeAt(0); // resync
        continue;
      }
      final cmd = _buf[2] | (_buf[3] << 8);
      final total = _buf[4] | (_buf[5] << 8);
      final current = _buf[6] | (_buf[7] << 8);
      final len = _buf[8] | (_buf[9] << 8);
      if (_buf.length < 10 + len) break; // wait for more bytes
      final data = Uint8List.fromList(_buf.sublist(10, 10 + len));
      _buf.removeRange(0, 10 + len);
      final pkt = SR116Packet(cmd, total, current, data);
      out.add(pkt);
      if (pkt.isAudio && data.length > 6) {
        var ts = 0;
        for (var i = 0; i < 6; i++) {
          ts |= data[i] << (i * 8);
        }
        lastAudioTimestamp = ts;
        firstAudioTimestamp ??= ts;
        final body = data.sublist(6);
        for (var i = 0;
            i + SR116Audio.opusFrameBytes <= body.length;
            i += SR116Audio.opusFrameBytes) {
          opusFrames
              .add(Uint8List.fromList(body.sublist(i, i + SR116Audio.opusFrameBytes)));
        }
      }
    }
    return out;
  }

  void reset() {
    _buf.clear();
    opusFrames.clear();
    lastAudioTimestamp = null;
    firstAudioTimestamp = null;
  }
}
