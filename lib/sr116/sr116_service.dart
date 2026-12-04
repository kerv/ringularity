// SR116 recorder-ring BLE service: scan/connect, pull + Opus-decode offline
// recordings, and on-demand HR/SpO2 — entirely on-device, nothing to any
// server. Self-contained (own flutter_blue_plus usage) so it never collides
// with the R13 BleService.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:http/http.dart' as http;
import 'package:opus_dart/opus_dart.dart';
import 'package:opus_flutter/opus_flutter.dart' as opus_flutter;
import 'package:path_provider/path_provider.dart';

import 'sr116_protocol.dart';
import 'sr116_store.dart';
import 'sr116_suota.dart';
import 'sr116_hermes.dart';
import 'sr116_ogg.dart';
import 'sr116_transcriber.dart';

String _short(Guid g) {
  final s = g.str.toLowerCase();
  if (s.length == 36 &&
      s.endsWith('-0000-1000-8000-00805f9b34fb') &&
      s.startsWith('0000')) {
    return s.substring(4, 8);
  }
  return s;
}

/// Build a 16-bit mono PCM WAV from signed samples.
Uint8List sr116PcmToWav(List<int> pcm, {int rate = 16000}) {
  final dataLen = pcm.length * 2;
  final b = BytesBuilder();
  void s(String x) => b.add(x.codeUnits);
  void u32(int v) =>
      b.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);
  void u16(int v) => b.add([v & 0xff, (v >> 8) & 0xff]);
  s('RIFF');
  u32(36 + dataLen);
  s('WAVE');
  s('fmt ');
  u32(16);
  u16(1);
  u16(1);
  u32(rate);
  u32(rate * 2);
  u16(2);
  u16(16);
  s('data');
  u32(dataLen);
  for (final v in pcm) {
    final c = v < -32768 ? -32768 : (v > 32767 ? 32767 : v);
    u16(c & 0xffff);
  }
  return b.toBytes();
}

enum SR116Status { idle, scanning, connecting, connected, syncing, measuring }

class SR116Service extends ChangeNotifier {
  SR116Service(this.store);
  final SR116Store store;

  static Future<void>? _opusInit;

  BluetoothDevice? _device;
  BluetoothCharacteristic? _write;
  BluetoothCharacteristic? _notify;
  StreamSubscription<List<int>>? _notifySub;
  StreamSubscription<BluetoothConnectionState>? _connSub;

  final SR116StreamParser _parser = SR116StreamParser();
  SimpleOpusDecoder? _decoder;

  SR116Status status = SR116Status.idle;
  String? deviceName;
  int? batteryPercent;
  String lastMessage = '';

  // Device info (cmd 0x25). firmwareVersion is the raw u16 the OTA server wants
  // as `deviceVersion`; projectCode ("<product_model>-<manufacturer_code>", both
  // decimal) is the OTA `code` param — matches how LoraFit builds it.
  int? fwVersion;
  String? deviceMac;
  int? manufacturerCode;
  int? productModel;
  String? get projectCode => (productModel != null && manufacturerCode != null)
      ? '$productModel-$manufacturerCode'
      : null;

  // SUOTA (Dialog DFU) version byte read from service fef5 — identifies the
  // SmartBond chip generation. See SR116_FIRMWARE.md.
  int? suotaVersion;

  // Recorder capabilities reported by cmd 0x37 (queryDeviceFeature).
  bool? capRemoteRecording; // app can start/stop recording remotely
  bool? capRecordingStorage; // ring stores offline recordings
  bool? capAlarm; // ring supports alarms
  bool? capClassicBt; // ring has classic BT (audio) in addition to BLE
  // Live recording state pushed on cmd 0x2F (true = recording now).
  bool? isRecording;

  /// Whether the app is on screen (set by the shell). Cosmetic polling such
  /// as the live step count only runs while it is.
  bool appVisible = true;

  bool? _linkFast;

  /// Bluetooth connection interval. Fast (7.5-15 ms) is needed for uploads,
  /// push-to-talk and flashing: without it uploads crawl. The rest of the
  /// time the low-power interval (100-125 ms) lets the ring's radio sleep
  /// between events, which is most of its idle drain.
  Future<void> _setLinkFast(bool fast) async {
    final dev = _device;
    if (dev == null || _linkFast == fast) return;
    try {
      await dev.requestConnectionPriority(
          connectionPriorityRequest:
              fast ? ConnectionPriority.high : ConnectionPriority.lowPower);
      _linkFast = fast;
      debugPrint('SR116 link ${fast ? 'FAST' : 'low-power'}');
    } catch (e) {
      debugPrint('SR116 connection priority request failed: $e');
    }
  }

  /// While the ring is recording, automatic sync waits until this many
  /// finished 5-minute files are waiting, then pulls them in one go.
  static const int recordingBatchFiles = 4;

  /// Flash the ring's green LED [times] times (the SR116 has no motor, so this
  /// is the only user-facing feedback channel — connect, sync-done, find-ring).
  Future<void> blinkLed([int times = 1]) async {
    try {
      await _write34(sr116BlinkLed(times));
    } catch (_) {}
  }

  // ------------------------------------------------------------ find ring
  bool findMode = false;
  int? findRssi; // dBm, latest reading
  DateTime? findSeenAt;
  DateTime? _findLastStamp;
  int findReadings = 0;
  Timer? _findTimer;
  StreamSubscription<List<ScanResult>>? _findScanSub;

  /// Hot-and-cold finder. Android never delivers a signal reading for a
  /// connected ring on this phone (readRssi gets no callback), and while the
  /// phone is trying to connect it swallows the ring's broadcasts. So find
  /// mode disconnects, pauses auto-connect and just listens: every broadcast
  /// from the ring gives a fresh signal strength. [findFlash] connects
  /// briefly to flash the LED once you are close.
  Future<void> setFindMode(bool on) async {
    if (on == findMode) return;
    findMode = on;
    _findTimer?.cancel();
    await _findScanSub?.cancel();
    _findScanSub = null;
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    if (!on) {
      notifyListeners();
      _tryAutoConnect();
      return;
    }
    findRssi = null;
    findSeenAt = null;
    _findLastStamp = null;
    findReadings = 0;
    notifyListeners();
    // A connect that is already under way would finish after our disconnect
    // and leave the ring connected (and silent). Let it finish first.
    for (var i = 0; i < 60 && _connecting; i++) {
      await Future.delayed(const Duration(milliseconds: 500));
    }
    await disconnect();
    await _startFindScan();
    // Repaint once a second so "last seen Ns ago" keeps counting.
    _findTimer = Timer.periodic(
        const Duration(seconds: 1), (_) => notifyListeners());
  }



  Future<void> _startFindScan() async {
    final id = store.pairedRingId;
    final name = store.pairedRingName;
    await _findScanSub?.cancel();
    _findScanSub = FlutterBluePlus.onScanResults.listen((rs) {
      for (final r in rs) {
        final n = r.device.platformName.isNotEmpty
            ? r.device.platformName
            : r.advertisementData.advName;
        if (r.device.remoteId.str == id || (name != null && n == name)) {
          // The stream re-emits its whole list whenever ANY device is heard;
          // only a new timestamp is a new sighting of the ring.
          if (_findLastStamp != null && !r.timeStamp.isAfter(_findLastStamp!)) {
            continue;
          }
          _findLastStamp = r.timeStamp;
          findRssi = r.rssi;
          findSeenAt = r.timeStamp;
          findReadings++;
          debugPrint('SR116 FIND scan rssi=${r.rssi} ($n)');
          notifyListeners();
        }
      }
    });
    try {
      await FlutterBluePlus.startScan(
          continuousUpdates: true, androidScanMode: AndroidScanMode.lowLatency);
    } catch (e) {
      debugPrint('SR116 find scan failed: $e');
    }
  }

  bool findFlashing = false;

  /// Connect, flash the LED for a few seconds, then go back to listening.
  Future<void> findFlash() async {
    if (!findMode || findFlashing) return;
    findFlashing = true;
    notifyListeners();
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    try {
      if (await connect()) {
        for (var i = 0; i < 4 && isConnected; i++) {
          await blinkLed(4);
          await Future.delayed(const Duration(milliseconds: 1500));
        }
      }
    } catch (_) {}
    await disconnect();
    findFlashing = false;
    if (findMode) await _startFindScan();
    notifyListeners();
  }

  // transfer/measure coordination
  DateTime _lastAudioAt = DateTime.fromMillisecondsSinceEpoch(0);
  // history capture (sleep 0x22 / health-record 0x24) — multi-packet buffers.
  final List<int> _sleepBuf = [];
  final List<int> _healthBuf = [];
  DateTime _lastHistAt = DateTime.fromMillisecondsSinceEpoch(0);
  Completer<int>? _hrCompleter;
  Completer<int>? _spo2Completer;
  Completer<bool>? _activityCompleter;
  Completer<int>? _fileCountCompleter;

  /// Fired when the ring's touchpad is pressed-and-held (true = pressed down /
  /// start, false = released / stop). Used to trigger phone-mic translation.
  void Function(bool down)? onPressHold;

  /// Push-to-talk: hold the ring button to record, release to stop — driven by
  /// the ring's own 0x28 button events, so it works whenever the service is
  /// connected (including a background service with no UI open). Needs the ring
  /// to honour controlAudioMode(1)=start / (0)=stop live streaming.
  /// TESTED 2026-11-28: ring ACKs 0x30 with [01 00] (final_state 0) and sends no
  /// audio. LoraFit has no app-side "start ring-mic recording" command at all —
  /// offline recording is ring-initiated only (4-tap); "online recording" means
  /// the PHONE mic. So ring-mic push-to-talk needs firmware. Off by default.
  bool pushToTalkEnabled = false;

  /// RING-MIC push-to-talk ("long mic"), reverse-engineered from the sister
  /// firmware A5DA1001_V132 (same GATT build as SR116, 36/36 handles match):
  /// on hold the ring sends 0x28 [01] and waits <=500 ms (button still held)
  /// for the app to answer 0x28 [01 01] = use ring mic ([01]/[01 00] = phone
  /// mic, legacy). Ring then streams ring-mic audio until release.
  /// Experimental: everything received during the hold is logged + saved raw.
  bool ringMicPtt = false;
  void setRingMicPtt(bool on) {
    ringMicPtt = on;
    pushToTalkEnabled = on;
    store.ringMicPtt = on;
    store.save();
    notifyListeners();
  }

  /// True from the first live audio packet of a hold until release.
  bool pttListening = false;
  DateTime? _holdAt;
  final List<String> _pttRaw = []; // "ms cmd tot cur hex" per packet in a hold
  bool _pttActive = false;
  bool _holdIgnored = false;
  bool get isPushToTalkRecording => _pttActive;
  final Map<int, int> _pttCmdCounts = {}; // packets seen per cmd during a hold

  /// Hold = controlAudioMode(1) (live stream), release = controlAudioMode(0),
  /// then decode + save whatever frames arrived. Logs every packet type seen
  /// during the hold so we can tell how (or whether) live audio is delivered.
  Future<void> _handlePtt(bool down) async {
    if (down) {
      if (_pttActive) return;
      if (_syncingRecordings) {
        // A file is being pulled through the same parser; starting a
        // push-to-talk now would wipe the frames received so far.
        debugPrint('SR116 PTT ignored: recordings are syncing');
        return;
      }
      _pttActive = true;
      _setLinkFast(true);
      _pttCmdCounts.clear();
      _pttRaw.clear();
      _parser.reset();
      _set(SR116Status.syncing, '● Recording (holding)…');
      if (ringMicPtt) {
        HermesBridge.instance.stopSpeaking();
        debugPrint('SR116 LONGMIC DOWN (selection [01 01] already sent)');
      } else {
        debugPrint('SR116 PTT DOWN -> controlAudioMode(1)');
        try {
          await _write34(sr116ControlAudioMode(1));
        } catch (e) {
          debugPrint('SR116 PTT start write failed: $e');
        }
      }
    } else {
      if (!_pttActive) return;
      debugPrint('SR116 PTT UP frames=${_parser.opusFrames.length} '
          'cmds=$_pttCmdCounts');
      if (!ringMicPtt) {
        try {
          await _write34(sr116ControlAudioMode(0));
        } catch (_) {}
      }
      await Future.delayed(const Duration(milliseconds: 800)); // trailing frames
      final frames = List<Uint8List>.from(_parser.opusFrames);
      final ts = _parser.firstAudioTimestamp;
      _pttActive = false;
      pttListening = false;
      if (!_syncingRecordings) _setLinkFast(false);
      debugPrint('SR116 PTT done: ${frames.length} frames, cmds=$_pttCmdCounts');
      if (_pttRaw.isNotEmpty) {
        try {
          final dir = await getApplicationDocumentsDirectory();
          final f = File('${dir.path}/sr116_longmic_'
              '${DateTime.now().millisecondsSinceEpoch}.txt');
          await f.writeAsString(_pttRaw.join('\n'));
          debugPrint('SR116 LONGMIC raw saved ${f.path} (${_pttRaw.length} pkts)');
        } catch (e) {
          debugPrint('SR116 LONGMIC raw save failed: $e');
        }
      }
      if (frames.isNotEmpty) {
        final rec = await _decodeAndSave(frames, ts, kind: 'ptt');
        await blinkLed(2);
        _set(SR116Status.connected,
            'Saved push-to-talk clip (${(frames.length * 0.02).toStringAsFixed(1)}s).');
        _askHermes(rec, live: true);
      } else {
        _set(SR116Status.connected, 'Push-to-talk: no live audio received.');
      }
    }
  }

  bool get isConnected =>
      _write != null &&
      (status == SR116Status.connected ||
          status == SR116Status.syncing ||
          status == SR116Status.measuring);

  void _set(SR116Status s, [String? msg]) {
    status = s;
    if (msg != null) lastMessage = msg;
    debugPrint('SR116: ${s.name}${msg != null ? ' - $msg' : ''}');
    notifyListeners();
  }

  static Future<void> _ensureOpus() {
    return _opusInit ??= () async {
      initOpus(await opus_flutter.load());
    }();
  }

  // ---------------------------------------------------------------- connect
  Future<bool> connect() async {
    // Restore the persisted ring-mic push-to-talk switch.
    if (store.ringMicPtt && !ringMicPtt) {
      ringMicPtt = true;
      pushToTalkEnabled = true;
    }
    if (isConnected) return true;
    if (!store.isPaired) {
      _set(SR116Status.idle, 'No ring paired — Settings → Pair a ring.');
      return false;
    }
    if (_connecting) return false;
    _connecting = true;
    _connectingSince = DateTime.now();
    try {
      // (find mode keeps the ring disconnected unless it is flashing the LED)
      // No outer timeout here: one was tried and it fired while a slow but
      // successful connect was still finishing, marked the link idle and
      // let a second connect run on top of the first (duplicate listeners,
      // dropped connections). Every step inside has its own timeout.
      final ok = await _connectInner();
      if (ok && findMode && !findFlashing) {
        // Find mode was switched on while this was connecting.
        await disconnect();
        return false;
      }
      return ok;
    } finally {
      _connecting = false;
    }
  }

  DateTime _connectingSince = DateTime.fromMillisecondsSinceEpoch(0);
  int _autoConnectTicks = 0;

  Future<bool> _connectInner() async {
    try {
      if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
        await FlutterBluePlus.turnOn().timeout(const Duration(seconds: 10));
      }
    } catch (_) {}
    try {
      await FlutterBluePlus.adapterState
          .where((s) => s == BluetoothAdapterState.on)
          .first
          .timeout(const Duration(seconds: 8));
    } catch (_) {}

    // Connect DIRECTLY to the paired ring by id — the LoraFit approach. We do
    // NOT scan: once the ring is bonded it connects to Android and stops
    // advertising, so a scan can never find it. A direct connect by id attaches
    // to the bonded ring (or initiates a connection when it is in range/awake).
    final dev = BluetoothDevice.fromId(store.pairedRingId!);
    deviceName = store.pairedRingName ?? 'SR116';
    _set(SR116Status.connecting, 'Connecting to $deviceName…');
    try {
      // Clear Android's stale GATT cache first (LoraFit's refreshDeviceCache
      // trick) — improves reconnect reliability after the ring changes state.
      try {
        await dev.clearGattCache();
      } catch (_) {}
      await dev.connect(timeout: const Duration(seconds: 20), autoConnect: false);
      try {
        await dev.requestMtu(512);
      } catch (_) {}
      // Start fast for the connect-time sync; _startAutoSync drops to the
      // low-power interval once that is done (see _setLinkFast).
      _linkFast = null;
      await _setLinkFast(true);
      final services = await dev.discoverServices();
      // One-time GATT dump (chip/SUOTA recon): list every service + char UUID.
      for (final s in services) {
        debugPrint('SR116 GATT svc ${_short(s.uuid)} chars='
            '${s.characteristics.map((c) => _short(c.uuid)).join(",")}');
      }
      for (final s in services) {
        for (final c in s.characteristics) {
          switch (_short(c.uuid)) {
            case SR116Uuids.writeChar:
              _write = c;
              break;
            case SR116Uuids.notifyChar:
              _notify = c;
              break;
          }
        }
        if (_short(s.uuid) == '180f') {
          for (final c in s.characteristics) {
            if (_short(c.uuid) == '2a19') {
              try {
                final v = await c.read();
                if (v.isNotEmpty) {
                  batteryPercent = v[0];
                  store.addBatteryReading(v[0]);
                }
              } catch (_) {}
            }
          }
        }
        // Dialog SUOTA service: read SUOTA_VERSION once to identify the chip
        // generation (firmware-mod recon). Read-only, harmless.
        if (_short(s.uuid) == SR116Uuids.suotaService) {
          // SUOTA_MEM_INFO (6c53db25…) returns the memory device/type; read it
          // alongside VERSION for chip recon. Log every attempt unconditionally.
          const memInfoChar = '6c53db25-47a1-45fe-a022-7c92fb334fd4';
          for (final c in s.characteristics) {
            final cu = _short(c.uuid);
            if (cu == SR116Uuids.suotaVersionChar || cu == memInfoChar) {
              final name = cu == memInfoChar ? 'MEM_INFO' : 'VERSION';
              final props = c.properties;
              try {
                final v = await c.read();
                final hex = v.map((b) => b.toRadixString(16).padLeft(2, '0'))
                    .join(' ');
                if (cu == SR116Uuids.suotaVersionChar && v.isNotEmpty) {
                  suotaVersion = v[0];
                  store.setDeviceInfo(suota: v[0]);
                }
                debugPrint('SR116 SUOTA_$name len=${v.length} raw=[$hex] '
                    'read=${props.read} notify=${props.notify}');
              } catch (e) {
                debugPrint('SR116 SUOTA_$name read failed '
                    '(read=${props.read}): $e');
              }
            }
          }
        }
      }
      if (_write == null || _notify == null) {
        _set(SR116Status.idle, 'SR116 characteristics missing.');
        await dev.disconnect();
        return false;
      }
      await _notify!.setNotifyValue(true);
      _notifySub = _notify!.onValueReceived.listen(_onNotify);
      // Long-mic probe: also listen on the secondary notify char ff14 (svc
      // ff12, handle 0x1f) in case the ring-mic stream is delivered there.
      _ff14Sub?.cancel();
      _ff14Sub = null;
      for (final s in services) {
        for (final c in s.characteristics) {
          if (_short(c.uuid) == 'ff14' && c.properties.notify) {
            try {
              await c.setNotifyValue(true);
              _ff14Sub = c.onValueReceived.listen(_onFf14);
              debugPrint('SR116 ff14 notify subscribed');
            } catch (e) {
              debugPrint('SR116 ff14 subscribe failed: $e');
            }
          }
        }
      }
      _connSub = dev.connectionState.listen((s) {
        if (s == BluetoothConnectionState.disconnected) _onDisconnected();
      });
      _device = dev;
      // Refresh the remembered address (helps when it is stable; harmless if it
      // rotates — we also match by name).
      if (dev.remoteId.str != store.pairedRingId) {
        store.pairedRingId = dev.remoteId.str;
        store.save();
      }
      await _ensureOpus();
      _decoder ??= SimpleOpusDecoder(sampleRate: 16000, channels: 1);
      _set(SR116Status.connected, 'Connected to $deviceName');
      await _setClock();
      try {
        await _write34(sr116DeviceInfo());
        await _write34(sr116SetAppInfo(store.appId)); // bind ring to this app
        await _write34(sr116SetAppRunningInfo(0)); // app active (LoraFit parity)
        await _write34(sr116QueryDeviceFeature()); // -> caps on cmd 0x37
        await _write34(sr116QueryAudioState()); // -> recording state on cmd 0x2F
        await sendUserProfile(); // so calorie/distance math uses real body data
        if (store.autoHr) await _sendAutoHr(); // apply the stored auto-HR pref
        await _applyRingSettings(); // step goal, time format, wear-hand
        await _write34(sr116BlinkLed(1)); // visible "connected" confirmation
      } catch (_) {}
      _startAutoSync();
      // Settings are certainly loaded by now: (re)apply the foreground service
      // (background sync / Hermes voice). The startup call can run before the
      // store has loaded and wrongly stop it.
      applyBackgroundSync();
      return true;
    } catch (e) {
      _set(SR116Status.idle, 'Connect failed: $e');
      return false;
    }
  }

  bool _autoConnect = false;
  Timer? _reconnectTimer;
  Timer? _quickRetryTimer;
  Timer? _autoSyncTimer;
  Timer? _activityPollTimer;
  Timer? _heartbeatTimer;

  // Pull new offline recordings automatically: once shortly after connecting,
  // then periodically — so a 4-tap voice note appears without a manual sync.
  void _startAutoSync() {
    _autoSyncTimer?.cancel();
    // Remove converted copies an older build left beside each recording.
    store.recordingsDir().then((d) async {
      await for (final e in d.list()) {
        if (e is File && e.path.endsWith('.wav.wav')) {
          try {
            await e.delete();
          } catch (_) {}
        }
      }
    }).catchError((_) {});
    Future.delayed(const Duration(seconds: 2), () async {
      if (_write == null) return;
      await refreshActivity(quiet: true); // load today's steps on connect
      await syncRecordings();
      await syncSleep();
      await syncHealthHistory();
      store.markSynced();
      try {
        final sw = Stopwatch()..start();
        final r = await _device?.readRssi(timeout: 8);
        debugPrint('SR116 link rssi=$r (read took ${sw.elapsedMilliseconds} ms)');
      } catch (e) {
        debugPrint('SR116 link rssi read failed: $e');
      }
      if (!_pttActive && !_syncingRecordings && !flashing) {
        await _setLinkFast(false);
      }
    });
    _autoSyncTimer = Timer.periodic(const Duration(seconds: 120), (_) {
      // Skip automatic retries of a file that already stalled (it restarts
      // from packet 1 every time and ties the ring up); a manual sync retries.
      if (status == SR116Status.connected && !_stalledFilePending) {
        syncRecordings(auto: true);
      }
    });
    // App heartbeat (0x3E). Stock firmware arms a 5 s watchdog after the
    // first 0x3E (V132 0x1000a5c8 -> "ble heartbeat timeout") which cancels
    // audio uploads, so it needs a ping every 2 s (LoraFit does the same).
    // V135 raises that to 60 s, but its second limit (0x1000a632, 15 s while
    // audio is active) is still stock, so ping every 6 s there. V136 raises
    // both to 60 s: ping every 20 s.
    _heartbeatTimer?.cancel();
    var beat = 0;
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (_write == null) return;
      final fw = store.devFw ?? fwVersion ?? 0;
      final every = fw >= 136 ? 10 : (fw == 135 ? 3 : 1);
      if (beat++ % every != 0) return;
      try {
        await _write34(sr116AppHeartbeat());
      } catch (_) {}
    });
    // Poll steps more often so the count visibly tracks movement.
    _activityPollTimer?.cancel();
    _activityPollTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (status == SR116Status.connected && appVisible) {
        refreshActivity(quiet: true);
      }
    });
    _batteryTimer?.cancel();
    _batteryTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      readBattery();
    });
  }

  Timer? _batteryTimer;

  /// Read the ring's battery level (BLE Battery Service 2a19) and log it.
  Future<void> readBattery() async {
    final dev = _device;
    if (dev == null || flashing) return;
    try {
      for (final s in dev.servicesList) {
        for (final c in s.characteristics) {
          if (_short(c.uuid) == '2a19') {
            final v = await c.read();
            if (v.isNotEmpty) {
              batteryPercent = v[0];
              store.addBatteryReading(v[0]);
              debugPrint('SR116 BATTERY ${v[0]}%');
              notifyListeners();
            }
            return;
          }
        }
      }
    } catch (_) {}
  }

  /// Keep the ring connected like the R13 (auto-reconnect on drop).
  bool _connecting = false;

  static const _bgChannel = MethodChannel('ringularity/bgsync');

  /// Start/stop the Android foreground service that keeps this process alive in
  /// the background so the sync loop keeps running with the app backgrounded.
  Future<void> applyBackgroundSync() async {
    try {
      // Hermes voice also needs the foreground service: Android blocks network
      // for backgrounded apps (blocked=APP_BACKGROUND kills the sockets), and a
      // foreground service keeps the process "not in background".
      final on = (store.backgroundSync || store.hermesEnabled) && store.isPaired;
      await _bgChannel.invokeMethod(on ? 'start' : 'stop');
    } catch (e) {
      debugPrint('SR116 bgsync channel: $e');
    }
  }

  void startAutoConnect() {
    _autoConnect = true;
    applyBackgroundSync();
    _tryAutoConnect();
    // Keep trying: the ring drops BLE when idle and only advertises when awake,
    // so re-attempt periodically (cheap no-op once connected).
    _reconnectTimer?.cancel();
    // Direct connect-by-id does NOT scan, so frequent retries are fine (no scan
    // throttle). Retry every 12s until attached.
    _reconnectTimer = Timer.periodic(const Duration(seconds: 12), (_) {
      _tryAutoConnect();
    });
  }

  Future<void> _tryAutoConnect() async {
    if (!_autoConnect || isConnected || findMode) return;
    _autoConnectTicks++;
    if (_connecting) {
      final age = DateTime.now().difference(_connectingSince).inSeconds;
      if (_autoConnectTicks % 5 == 0) {
        debugPrint('SR116 auto-connect waiting on an attempt started '
            '${age}s ago');
      }
      return;
    }
    debugPrint('SR116 auto-connect attempt #$_autoConnectTicks');
    if (!store.loaded) {
      // Pairing hasn't loaded from disk yet — wait a beat and let the timer retry.
      return;
    }
    if (!store.isPaired) return;
    await connect();
  }

  void stopAutoConnect() {
    _autoConnect = false;
    _reconnectTimer?.cancel();
  }

  // ------------------------------------------------------------- pairing
  /// Scan for nearby SR116 rings (for the pairing picker), strongest first.
  Future<List<ScanResult>> scanRings(
      {Duration timeout = const Duration(seconds: 8)}) async {
    try {
      await FlutterBluePlus.turnOn();
    } catch (_) {}
    final found = <String, ScanResult>{};
    final sub = FlutterBluePlus.onScanResults.listen((results) {
      for (final r in results) {
        final n = r.advertisementData.advName;
        final isRing = n.toUpperCase().startsWith('SR116') ||
            r.advertisementData.serviceUuids.any((g) => _short(g) == 'fef5');
        if (isRing) found[r.device.remoteId.str] = r;
      }
    });
    await FlutterBluePlus.startScan(
        timeout: timeout, androidScanMode: AndroidScanMode.lowLatency);
    await Future.delayed(timeout);
    await FlutterBluePlus.stopScan();
    await sub.cancel();
    return found.values.toList()..sort((a, b) => b.rssi.compareTo(a.rssi));
  }

  /// Pair with [r]: remember it, connect (which binds it via setAppInfo), then
  /// create an Android bond like LoraFit does. Bond failure is non-fatal.
  Future<bool> pairWith(ScanResult r) async {
    if (isConnected) {
      stopAutoConnect();
      try {
        await _device?.disconnect();
      } catch (_) {}
    }
    final name = r.advertisementData.advName.isEmpty
        ? 'SR116'
        : r.advertisementData.advName;
    store.setPairedRing(r.device.remoteId.str, name);
    if (!await connect()) return false;
    try {
      await r.device.createBond();
    } catch (e) {
      debugPrint('SR116 createBond: $e');
    }
    _autoConnect = true;
    await blinkLed(3);
    _set(SR116Status.connected, 'Paired with $name.');
    return true;
  }

  /// Unpair: tell the ring (0x43), drop the Android bond, forget it here.
  Future<void> forgetRing() async {
    final dev = _device;
    if (isConnected) {
      try {
        await _write34(sr116RequestUnbind());
      } catch (_) {}
    }
    stopAutoConnect();
    try {
      await dev?.removeBond();
    } catch (_) {}
    try {
      await dev?.disconnect();
    } catch (_) {}
    store.setPairedRing(null, null);
    applyBackgroundSync();
    _set(SR116Status.idle, 'Ring forgotten.');
  }

  /// Reboot the ring (0x27 [00]). It reconnects on its own afterwards.
  Future<void> rebootRing() async {
    if (_write == null) return;
    try {
      await _write34(sr116DeviceOperation(0));
    } catch (_) {}
    _set(SR116Status.connected, 'Rebooting ring…');
  }

  /// Factory reset (0x27 [02]). Syncs everything first so nothing on the ring
  /// is lost, then wipes the ring, drops the bond and unpairs here — re-pair
  /// once it restarts.
  Future<bool> factoryReset() async {
    if (!isConnected && !await connect()) return false;
    _set(SR116Status.syncing, 'Saving ring data before reset…');
    try {
      await syncAll();
    } catch (_) {}
    final dev = _device;
    _set(SR116Status.syncing, 'Resetting ring…');
    try {
      await _write34(sr116DeviceOperation(2));
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 800));
    stopAutoConnect();
    try {
      await dev?.removeBond();
    } catch (_) {}
    try {
      await dev?.disconnect();
    } catch (_) {}
    store.setPairedRing(null, null);
    applyBackgroundSync();
    _set(SR116Status.idle, 'Ring reset. Pair it again once it restarts.');
    return true;
  }

  void _onDisconnected() {
    _notifySub?.cancel();
    _ff14Sub?.cancel();
    _connSub?.cancel();
    _autoSyncTimer?.cancel();
    _activityPollTimer?.cancel();
    _heartbeatTimer?.cancel();
    _batteryTimer?.cancel();
    _device = null;
    _write = null;
    _notify = null;
    _set(SR116Status.idle, 'Disconnected');
    if (_autoConnect) {
      // One quick retry. This must NOT replace _reconnectTimer: that is the
      // repeating 12 s retry, and cancelling it here meant a single failed
      // retry left the app disconnected for good.
      _quickRetryTimer?.cancel();
      _quickRetryTimer = Timer(const Duration(seconds: 4), () {
        if (_autoConnect && !isConnected && !findMode) connect();
      });
      if (_reconnectTimer == null || !_reconnectTimer!.isActive) {
        _reconnectTimer = Timer.periodic(const Duration(seconds: 12), (_) {
          _tryAutoConnect();
        });
      }
    }
  }

  Future<void> disconnect() async {
    try {
      await _device?.disconnect();
    } catch (_) {}
    _onDisconnected();
  }

  // ---------------------------------------------------------------- notify
  StreamSubscription<List<int>>? _ff14Sub;
  int _ff14Count = 0;
  void _onFf14(List<int> value) {
    _ff14Count++;
    final hex = value.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    if (_pttActive) {
      final ms = _holdAt == null
          ? -1
          : DateTime.now().difference(_holdAt!).inMilliseconds;
      _pttRaw.add('$ms ff14 len=${value.length} $hex');
    }
    if (_ff14Count <= 20 || _ff14Count % 50 == 0) {
      debugPrint('SR116 ff14 #$_ff14Count len=${value.length} '
          '[${hex.length > 80 ? hex.substring(0, 80) : hex}]');
    }
  }

  void _onNotify(List<int> value) {
    final packets = _parser.add(value);
    for (final p in packets) {
      if (_probeActive && p.cmd != SR116Cmd.getOfflineAudio) {
        _probePkts.add(p);
        _probeLastAt = DateTime.now();
      }
      // During a push-to-talk hold, tally every packet type and dump the first
      // of each so we can see how live audio is delivered.
      if (_pttActive || (ringMicPtt && p.cmd == 0x28)) {
        final ms = _holdAt == null
            ? -1
            : DateTime.now().difference(_holdAt!).inMilliseconds;
        _pttRaw.add('$ms ${p.cmd.toRadixString(16)} ${p.total} ${p.current} '
            '${p.data.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}');
      }
      if (_pttActive && p.cmd != 0x28) {
        final n = (_pttCmdCounts[p.cmd] ?? 0) + 1;
        _pttCmdCounts[p.cmd] = n;
        if (p.cmd == 0x32 && n == 1) {
          // First live audio packet: the ring is really listening now.
          pttListening = true;
          HermesBridge.instance.vibrate(const [0, 35]);
          notifyListeners();
        }
        if (n == 1) {
          final head = p.data.take(24).map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
          debugPrint('SR116 PTT first cmd=0x${p.cmd.toRadixString(16)} '
              'tot=${p.total} cur=${p.current} len=${p.data.length} [$head]');
        }
      }
      // Log every non-audio packet so we can spot gesture/press-hold events.
      if (p.cmd != SR116Cmd.getOfflineAudio && p.cmd != 0x32) {
        debugPrint('SR116 pkt cmd=0x${p.cmd.toRadixString(16)} '
            'tot=${p.total} cur=${p.current} '
            'data=[${p.data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}]');
      }
      switch (p.cmd) {
        case SR116Cmd.getOfflineAudio: // 0x34 — audio frames (parser collected)
          _lastAudioAt = DateTime.now();
          // Header total/current = packet count / index for the file (per the
          // V132 upload builder, fields 0x710/0x712). Used to detect a stalled
          // vs completed transfer instead of guessing from silence.
          _audioPkts++;
          if (_audioPkts == 1) _audioFirstCur = p.current;
          _audioTotal = p.total;
          _audioCur = p.current;
          if (_audioPkts == 1 || _audioPkts % 500 == 0) {
            debugPrint('SR116 0x34 pkt#$_audioPkts tot=${p.total} '
                'cur=${p.current} len=${p.data.length}');
          }
          break;
        case 0x28: // press-and-hold gesture: [01]=down/start, [02]=up/release
          if (p.data.isNotEmpty && (p.data[0] == 1 || p.data[0] == 2)) {
            final down = p.data[0] == 1;
            // While the ring is recording to its own storage (4 taps), a
            // hold must not start push-to-talk: answering it asks the ring
            // to switch its microphone to live streaming mid-recording.
            if (down && isRecording == true) {
              _holdIgnored = true;
              debugPrint('SR116 hold ignored: ring is recording');
              break;
            }
            if (!down && _holdIgnored) {
              _holdIgnored = false;
              break;
            }
            if (down && ringMicPtt && !_pttActive) {
              // Must land within 500 ms of the hold: bypass the write queue and
              // use write-without-response (33f3 props 0x0c allow it).
              _holdAt = DateTime.now();
              final sel = sr116BuildPacket(0x28, data: [0x01, 0x01]);
              _write?.write(sel, withoutResponse: true).then((_) {
                debugPrint('SR116 LONGMIC selection [01 01] sent +'
                    '${DateTime.now().difference(_holdAt!).inMilliseconds}ms');
              }, onError: (e) => debugPrint('SR116 LONGMIC selection failed: $e'));
            }
            onPressHold?.call(down);
            if (pushToTalkEnabled) _handlePtt(down);
          }
          break;
        case SR116Cmd.queryDeviceFeature: // 0x37 — recorder capability flags
          // LoraFit maps 4 booleans: remote-recording, recording-storage,
          // alarm, classic-BT. Exact bit positions are unconfirmed (the vendor
          // parser wasn't decompilable), so log raw and decode the low bits of
          // the first few bytes; refine once we see a real payload.
          // Live sample: raw=[00 01] on a ring that DOES store recordings, so the
          // payload is per-byte booleans, not a bitmask. Order inferred from
          // LoraFit's key order (remote-rec, storage, alarm, classic-BT);
          // provisional — the vendor parser wasn't decompilable.
          debugPrint('SR116 deviceFeature raw=[${p.data.map((b) => b
              .toRadixString(16)
              .padLeft(2, '0')).join(' ')}]');
          bool? at(int i) => i < p.data.length ? p.data[i] != 0 : null;
          capRemoteRecording = at(0);
          capRecordingStorage = at(1);
          capAlarm = at(2);
          capClassicBt = at(3);
          debugPrint('SR116 caps: remoteRec=$capRemoteRecording '
              'storage=$capRecordingStorage alarm=$capAlarm '
              'classicBt=$capClassicBt');
          notifyListeners();
          break;
        case SR116Cmd.queryAudioState: // 0x2F — 0x50 recording / 0x40 idle
          if (p.data.isNotEmpty) {
            // bit 0x10 = recording on the ring, bit 0x20 = uploading
            final was = isRecording;
            isRecording = (p.data[0] & 0x10) != 0;
            // Recording just ended: fetch what is left without waiting for
            // the next timer tick.
            if (was == true && isRecording == false && p.data[0] == 0) {
              Future.delayed(const Duration(seconds: 2),
                  () => syncRecordings(auto: true));
            }
            debugPrint('SR116 audioState: '
                '${isRecording! ? "RECORDING" : "idle"} (0x${p.data[0]
                .toRadixString(16)})');
            notifyListeners();
          }
          break;
        case SR116Cmd.deviceInfo: // 0x25 — [u16 fw][6B mac][u16 mfr][u16 model]
          // Layout from LoraFit p97.parseCommandData (all little-endian):
          //   fw=u16@0, mac=6B@2, manufacturer_code=u16@8, product_model=u16@10
          if (p.data.length >= 12) {
            int u16(int o) => p.data[o] | (p.data[o + 1] << 8);
            fwVersion = u16(0);
            deviceMac = p.data
                .sublist(2, 8)
                .map((b) => b.toRadixString(16).padLeft(2, '0'))
                .join(':');
            manufacturerCode = u16(8);
            productModel = u16(10);
            store.setDeviceInfo(
                fw: fwVersion,
                mac: deviceMac,
                model: productModel,
                mfr: manufacturerCode);
            debugPrint('SR116 deviceInfo: fw=$fwVersion mac=$deviceMac '
                'mfr=0x${manufacturerCode!.toRadixString(16)}($manufacturerCode) '
                'model=0x${productModel!.toRadixString(16)}($productModel) '
                '-> projectCode=$projectCode');
            notifyListeners();
          }
          break;
        case 0x2A: // empty-day replies for 0x21/0x22/0x23/0x24: [u32 day][00 00]
        case 0x2B:
        case 0x2C:
        case 0x2D:
          _histEmptyAt = DateTime.now();
          break;
        case SR116Cmd.sleepData: // 0x22 — sleep history (multi-packet)
          _sleepBuf.addAll(p.data);
          _lastHistAt = DateTime.now();
          break;
        case SR116Cmd.healthRecord: // 0x24 — HR/health history (multi-packet)
          _healthBuf.addAll(p.data);
          _lastHistAt = DateTime.now();
          break;
        case SR116Cmd.queryFileCount: // 0x3D — number of stored offline files
          debugPrint('SR116 raw 0x3D (file count): '
              '${p.data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}');
          final count = p.data.isEmpty
              ? 0
              : (p.data.length >= 2 ? p.data[0] | (p.data[1] << 8) : p.data[0]);
          if (!(_fileCountCompleter?.isCompleted ?? true)) {
            _fileCountCompleter!.complete(count);
          }
          break;
        case 0x0B: // HR result: [4B ts][00 00][value]
          if (p.data.isNotEmpty) {
            final hr = p.data.last;
            if (hr > 0 && !(_hrCompleter?.isCompleted ?? true)) {
              _hrCompleter!.complete(hr);
            } else if (hr >= 30 && hr <= 230) {
              // Late / replayed result (V132 queues it and sends on reconnect).
              store.addHeartRate(hr);
              debugPrint('SR116 late HR result stored: $hr bpm');
            }
          }
          break;
        case 0x18: // SpO2 result
          if (p.data.isNotEmpty) {
            final v = p.data.last;
            if (v > 0 && !(_spo2Completer?.isCompleted ?? true)) {
              _spo2Completer!.complete(v);
            } else if (v >= 70 && v <= 100) {
              store.addSpo2(v);
              debugPrint('SR116 late SpO2 result stored: $v%');
            }
          }
          break;
        case 0x1D: // current-day steps / calories / distance
          // Layout re-derived from a real 1999-step packet (2026-11-28):
          //   96 7c 0a 6b | 00 00 | cf 07 | 00 00 | 36 00 | 0d 06
          //   [u32 ts][u16 flag][u16 steps][u16 reserved][u16 calories][u16 dist_m]
          //   -> steps=1999, calories=54 kcal, distance=1549 m (~0.78 m/stride).
          // NOTE: the earlier parser read distance@8 (always 0 -> "never updates")
          // and showed distance@12 as calories (1549 -> absurd). Both fixed here.
          // calories are computed on-ring from the stored user profile.
          debugPrint('SR116 raw 0x1D: '
              '${p.data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}');
          if (p.data.length >= 14) {
            int u16(int o) => p.data[o] | (p.data[o + 1] << 8);
            store.setActivity(SR116Activity(
                u16(6), u16(12), u16(10), DateTime.now()));
            if (!(_activityCompleter?.isCompleted ?? true)) {
              _activityCompleter!.complete(true);
            }
          }
          break;
      }
    }
  }

  // Serialised write queue with retry: commands go out one at a time and each
  // retries a couple of times on a transient BLE write failure (LoraFit does
  // the same). Audio arrives via notifications, so serialising writes is cheap.
  Future<void> _writeChain = Future<void>.value();
  Future<void> _write34(List<int> pkt) {
    if (flashing) return Future.value(); // nothing else talks to the ring
    final r = _writeChain.then((_) => _doWrite(pkt));
    _writeChain = r.then((_) {}, onError: (_) {});
    return r;
  }

  Future<void> _doWrite(List<int> pkt) async {
    final c = _write;
    if (c == null) return;
    if (pkt.length >= 4 && pkt[2] != 0x3e) {
      // Diagnostic: every command the app sends (to correlate with the ring
      // cancelling long offline uploads mid-transfer).
      debugPrint('SR116 TX cmd=0x${(pkt[2] | (pkt[3] << 8)).toRadixString(16)} '
          'len=${pkt.length}${_audioPkts > 0 ? ' (during pull pkt#$_audioPkts)' : ''}');
    }
    for (var attempt = 0;; attempt++) {
      try {
        await c
            .write(pkt, withoutResponse: false)
            .timeout(const Duration(seconds: 4));
        return;
      } catch (e) {
        if (attempt >= 2) {
          debugPrint('SR116 write failed after 3 tries: $e');
          return;
        }
        await Future.delayed(const Duration(milliseconds: 180));
      }
    }
  }

  // ------------------------------------------------------------ pull audio
  /// Pull all offline recording data currently on the ring, decode to a WAV,
  /// and store it. Returns the new recording (or null if nothing came).
  /// Pull every stored recording: for each file, request it, save it, then
  /// send the 0x36 clear so the ring advances to the next (without clearing we
  /// kept re-pulling the first file). Dedup guard stops if a pull repeats.
  /// Set when a pull stalls before current==total; cleared on a complete
  /// pull or an empty ring. Blocks the 2-min auto-sync from re-pulling it.
  bool _stalledFilePending = false;

  bool _syncingRecordings = false;

  /// [auto] = started by the timer, not by the user: while the ring is
  /// recording it waits for a batch of files instead of pulling each one.
  Future<SR116Recording?> syncRecordings({bool auto = false}) async {
    if (_pttActive) return null; // don't reset the parser mid push-to-talk
    // Never run two pulls at once (startup sync + timer/button overlapped and
    // saved the same file twice).
    if (_syncingRecordings) return null;
    _syncingRecordings = true;
    try {
      return await _syncRecordingsInner(auto);
    } finally {
      _syncingRecordings = false;
      if (_write == null) {
        // Dropped while syncing: never leave a "connected" status behind,
        // or auto-reconnect would not run.
        if (status != SR116Status.idle) {
          _set(SR116Status.idle, 'Disconnected');
        }
      } else if (!_pttActive && !flashing) {
        _setLinkFast(false);
      }
    }
  }

  Future<SR116Recording?> _syncRecordingsInner(bool auto) async {
    if (!isConnected || _write == null) {
      if (!await connect()) return null;
    }

    // Ask how many files are stored so we clear with the correct remaining
    // count (never deleting a file we haven't pulled).
    _set(SR116Status.syncing, 'Checking ring…');
    int? fileCount;
    _fileCountCompleter = Completer<int>();
    await _write34(sr116BuildPacket(SR116Cmd.queryFileCount));
    try {
      fileCount = await _fileCountCompleter!.future
          .timeout(const Duration(seconds: 5));
    } catch (_) {}
    debugPrint('SR116 file count = $fileCount');

    // Keep the recording flag current even when no file is finished yet
    // (the ring does not announce a recording started with 4 taps).
    if (auto && fileCount == 0) {
      await _write34(sr116QueryAudioState());
    }
    // Nothing stored — don't sit through the long transfer wait.
    if (fileCount == 0) {
      _stalledFilePending = false;
      _set(SR116Status.connected, 'No recordings on the ring.');
      return null;
    }

    if (auto && fileCount != null) {
      // Refresh the recording flag (the ring answers on 0x2F).
      await _write34(sr116QueryAudioState());
      await Future.delayed(const Duration(milliseconds: 400));
      if (isRecording == true && fileCount < recordingBatchFiles) {
        debugPrint('SR116 batching: recording, $fileCount file(s) waiting');
        _set(SR116Status.connected,
            'Recording… $fileCount piece${fileCount == 1 ? '' : 's'} waiting');
        return null;
      }
    }
    await _setLinkFast(true);

    SR116Recording? last;
    var saved = 0;
    int? prevSig;
    final maxIter = (fileCount != null && fileCount > 0) ? fileCount : 20;

    for (var iter = 0; iter < maxIter; iter++) {
      final frames = await _pullOneFile();
      if (frames.isEmpty) break; // nothing (more) on the ring
      // The header says how many packets the file has (12 frames each, the
      // last may be short). Never delete a file we hold less of than that.
      if (_lastPullComplete &&
          _audioTotal > 1 &&
          frames.length < (_audioTotal - 1) * 12) {
        debugPrint('SR116 pull short: ${frames.length} frames for '
            '$_audioTotal packets — treating as incomplete');
        _lastPullComplete = false;
      }
      if (!_lastPullComplete) {
        if (_write == null) {
          // The link dropped mid-transfer. Not a stalled file: stay
          // "disconnected" so auto-reconnect runs and the sync retries.
          debugPrint('SR116 pull aborted by disconnect at '
              'cur=$_audioCur/$_audioTotal — not saved, not cleared');
          _set(SR116Status.idle, 'Disconnected during transfer');
          return last;
        }
        _stalledFilePending = true;
        // Partial transfer: do NOT save (it would duplicate on the next pull,
        // since the ring restarts the file) and do NOT send the 0x36 delete.
        debugPrint('SR116 pull INCOMPLETE: ${frames.length} frames, '
            'cur=$_audioCur/$_audioTotal — not saved, not cleared');
        _set(SR116Status.connected,
            'Transfer stalled at $_audioCur/$_audioTotal packets; '
            'nothing saved. Try sync again.');
        return last;
      }
      _stalledFilePending = false;
      final sig = _sigOf(frames);
      if (prevSig != null && sig == prevSig) break; // clear didn't advance
      prevSig = sig;

      last = await _decodeAndSave(frames, _parser.firstAudioTimestamp);
      _askHermes(last, live: false);
      saved++;

      if (fileCount != null && fileCount > 0) {
        // Known count: safe to clear with the correct remaining so the ring
        // advances to the next file (never deletes an un-pulled one).
        final remaining = (fileCount - saved).clamp(0, 65535);
        await _write34(sr116BuildPacket(SR116Cmd.clearOfflineAudio,
            data: [remaining & 0xff, (remaining >> 8) & 0xff]));
        await Future.delayed(const Duration(milliseconds: 800));
        if (saved >= fileCount) break;
      } else {
        // Unknown count: don't risk a destructive clear — stop after one.
        _set(SR116Status.connected,
            'Synced 1 recording (ring file-count unknown; re-sync for more).');
        return last;
      }
    }

    _set(SR116Status.connected,
        saved > 0 ? 'Saved $saved recording(s).' : 'No new recordings.');
    if (saved > 0) await blinkLed(2); // visible "sync done" confirmation
    return last;
  }

  int _audioPkts = 0;
  int _audioTotal = 0;
  int _audioCur = 0;
  int _audioFirstCur = 0;
  bool _lastPullComplete = true;

  /// Request one offline file and collect its Opus frames until the ring
  /// reports the last packet (header current >= total). A silence before
  /// that is a stall: wait up to 20 s for it to resume, else report partial.
  Future<List<Uint8List>> _pullOneFile() async {
    _parser.reset();
    _lastAudioAt = DateTime.fromMillisecondsSinceEpoch(0);
    _audioPkts = 0;
    _audioTotal = 0;
    _audioCur = 0;
    _audioFirstCur = 0;
    _lastPullComplete = true;
    await _write34(sr116StopTransfer());
    await Future.delayed(const Duration(milliseconds: 1200));
    await _write34(sr116RequestOfflineAudio());
    final start = DateTime.now();
    var stallLogged = false;
    // Long files (10+ min ≈ 30k+ frames) need more than the old 2 min cap.
    while (DateTime.now().difference(start) < const Duration(minutes: 15)) {
      await Future.delayed(const Duration(milliseconds: 300));
      final n = _parser.opusFrames.length;
      final idle = DateTime.now().difference(_lastAudioAt);
      // Trust the header only if it looks like a real packet count (>1);
      // otherwise fall back to the old 2.5 s idle rule.
      final headerOk = _audioTotal > 1;
      final reachedEnd = headerOk ? _audioCur >= _audioTotal
          : idle > const Duration(milliseconds: 2500);
      if (n > 0 && reachedEnd && idle > const Duration(milliseconds: 800)) {
        debugPrint('SR116 pull complete: $_audioPkts pkts, '
            'cur=$_audioCur/$_audioTotal (first cur=$_audioFirstCur), '
            '$n frames');
        break;
      }
      if (_write == null) {
        _lastPullComplete = false;
        break; // disconnected: nothing more will arrive
      }
      if (n > 0 && headerOk && !reachedEnd &&
          idle > const Duration(milliseconds: 2500)) {
        if (!stallLogged) {
          stallLogged = true;
          debugPrint('SR116 pull stalled at cur=$_audioCur/$_audioTotal '
              '($_audioPkts pkts, $n frames) — waiting');
        }
        if (idle > const Duration(seconds: 20)) {
          // Header fields unusable (total 0/1)? Fall back to old behaviour.
          _lastPullComplete = false;
          debugPrint('SR116 pull gave up: cur=$_audioCur/$_audioTotal '
              'complete=$_lastPullComplete');
          break;
        }
      } else {
        stallLogged = false;
      }
      // Nothing is coming — don't hang for 2 minutes.
      if (n == 0 &&
          DateTime.now().difference(start) > const Duration(seconds: 7)) {
        break;
      }
      if (n > 0) _set(SR116Status.syncing, 'Receiving… $n frames');
    }
    return List<Uint8List>.from(_parser.opusFrames);
  }

  int _sigOf(List<Uint8List> frames) {
    var h = frames.length;
    if (frames.isNotEmpty) {
      for (final b in frames.first) {
        h = (h * 31 + b) & 0x7fffffff;
      }
      for (final b in frames.last) {
        h = (h * 31 + b) & 0x7fffffff;
      }
    }
    return h;
  }

  Future<SR116Recording> _decodeAndSave(List<Uint8List> frames, int? tsRaw,
      {String kind = 'ring'}) async {
    _set(SR116Status.syncing, 'Decoding ${frames.length} frames…');
    final pcm = <int>[];
    for (final f in frames) {
      try {
        pcm.addAll(_decoder!.decode(input: f));
      } catch (_) {}
    }
    final wav = sr116PcmToWav(pcm);
    final dir = await store.recordingsDir();
    final id = DateTime.now().millisecondsSinceEpoch.toString();
    // On-ring recordings keep the ring's own Opus packets in an .ogg file
    // (~7 MB/h instead of ~115 MB/h as WAV). Push-to-talk clips stay WAV.
    final ogg = kind == 'ring';
    final path = '${dir.path}/rec_$id.${ogg ? 'ogg' : 'wav'}';
    // Use the ring's embedded record-time (6-byte ts, seconds or ms), not now.
    final recordedAt = (tsRaw != null && tsRaw > 0)
        ? (tsRaw > 100000000000
            ? sr116RingTime(tsRaw ~/ 1000)
            : sr116RingTime(tsRaw))
        : DateTime.now();
    final addSec = pcm.length / 16000.0;
    if (ogg) {
      final prev = await _appendToPrevious(frames, addSec, recordedAt);
      if (prev != null) {
        if (store.autoTranscribe) {
          _transcribeTemp(wav, (t) => store.appendTranscript(prev.id, t));
        }
        return prev;
      }
      await oggOpusWrite(path, frames);
    } else {
      await File(path).writeAsBytes(wav);
    }
    final rec = SR116Recording(
      id: id,
      recordedAt: recordedAt,
      durationSec: addSec,
      wavPath: path,
      kind: kind,
    );
    store.addRecording(rec);
    // Auto-transcribe in the background (serialized by the transcriber queue);
    // the transcript appears on the card when done.
    if (store.autoTranscribe) {
      _transcribeTemp(wav, (t) => store.setTranscript(rec.id, t, 'auto'));
    }
    return rec;
  }

  /// V135+ firmware cuts a long on-ring recording into 5-minute files without
  /// stopping the mic. If this piece starts where an earlier one ended,
  /// append it to the same file so the
  /// session shows as one recording (up to an hour each). Returns the
  /// extended recording, or null if this piece starts a new one.
  Future<SR116Recording?> _appendToPrevious(
      List<Uint8List> frames, double addSec, DateTime recordedAt) async {
    const splitSec = 300.0;
    SR116Recording? prev;
    for (final r in store.recordings) {
      if (r.kind != 'ring' || !r.wavPath.endsWith('.ogg')) continue;
      // One card per hour, so an all-day session stays browsable.
      if (r.durationSec > 3600 - 0.05) continue;
      // No "ended on a 5-minute boundary" test: V139 also cuts a file early
      // when it reaches the end of the ring's storage. A piece that starts
      // exactly where another ended is a continuation.
      final end = r.recordedAt
          .add(Duration(milliseconds: (r.durationSec * 1000).round()));
      // Ring timestamps are whole seconds; allow a little slack per piece.
      final slack = 2 + (r.durationSec / splitSec).round();
      if (recordedAt.difference(end).inSeconds.abs() <= slack) {
        prev = r;
        break;
      }
    }
    if (prev == null) return null;
    try {
      await oggOpusAppend(prev.wavPath, frames);
    } catch (e) {
      debugPrint('SR116 stitch failed: $e');
      return null;
    }
    store.extendRecording(prev.id, addSec);
    debugPrint('SR116 stitched ${addSec.toStringAsFixed(1)} s onto '
        '${prev.id} -> ${prev.durationSec.toStringAsFixed(1)} s');
    return prev;
  }

  /// Transcribe WAV bytes through a temporary file (Whisper needs a WAV on
  /// disk and leaves a converted copy next to it; both are removed).
  void _transcribeTemp(Uint8List wav, void Function(String) onText) {
    () async {
      final tmp = await getTemporaryDirectory();
      final path =
          '${tmp.path}/tr_${DateTime.now().microsecondsSinceEpoch}.wav';
      try {
        await File(path).writeAsBytes(wav);
        onText(await SR116Transcriber.instance.transcribeWav(path));
      } catch (_) {
      } finally {
        for (final p in [path, '$path.wav']) {
          try {
            await File(p).delete();
          } catch (_) {}
        }
      }
    }();
  }

  /// A 16 kHz WAV of [rec] for consumers that need one (Whisper, Hermes).
  /// WAV recordings are returned as they are; .ogg ones are decoded to a
  /// temporary file the caller should delete when [temporary] is true.
  Future<(String path, bool temporary)> wavFor(SR116Recording rec) async {
    if (!rec.wavPath.endsWith('.ogg')) return (rec.wavPath, false);
    await _ensureOpus();
    _decoder ??= SimpleOpusDecoder(sampleRate: 16000, channels: 1);
    final pcm = <int>[];
    for (final f in await oggOpusRead(rec.wavPath)) {
      try {
        pcm.addAll(_decoder!.decode(input: f));
      } catch (_) {}
    }
    final tmp = await getTemporaryDirectory();
    final path = '${tmp.path}/dec_${rec.id}.wav';
    await File(path).writeAsBytes(sr116PcmToWav(pcm));
    return (path, true);
  }

  /// Enable/disable the ring's built-in auto heart-rate (all day, every
  /// [intervalMin] minutes) — like the R13's periodic HR.
  /// Toggle auto heart-rate. Settable any time: the preference is stored now and
  /// pushed to the ring the next time it connects (this ring disconnects when
  /// idle, so settings can't require a live link).
  Future<void> setAutoHeartRate(bool enable) async {
    store.autoHr = enable;
    store.save();
    notifyListeners();
    if (isConnected) {
      await _sendAutoHr();
      _set(
          SR116Status.connected,
          enable
              ? 'Auto heart rate on (every ${store.autoHrMinutes} min).'
              : 'Auto heart rate off.');
    }
  }

  /// Change how often the ring measures HR/SpO2 on its own.
  Future<void> setAutoHrMinutes(int minutes) async {
    store.autoHrMinutes = minutes;
    store.save();
    notifyListeners();
    if (isConnected && store.autoHr) {
      await _sendAutoHr();
      _set(SR116Status.connected, 'Auto heart rate every $minutes min.');
    }
  }

  Future<void> _sendAutoHr() async {
    if (_write == null) return;
    try {
      await _write34(sr116BuildPacket(SR116Cmd.setAutoHr,
          data: [0, 0, 23, 59, store.autoHr ? 1 : 0, store.autoHrMinutes]));
    } catch (_) {}
  }

  /// Push the stored ring settings (step goal, clock format, wear-hand +
  /// brightness). Called on connect and whenever one changes while connected.
  Future<void> _applyRingSettings() async {
    if (_write == null) return;
    await _write34(sr116SetSportTarget(store.stepGoal));
    await _write34(sr116SetTimeFormat(store.is24h));
    await _write34(sr116SetAuxFunction(
        wearHand: store.wearHand,
        brightness: store.ledBrightness,
        shortVideo: store.tapRemote));
  }

  /// Change a ring setting: store it now, apply immediately if connected
  /// (otherwise it's applied on the next connect).
  Future<void> setStepGoal(int steps) async {
    store.setStepGoal(steps);
    if (isConnected) await _write34(sr116SetSportTarget(store.stepGoal));
  }

  Future<void> setTimeFormat24(bool is24h) async {
    store.setTimeFormat24(is24h);
    if (isConnected) await _write34(sr116SetTimeFormat(is24h));
  }

  /// Turn the ring's tap-remote gestures on/off (V132): stored, sent now via
  /// 0x3B and on every connect via the 0x0D shortVideoControl byte.
  Future<void> setTapRemote(bool on) async {
    store.setTapRemote(on);
    if (isConnected) await _write34(sr116SetTapRemote(on));
  }

  Future<void> setWearHand(int hand) async {
    store.setWearHand(hand);
    if (isConnected) {
      await _write34(sr116SetAuxFunction(
          wearHand: store.wearHand,
        brightness: store.ledBrightness,
        shortVideo: store.tapRemote));
    }
  }

  // ------------------------------------------------------ firmware OTA check
  String? firmwareCheckResult;
  bool firmwareChecking = false;

  /// Make the same OTA update check LoraFit makes (same URL). Sends only the
  /// product code + firmware version — no MAC, account or location — so nothing
  /// personal leaves the device. Reports whether a newer firmware is published.
  Future<void> checkFirmware() async {
    final code = store.devProjectCode;
    final fw = store.devFw ?? fwVersion;
    if (code == null || fw == null) {
      firmwareCheckResult = 'Connect the ring once first to read its version.';
      notifyListeners();
      return;
    }
    firmwareChecking = true;
    firmwareCheckResult = null;
    notifyListeners();
    try {
      final uri = Uri.parse(
          'https://api.lorafitwq.com/api/app/ota/getNewOtaPackage'
          '?deviceVersion=$fw&code=$code&auditStatus=1');
      final resp = await http.get(uri, headers: const {
        'appType': 'lorafit',
        'appVersion': '1.1.18-gp',
        'osType': 'android',
      }).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        firmwareCheckResult = 'Server error (${resp.statusCode}).';
      } else {
        final j = jsonDecode(resp.body) as Map<String, dynamic>;
        final ble = (j['data'] as Map?)?['ble'];
        if (ble == null) {
          firmwareCheckResult =
              'Up to date (v$fw) — no newer firmware published.';
        } else {
          final m = ble as Map;
          final v = m['version'] ?? m['versionName'] ?? m['newVersion'] ?? '?';
          firmwareCheckResult =
              '🎉 Update available: v$v! Tell me — we can fetch & study it.';
          debugPrint('SR116 OTA package found: $m');
        }
      }
    } catch (e) {
      firmwareCheckResult = 'Check failed (no network?).';
      debugPrint('SR116 OTA check: $e');
    } finally {
      firmwareChecking = false;
      notifyListeners();
    }
  }

  // --------------------------------------------- GATT fingerprint vs V132
  // Expected attribute table decoded from the sister-ring firmware
  // A5DA1001_V132.bin (app.bin @0x38d08..0x39149). Services = start handle,
  // characteristics = value handle (what Android's getInstanceId reports).
  // If the SR116 matches handle-for-handle, its BLE stack was built from the
  // same config as V132.
  static const List<(String, String, int, int)> _v132Gatt = [
    ('svc', 'fef5', 0x01, 0),
    ('chr', '5f78df94-798c-46f5-990a-b3eb6a065c88', 0x03, 0x10),
    ('chr', '8082caa8-41a6-4021-91c6-56f9b954cc34', 0x06, 0x0a),
    ('chr', '724249f0-5ec3-4b5f-8804-42345af08651', 0x08, 0x0a),
    ('chr', '6c53db25-47a1-45fe-a022-7c92fb334fd4', 0x0a, 0x02),
    ('chr', '9d84b9a3-000c-49d8-9183-855b673fda31', 0x0c, 0x0a),
    ('chr', '457871e8-d516-4ca1-9116-57d0b17b9cb2', 0x0e, 0x0e),
    ('chr', '64b4e8b5-0de5-401b-a21d-acc8db3b913a', 0x10, 0x02),
    ('chr', '42c3dfdd-77be-4d9c-8454-8f875267fb3b', 0x12, 0x02),
    ('chr', 'b7de1eea-823d-43bb-a3af-c4903dfce23c', 0x14, 0x02),
    ('svc', '56ff', 0x15, 0),
    ('chr', '33f3', 0x17, 0x0c),
    ('chr', '33f4', 0x19, 0x10),
    ('svc', 'ff12', 0x1b, 0),
    ('chr', 'ff15', 0x1d, 0x06),
    ('chr', 'ff14', 0x1f, 0x10),
    ('svc', '1800', 0x21, 0),
    ('chr', '2a00', 0x23, 0x02),
    ('chr', '2a01', 0x25, 0x02),
    ('svc', '1801', 0x26, 0),
    ('chr', '2a05', 0x28, 0x20),
    ('svc', '180f', 0x2a, 0),
    ('chr', '2a19', 0x2c, 0x12),
    ('svc', '180a', 0x2e, 0),
    ('chr', '2a50', 0x30, 0x02),
    ('svc', '1812', 0x31, 0),
    ('chr', '2a4a', 0x33, 0x02),
    ('chr', '2a4c', 0x35, 0x04),
    ('chr', '2a4b', 0x37, 0x02),
    ('chr', '2a4d', 0x39, 0x1a),
    ('chr', '2a4d', 0x3d, 0x1a),
    ('chr', '2a4d', 0x41, 0x1a),
    ('chr', '2a4d', 0x45, 0x1a),
    ('chr', '2a4d', 0x49, 0x12),
    ('chr', '2a33', 0x4d, 0x12),
    ('chr', '2a4e', 0x50, 0x06),
  ];
  static const _gattChannel = MethodChannel('ringularity/gatt');
  String? gattCompareResult;
  bool gattComparing = false;

  static String _shortStr(String u) {
    final s = u.toLowerCase();
    if (s.length == 36 &&
        s.endsWith('-0000-1000-8000-00805f9b34fb') &&
        s.startsWith('0000')) {
      return s.substring(4, 8);
    }
    return s;
  }

  static String _h(int v) => '0x${v.toRadixString(16).padLeft(2, '0')}';

  /// Read the live ring's real ATT handles (via a second, read-only native
  /// GATT client) and compare them with the V132 attribute table.
  Future<void> compareGattWithV132() async {
    final id = store.pairedRingId;
    if (id == null || !isConnected) {
      gattCompareResult = 'Connect the ring first.';
      notifyListeners();
      return;
    }
    gattComparing = true;
    gattCompareResult = null;
    notifyListeners();
    try {
      final raw = await _gattChannel
          .invokeListMethod<Map<dynamic, dynamic>>('handles', {'address': id});
      final live = <(String, String, int, int)>[
        for (final r in raw ?? const <Map<dynamic, dynamic>>[])
          if (r['kind'] != 'dsc')
            (
              r['kind'] as String,
              _shortStr(r['uuid'] as String),
              r['handle'] as int,
              r['props'] as int,
            ),
      ];
      for (final r in live) {
        debugPrint('SR116 GATTFP live ${r.$1} ${r.$2} h=${_h(r.$3)} '
            'props=${_h(r.$4)}');
      }
      // Match each expected row to an unused live row with the same
      // kind+uuid+handle (2a4d repeats, so match on handle too).
      final used = <int>{};
      final lines = <String>[];
      var ok = 0;
      for (final e in _v132Gatt) {
        final i = live.indexWhere(
            (l) => l.$1 == e.$1 && l.$2 == e.$2 && l.$3 == e.$3);
        final label = '${e.$1 == 'svc' ? 'SVC' : '  chr'} '
            '${e.$2.length > 8 ? e.$2.substring(0, 8) : e.$2} @${_h(e.$3)}';
        if (i >= 0 && !used.contains(i)) {
          used.add(i);
          final propsOk = e.$1 == 'svc' || live[i].$4 == e.$4;
          if (propsOk) ok++;
          lines.add('${propsOk ? '✓' : '≈'} $label'
              '${propsOk ? '' : ' props ${_h(live[i].$4)}≠${_h(e.$4)}'}');
        } else {
          final other = live.indexWhere((l) => l.$1 == e.$1 && l.$2 == e.$2);
          lines.add('✗ $label'
              '${other >= 0 ? ' (ring: ${_h(live[other].$3)})' : ' (missing)'}');
        }
      }
      final extra = [
        for (var i = 0; i < live.length; i++)
          if (!used.contains(i)) live[i],
      ];
      for (final x in extra) {
        lines.add('+ extra ${x.$1} ${x.$2} @${_h(x.$3)}');
      }
      final total = _v132Gatt.length;
      final verdict = ok == total && extra.isEmpty
          ? 'IDENTICAL to V132 ($ok/$total attributes, same handles + props).'
          : '$ok/$total match V132; ${extra.length} extra on ring.';
      gattCompareResult = '$verdict\n\n${lines.join('\n')}';
      debugPrint('SR116 GATTFP verdict: $verdict');
      for (final l in lines) {
        debugPrint('SR116 GATTFP $l');
      }
    } catch (e) {
      gattCompareResult = 'GATT read failed: $e';
      debugPrint('SR116 GATTFP error: $e');
    } finally {
      gattComparing = false;
      notifyListeners();
    }
  }

  // ------------------------------------------- Hermes voice (Kerv bridge)
  static const int hermesMaxClipSec = 30; // longer = a note/meeting, not a request
  static const Duration hermesMaxAge = Duration(minutes: 15);
  HermesStage hermesStage = HermesStage.idle;
  bool get hermesBusy =>
      hermesStage == HermesStage.uploading ||
      hermesStage == HermesStage.transcribing ||
      hermesStage == HermesStage.thinking;
  bool? hermesEnrolled;
  final List<HermesExchange> hermesHistory = []; // newest first, in memory
  String? hermesTranscript; // most recent
  String? hermesResponse; // most recent
  String? hermesError;

  Future<void> refreshHermesPairing() async {
    try {
      hermesEnrolled = await HermesBridge.instance.isEnrolled();
    } catch (_) {
      hermesEnrolled = false;
    }
    notifyListeners();
  }

  /// One-time pairing with the manually entered enrollment secret. Returns a
  /// user-facing message. The secret is passed straight through, never stored.
  Future<String> pairHermes(String secret) async {
    try {
      final r = await HermesBridge.instance.enroll(secret);
      await refreshHermesPairing();
      return r == 'already_enrolled'
          ? 'This device is already paired with Hermes.'
          : 'Paired with Hermes.';
    } on PlatformException catch (e) {
      await refreshHermesPairing();
      return e.message ?? 'Pairing failed.';
    }
  }

  Future<void> unpairHermes() async {
    try {
      await HermesBridge.instance.resetPairing();
    } catch (_) {}
    await refreshHermesPairing();
  }

  Future<String> hermesSelfTest() async {
    try {
      return await HermesBridge.instance.selfTest();
    } on PlatformException catch (e) {
      return e.message ?? 'Self-test failed.';
    }
  }

  /// Send a short, recent ring clip to Hermes and show/speak the reply. Live
  /// push-to-talk clips and clips that arrive by sync both qualify; long or
  /// stale clips are skipped. Only one request runs at a time (no duplicate
  /// submission while one is uploading/processing).
  void _askHermes(SR116Recording rec, {required bool live}) {
    if (!store.hermesEnabled || hermesEnrolled != true) return;
    if (rec.durationSec > hermesMaxClipSec || rec.durationSec < 0.6) return;
    if (!live && DateTime.now().difference(rec.recordedAt) > hermesMaxAge) {
      debugPrint('SR116 HERMES skip stale clip');
      return;
    }
    if (hermesBusy) {
      debugPrint('SR116 HERMES busy — clip not sent');
      return;
    }
    () async {
      hermesError = null;
      try {
        final (wavPath, tempWav) = await wavFor(rec);
        final HermesResult r;
        try {
          r = await HermesBridge.instance.ask(wavPath, onStage: (st) {
            hermesStage = st;
            notifyListeners();
          });
        } finally {
          if (tempWav) {
            try {
              await File(wavPath).delete();
            } catch (_) {}
          }
        }
        hermesTranscript = r.transcript;
        hermesResponse = r.response;
        hermesStage = HermesStage.complete;
        hermesHistory.insert(
            0, HermesExchange(DateTime.now(), r.transcript, r.response));
        if (hermesHistory.length > 20) hermesHistory.removeLast();
        store.markSentToHermes(rec.id);
        HermesBridge.instance.vibrate(const [0, 30, 90, 30]);
        debugPrint('SR116 HERMES complete');
        notifyListeners();
        if (r.response.isNotEmpty) await HermesBridge.instance.speak(r.response);
      } on PlatformException catch (e) {
        hermesStage = HermesStage.failed;
        hermesError = e.message ?? 'Request failed.';
        if (e.code == 'auth' || e.code == 'key_invalid') {
          await refreshHermesPairing();
        }
        debugPrint('SR116 HERMES failed (${e.code})');
        notifyListeners();
      } catch (e) {
        hermesStage = HermesStage.failed;
        hermesError = 'Request failed.';
        debugPrint('SR116 HERMES failed');
        notifyListeners();
      }
    }();
  }

  // ------------------------------------------------- SUOTA firmware flash
  bool flashing = false;
  double flashProgress = 0;
  String? flashStatus;
  SuotaImageInfo? flashImage;

  /// Firmware file pushed by adb (same folder the R13 flow used).
  Future<String> firmwarePath() async {
    final dir = await getExternalStorageDirectory();
    return '${dir?.path}/sr116_fw.bin';
  }

  /// Validate the staged firmware file without touching the ring.
  Future<SuotaImageInfo?> inspectFirmwareFile() async {
    try {
      final b = await SR116Suota.readFile(await firmwarePath());
      flashImage = validateSuotaImage(b);
      flashStatus = 'File: v${flashImage!.version}, ${b.length} B, '
          'CRC32 ${flashImage!.crcOk ? 'OK' : 'BAD'}, '
          'inner POT ${flashImage!.potOk ? 'OK' : 'missing'}';
    } catch (e) {
      flashImage = null;
      flashStatus = 'Firmware file problem: $e';
    }
    notifyListeners();
    return flashImage;
  }

  /// Flash the staged file over Dialog SUOTA, following LoraFit's procedure.
  /// Irreversible on success. Pauses all other ring traffic while running.
  Future<void> flashFirmware() async {
    if (flashing) return;
    final dev = _device;
    if (dev == null || !isConnected) {
      flashStatus = 'Connect the ring first.';
      notifyListeners();
      return;
    }
    await _setLinkFast(true);
    final img = await inspectFirmwareFile();
    if (img == null || !img.crcOk || !img.potOk) {
      flashStatus = 'Refusing to flash: ${flashStatus ?? 'invalid file'}';
      notifyListeners();
      return;
    }
    // LoraFit requires >= 50 % battery; read it fresh.
    try {
      for (final s in dev.servicesList) {
        for (final c in s.characteristics) {
          if (_short(c.uuid) == '2a19') {
            final v = await c.read();
            if (v.isNotEmpty) batteryPercent = v[0];
          }
        }
      }
    } catch (_) {}
    if ((batteryPercent ?? 0) < 50) {
      flashStatus = 'Battery ${batteryPercent ?? '?'}% — need at least 50% '
          '(charge the ring first).';
      notifyListeners();
      return;
    }

    flashing = true;
    flashProgress = 0;
    flashStatus = 'Preparing…';
    _autoSyncTimer?.cancel();
    _activityPollTimer?.cancel();
    _heartbeatTimer?.cancel();
    _set(SR116Status.syncing, 'Flashing firmware — keep the ring close');
    debugPrint('SR116 FLASH start: v${img.version} battery=$batteryPercent%');
    try {
      final file = await SR116Suota.readFile(await firmwarePath());
      final suota = SR116Suota(dev,
          log: (m) => debugPrint('SR116 FLASH $m'),
          onProgress: (f, stage) {
            flashProgress = f;
            flashStatus = '$stage (${(f * 100).toStringAsFixed(0)}%)';
            notifyListeners();
          });
      await suota.flash(file);
      flashStatus = 'Done — ring is rebooting. It should reconnect by itself.';
      debugPrint('SR116 FLASH success');
    } catch (e) {
      flashStatus = 'Flash FAILED: $e';
      debugPrint('SR116 FLASH failed: $e');
      // Resume normal operation if the link is still up.
      if (isConnected || status == SR116Status.syncing) _startAutoSync();
    } finally {
      flashing = false;
      if (status == SR116Status.syncing) {
        _set(SR116Status.connected, flashStatus);
      }
      notifyListeners();
    }
  }

  // ------------------------------------- history command probe (V132 RE)
  bool _probeActive = false;
  final List<SR116Packet> _probePkts = [];
  DateTime _probeLastAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool historyProbing = false;
  String? historyProbeResult;

  /// Read-only probe of the per-day history commands found in V132:
  /// 0x21 steps/day, 0x22 sleep, 0x23 unknown, 0x24 health (day 0..6, >6 =
  /// error) and 0x50 combined "hist50". Logs + saves every reply.
  Future<void> probeHistoryCommands() async {
    if (!isConnected || _write == null || historyProbing) {
      historyProbeResult = 'Connect the ring first.';
      notifyListeners();
      return;
    }
    historyProbing = true;
    historyProbeResult = null;
    notifyListeners();
    final probes = <(int, int)>[
      (0x22, 0), (0x22, 1), (0x22, 6), (0x22, 7),
      (0x24, 0), (0x24, 1),
      (0x21, 0), (0x21, 1),
      (0x23, 0), (0x23, 1),
      (0x50, 0),
    ];
    final lines = <String>[];
    final dir = await getApplicationDocumentsDirectory();
    String hx(List<int> d, [int n = 24]) => d
        .take(n)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(' ');
    for (final (cmd, day) in probes) {
      _probePkts.clear();
      _probeLastAt = DateTime.fromMillisecondsSinceEpoch(0);
      _probeActive = true;
      final start = DateTime.now();
      await _write34(sr116BuildPacket(cmd, data: [day]));
      while (DateTime.now().difference(start) < const Duration(seconds: 25)) {
        await Future.delayed(const Duration(milliseconds: 250));
        final got = _probeLastAt.millisecondsSinceEpoch > 0;
        if (got &&
            DateTime.now().difference(_probeLastAt) >
                const Duration(milliseconds: 2000)) {
          break;
        }
        if (!got &&
            DateTime.now().difference(start) > const Duration(seconds: 5)) {
          break;
        }
      }
      _probeActive = false;
      final byCmd = <int, List<SR116Packet>>{};
      for (final p in _probePkts) {
        byCmd.putIfAbsent(p.cmd, () => []).add(p);
      }
      final name = '0x${cmd.toRadixString(16)}[$day]';
      if (byCmd.isEmpty) {
        lines.add('$name: no reply');
      } else {
        final parts = <String>[];
        byCmd.forEach((c, ps) {
          final bytes = ps.fold<int>(0, (a, p) => a + p.data.length);
          parts.add('cmd 0x${c.toRadixString(16)} x${ps.length} ${bytes}B '
              'tot=${ps.last.total} first=[${hx(ps.first.data, 12)}]');
        });
        lines.add('$name: ${parts.join('; ')}');
      }
      // Save everything raw for offline decoding.
      final raw = StringBuffer();
      for (final p in _probePkts) {
        raw.writeln('${p.cmd.toRadixString(16)} ${p.total} ${p.current} '
            '${hx(p.data, 100000).replaceAll(' ', '')}');
      }
      try {
        await File('${dir.path}/sr116_probe_${cmd.toRadixString(16)}_$day.txt')
            .writeAsString(raw.toString());
      } catch (_) {}
      debugPrint('SR116 PROBE ${lines.last}');
      historyProbeResult = lines.join('\n');
      notifyListeners();
      await Future.delayed(const Duration(milliseconds: 600));
    }
    historyProbing = false;
    notifyListeners();
  }

  bool sensorProbing = false;
  String? sensorProbeResult;

  /// Asks the ring for skin temperature (cmd 0x14) and the BP/BS/HRV
  /// measurement modes (cmd 0x0F), as the vendor protocol class defines them,
  /// and reports everything that comes back besides the plain echo. Ring must
  /// be on a finger. Read-only apart from starting/stopping a measurement.
  Future<void> probeSensors() async {
    if (!isConnected || _write == null || sensorProbing || historyProbing) {
      sensorProbeResult = 'Connect the ring first.';
      notifyListeners();
      return;
    }
    sensorProbing = true;
    sensorProbeResult = 'Starting…';
    notifyListeners();
    String hx(List<int> d) =>
        d.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
    final probes = <(String, int, List<int>, List<int>)>[
      ('temperature', 0x14, [1], [0]),
      ('0x0f mode 1', 0x0F, [1, 1], [1, 0]),
      ('0x0f mode 2', 0x0F, [2, 1], [2, 0]),
      ('0x0f mode 3', 0x0F, [3, 1], [3, 0]),
    ];
    final lines = <String>[];
    for (final (name, cmd, on, off) in probes) {
      _probePkts.clear();
      _probeActive = true;
      sensorProbeResult = [...lines, '$name: measuring (25 s)…'].join('\n');
      notifyListeners();
      await _write34(sr116BuildPacket(cmd, data: on));
      await Future.delayed(const Duration(seconds: 25));
      await _write34(sr116BuildPacket(cmd, data: off));
      await Future.delayed(const Duration(milliseconds: 1500));
      _probeActive = false;
      // Drop the ring's echo of our own two commands; keep the rest.
      final seen = <String, int>{};
      for (final p in _probePkts) {
        final echo = p.cmd == cmd &&
            (hx(p.data) == hx(on) || hx(p.data) == hx(off));
        if (echo) continue;
        final k = '0x${p.cmd.toRadixString(16)} [${hx(p.data.take(20).toList())}]';
        seen[k] = (seen[k] ?? 0) + 1;
      }
      if (seen.isEmpty) {
        lines.add('$name: echo only (${_probePkts.length} pkts)');
      } else {
        lines.add('$name:');
        seen.entries.take(12).forEach(
            (e) => lines.add('  ${e.key}${e.value > 1 ? ' x${e.value}' : ''}'));
      }
      debugPrint('SR116 SENSORPROBE $name -> ${seen.isEmpty ? 'echo only' : seen}');
      sensorProbeResult = lines.join('\n');
      notifyListeners();
    }
    sensorProbing = false;
    notifyListeners();
  }

  // ------------------------------------------------------------ health
  Future<int?> measureHeartRate() async {
    if (!isConnected) {
      if (!await connect()) return null;
    }
    _set(SR116Status.measuring, 'Measuring heart rate (~60s)…');
    _hrCompleter = Completer<int>();
    await _write34(sr116BuildPacket(0x07));
    try {
      final hr = await _hrCompleter!.future.timeout(const Duration(seconds: 80));
      store.addHeartRate(hr);
      _set(SR116Status.connected, 'Heart rate: $hr bpm');
      return hr;
    } catch (_) {
      // Stop the measurement so the sensor's green LED doesn't keep running
      // (V132 keeps its measurement session open until told otherwise).
      try {
        await _write34(sr116BuildPacket(SR116Cmd.closeHeartRate));
      } catch (_) {}
      _set(SR116Status.connected, 'HR measurement timed out (sensor stopped).');
      return null;
    }
  }

  Future<int?> measureSpo2() async {
    if (!isConnected) {
      if (!await connect()) return null;
    }
    _set(SR116Status.measuring, 'Measuring blood oxygen (~60s)…');
    _spo2Completer = Completer<int>();
    await _write34(sr116BuildPacket(0x17, data: [1]));
    try {
      final v =
          await _spo2Completer!.future.timeout(const Duration(seconds: 80));
      store.addSpo2(v);
      _set(SR116Status.connected, 'Blood oxygen: $v%');
      return v;
    } catch (_) {
      try {
        await _write34(sr116BuildPacket(SR116Cmd.closeHeartRate));
      } catch (_) {}
      _set(SR116Status.connected,
          'SpO2 measurement timed out (sensor stopped).');
      return null;
    }
  }

  /// Full pull-to-refresh: activity + health history + sleep + recordings.
  Future<void> syncAll() async {
    if (!isConnected) {
      if (!await connect()) return;
    }
    await refreshActivity(quiet: true);
    await syncHealthHistory();
    await syncSleep();
    await syncRecordings();
    store.markSynced();
  }

  /// Push the wearer profile to the ring (setUserInfo 0x02) so it computes
  /// calories/distance from real body data. No-op until a profile is set.
  Future<void> sendUserProfile() async {
    if (_write == null || !store.hasProfile) return;
    await _write34(sr116SetUserInfo(
      gender: store.profileGender!,
      age: store.profileAge!,
      height: store.profileHeightCm!,
      weight: store.profileWeightKg!,
    ));
    debugPrint('SR116 setUserInfo: g=${store.profileGender} a=${store.profileAge}'
        ' h=${store.profileHeightCm} w=${store.profileWeightKg}');
    // Re-read activity so the new profile's numbers show immediately.
    await refreshActivity(quiet: true);
  }

  /// Fetch current-day steps/distance/calories (0x1D). [quiet] skips the status
  /// banner so it can run on a poll / tab-open without UI flicker.
  Future<void> refreshActivity({bool quiet = false}) async {
    if (!isConnected) {
      if (!await connect()) return;
    }
    if (!quiet) _set(SR116Status.measuring, 'Reading activity…');
    _activityCompleter = Completer<bool>();
    await _write34(sr116BuildPacket(SR116Cmd.stepInfo));
    try {
      await _activityCompleter!.future.timeout(const Duration(seconds: 8));
      if (!quiet) _set(SR116Status.connected, 'Activity updated.');
    } catch (_) {
      if (!quiet) _set(SR116Status.connected, 'No activity data.');
    }
  }

  // Pull the ring's stored sleep (0x22) + HR/health history (0x24) and dump the
  // raw bytes to files so we can decode the (not-decompilable) format from real
  // data — same empirical approach as the audio/steps.
  Future<void> syncSleep() async {
    if (_write == null) return;
    _sleepBuf.clear();
    // Ring keeps per-day history (day 0 = today .. 6, per V132); ask for every
    // day, oldest first. Empty days answer 0x2B at once, so this stays fast.
    for (var day = 6; day >= 0; day--) {
      _lastHistAt = DateTime.fromMillisecondsSinceEpoch(0);
      await _write34(sr116BuildPacket(SR116Cmd.sleepData, data: [day]));
      await _awaitHistIdle();
    }
    debugPrint('SR116 SLEEP(0x22) collected ${_sleepBuf.length}B (days 0-6)');
    await _saveRaw('sr116_sleep.raw', _sleepBuf);
    _parseSleep();
  }

  // Sleep record = 8 bytes: [4B LE ts (sec)][00 00][motion@6][b7]. Byte 6 is
  // really a per-5-min MOTION level (0 = stillest), not a true sleep stage —
  // ground-truthed against a real night (bed ~02:00, wake ~09:05, Regina).
  // We store the RAW motion byte here and let lastNightSegments() turn it into
  // Deep/Light/REM/Awake using motion + time-of-night (see sr116_insights.dart).
  void _parseSleep() {
    final b = _sleepBuf;
    final recs = <List<int>>[];
    for (var o = 0; o + 8 <= b.length; o += 8) {
      final ts = b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
      if (ts < store.ringHistCutoff) continue; // UTC-stamped (pre-switch)
      // Keep both bytes: low nibble = byte 6 (ring's stage class), next
      // nibble = byte 7 (ring's asleep flag: 0 asleep, 1 brief movement,
      // 2 awake). 0x100 marks records that carry the flag.
      recs.add([ts, (b[o + 6] & 0xf) | ((b[o + 7] & 0xf) << 4) | 0x100]);
    }
    recs.sort((x, y) => x[0].compareTo(y[0]));
    // Keep each 5-min record as its own segment (raw motion) so the staging
    // step can correlate it with per-5-min HR; lastNightSegments() merges after.
    final segs = <SleepSegment>[];
    for (final r in recs) {
      final start = sr116RingTime(r[0]);
      segs.add(SleepSegment(start, start.add(const Duration(minutes: 5)), r[1]));
    }
    if (segs.isNotEmpty) store.setSleep(segs);
  }

  // Health record = 14 bytes: [4B LE ts][00 00][HR@6][SpO2@7][...].
  void _parseHealthHistory() {
    final b = _healthBuf;
    final hr = <SR116Reading>[];
    final sp = <SR116Reading>[];
    for (var o = 0; o + 14 <= b.length; o += 14) {
      final ts = b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
      if (ts < store.ringHistCutoff) continue; // UTC-stamped (pre-switch)
      final at = sr116RingTime(ts);
      final h = b[o + 6], s = b[o + 7];
      if (h >= 30 && h <= 230) hr.add(SR116Reading(at, h));
      if (s >= 70 && s <= 100) sp.add(SR116Reading(at, s));
    }
    if (hr.isNotEmpty || sp.isNotEmpty) store.mergeReadings(hr, sp);
  }

  // Set the ring's clock: 6-byte LE seconds + a trailing 0. Sent as LOCAL
  // wall-clock seconds (epoch + tz offset) like LoraFit, so the ring's day
  // (floor(clock/86400), per V132 + live probe) rolls over at local midnight
  // instead of UTC midnight. Ring timestamps are decoded with sr116RingTime.
  Future<void> _setClock() async {
    if (_write == null) return;
    final secs = sr116RingNowSecs();
    if (store.ringHistCutoff == 0) {
      final utc = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      store.setRingHistCutoff(secs > utc ? secs : utc);
      debugPrint('SR116 ring clock -> LOCAL; ignoring ring history before '
          '${store.ringHistCutoff}');
    }
    final b = [for (var i = 0; i < 6; i++) (secs >> (i * 8)) & 0xff, 0];
    await _write34(sr116BuildPacket(SR116Cmd.setTime, data: b));
  }

  Future<void> syncHealthHistory() async {
    if (_write == null) return;
    _healthBuf.clear();
    for (var day = 6; day >= 0; day--) {
      _lastHistAt = DateTime.fromMillisecondsSinceEpoch(0);
      await _write34(sr116BuildPacket(SR116Cmd.healthRecord, data: [day]));
      await _awaitHistIdle();
    }
    debugPrint('SR116 HEALTH(0x24) collected ${_healthBuf.length}B (days 0-6)');
    await _saveRaw('sr116_health.raw', _healthBuf);
    _parseHealthHistory();
  }

  DateTime _histEmptyAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _awaitHistIdle() async {
    final start = DateTime.now();
    while (DateTime.now().difference(start) < const Duration(seconds: 25)) {
      await Future.delayed(const Duration(milliseconds: 300));
      if (_histEmptyAt.isAfter(start)) break; // ring said "no data that day"

      final got = _lastHistAt.millisecondsSinceEpoch > 0;
      if (got &&
          DateTime.now().difference(_lastHistAt) >
              const Duration(milliseconds: 2000)) {
        break;
      }
      if (!got && DateTime.now().difference(start) > const Duration(seconds: 6)) {
        break;
      }
    }
  }

  Future<void> _saveRaw(String name, List<int> bytes) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      await File('${dir.path}/$name').writeAsBytes(bytes);
      debugPrint('SR116 saved $name (${bytes.length}B)');
    } catch (e) {
      debugPrint('SR116 saveRaw $name failed: $e');
    }
  }

  @override
  void dispose() {
    _notifySub?.cancel();
    _ff14Sub?.cancel();
    _connSub?.cancel();
    super.dispose();
  }
}
