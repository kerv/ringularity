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
  // --- Full command set mined from LoraFit 1.1.18 (nf7.java). Not all wired
  //     into the UI yet; opcodes confirmed from the vendor builder. ---
  static const int setUserInfo = 0x02; // [gender,age,height,weight,unit,u64 id]
  static const int getMtu = 0x03; // [0,0]
  static const int ledBlink = 0x04; // [times]  "vibrateLED": on SR116 = flash LED
  static const int closeHeartRate = 0x08; // stop HR measure
  static const int pauseResumeSport = 0x0A; // [action,0]
  static const int setSportTarget = 0x0C; // [steps u32]  daily step goal
  static const int auxFunction = 0x0D; // [liftWrist,vib,0,0,dndMode,dndSH,dndSM,
  //                                       dndEH,dndEM,phoneRem,shortVid,hand,bright]
  static const int setTimeFormat = 0x0E; // [0=24h,1=12h]
  static const int bpBsHrv = 0x0F; // [mode,subMode]  blood-pressure/sugar/HRV
  static const int setBpCalibration = 0x13; // [systolic u16, diastolic u16]
  static const int setAppInfo = 0x1A; // [0, appId...]
  static const int setAppRunningInfo = 0x1C; // [status u32]
  static const int controlMultiSport = 0x26; // [mode]
  static const int deviceOperation = 0x27; // [op]  (factory reset / find etc.)
  static const int sendPaste = 0x29; // [1]  push text to the ring's HID channel
  static const int queryAudioState = 0x2F; // [0,0] -> push 0x50=recording/0x40=idle
  static const int pauseResumeAudio = 0x31; // [action,0]  pause/resume recording
  static const int queryDeviceFeature = 0x37; // [0,0] -> recorder capability flags
  static const int appHeartbeat = 0x3E; // keep-alive the ring expects while storing
  static const int stopOfflineRecord = 0x3F; // stop an in-progress recording
  static const int setAlarmList = 0x41; // [5 x (enable,hour,min,repeatMask)]
  static const int requestUnbind = 0x43; // unbind / forget this phone
  static const int queryAlarmList = 0x45; // -> current alarms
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

/// Flash the ring's LED [times] times. (Vendor calls this "vibrateLED"; the
/// SR116 has no motor, so on this hardware it drives the green LED only.)
Uint8List sr116BlinkLed([int times = 1]) =>
    sr116BuildPacket(SR116Cmd.ledBlink, data: [times & 0xff]);

/// Ask the ring which recorder capabilities it has. Response (cmd 0x37) carries
/// flags: remote-recording, recording-storage, alarm, classic-BT.
Uint8List sr116QueryDeviceFeature() =>
    sr116BuildPacket(SR116Cmd.queryDeviceFeature, data: [0, 0]);

/// Ask the ring whether it is currently recording. Reply pushes on cmd 0x2F
/// (0x50 = recording, 0x40 = idle).
Uint8List sr116QueryAudioState() =>
    sr116BuildPacket(SR116Cmd.queryAudioState, data: [0, 0]);

/// Pause (action 0) or resume (action 1) the active recording.
Uint8List sr116PauseResumeAudio(int action) =>
    sr116BuildPacket(SR116Cmd.pauseResumeAudio, data: [action, 0]);

/// Stop an in-progress on-ring recording.
Uint8List sr116StopOfflineRecord() =>
    sr116BuildPacket(SR116Cmd.stopOfflineRecord);

/// Keep-alive the ring expects while recording-storage is enabled.
Uint8List sr116AppHeartbeat() => sr116BuildPacket(SR116Cmd.appHeartbeat);

/// Tell the ring the app is active/foregrounded (LoraFit sends this on connect
/// and on resume; the ring uses it to decide how long to hold the connection).
Uint8List sr116SetAppRunningInfo(int status) => sr116BuildPacket(
    SR116Cmd.setAppRunningInfo,
    data: [status & 0xff, (status >> 8) & 0xff, (status >> 16) & 0xff, (status >> 24) & 0xff]);

/// Pair/bind: register this app with the ring so it knows which app owns it
/// (same mechanism LoraFit uses). [appId] is a stable 12-byte id.
Uint8List sr116SetAppInfo(List<int> appId) =>
    sr116BuildPacket(SR116Cmd.setAppInfo, data: [0, ...appId]);

/// Device operation: 0 = reboot, 1 = shutdown, 2 = factory-reset + reboot.
Uint8List sr116DeviceOperation(int op) =>
    sr116BuildPacket(SR116Cmd.deviceOperation, data: [op & 0xff]);

/// Unpair this phone from the ring.
Uint8List sr116RequestUnbind() => sr116BuildPacket(SR116Cmd.requestUnbind);

/// Daily step goal (u32).
Uint8List sr116SetSportTarget(int steps) => sr116BuildPacket(
    SR116Cmd.setSportTarget,
    data: [steps & 0xff, (steps >> 8) & 0xff, (steps >> 16) & 0xff, (steps >> 24) & 0xff]);

/// 24-hour (true) or 12-hour (false) clock.
Uint8List sr116SetTimeFormat(bool is24h) =>
    sr116BuildPacket(SR116Cmd.setTimeFormat, data: [is24h ? 0 : 1]);

/// Misc ring settings (0x0D). We only vary wearHand (0=left,1=right) and
/// brightness; everything else (lift-wrist, DND, reminders) stays neutral since
/// this ring has no screen/motor. Payload order matches LoraFit's nf7.
Uint8List sr116SetAuxFunction(
        {int wearHand = 0, int brightness = 100, bool shortVideo = false}) =>
    sr116BuildPacket(SR116Cmd.auxFunction, data: [
      0, // liftWrist
      0, // vibration
      0, 0, // reserved
      0, // dndMode
      0, 0, 0, 0, // dnd start/end h:m
      0, // phoneReminder
      shortVideo ? 1 : 0, // shortVideoControl = V132 1/2-tap HID gestures
      wearHand & 0xff,
      brightness & 0xff,
    ]);

/// V132: enable/disable the tap-remote gestures (1 tap / 2 taps -> HID).
/// Same flag as shortVideoControl in 0x0D. Ring replies 0x3B [flag].
Uint8List sr116SetTapRemote(bool on) =>
    sr116BuildPacket(0x3B, data: [on ? 1 : 0]);

/// Set the wearer profile the ring uses to compute calories/distance.
/// gender: 0=female 1=male; unit: 0=metric; height cm; weight kg; age years.
Uint8List sr116SetUserInfo({
  required int gender,
  required int age,
  required int height,
  required int weight,
  int unit = 0,
  int userId = 0,
}) {
  final d = <int>[gender, age, height, weight, unit];
  for (var i = 0; i < 8; i++) {
    d.add((userId >> (i * 8)) & 0xff);
  }
  return sr116BuildPacket(SR116Cmd.setUserInfo, data: d);
}

/// The ring's clock is set to LOCAL wall-clock seconds (LoraFit parity:
/// epoch + timezone offset), so its days run local midnight to midnight.
/// Its timestamps therefore read as local wall-clock time: decode the fields
/// as if UTC, then rebuild them as a local DateTime (a true instant).
DateTime sr116RingTime(int secs) {
  final u = DateTime.fromMillisecondsSinceEpoch(secs * 1000, isUtc: true);
  return DateTime(u.year, u.month, u.day, u.hour, u.minute, u.second);
}

/// Current local wall-clock time as ring seconds (see [sr116RingTime]).
int sr116RingNowSecs() {
  final now = DateTime.now();
  return now.millisecondsSinceEpoch ~/ 1000 + now.timeZoneOffset.inSeconds;
}

/// A fully-parsed FE FC packet.
class SR116Packet {
  SR116Packet(this.cmd, this.total, this.current, this.data);
  final int cmd;
  final int total;
  final int current;
  final Uint8List data;
  /// Opus audio: 0x34 = offline-file upload, 0x32 = live ring-mic stream
  /// ("long mic", V132). Both: [u32 ts][00 00] + N x 40-byte Opus frames.
  bool get isAudio => cmd == SR116Cmd.getOfflineAudio || cmd == 0x32;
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
