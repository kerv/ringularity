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

  /// Flash the ring's green LED [times] times (the SR116 has no motor, so this
  /// is the only user-facing feedback channel — connect, sync-done, find-ring).
  Future<void> blinkLed([int times = 1]) async {
    try {
      await _write34(sr116BlinkLed(times));
    } catch (_) {}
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
  bool _pttActive = false;
  bool get isPushToTalkRecording => _pttActive;
  final Map<int, int> _pttCmdCounts = {}; // packets seen per cmd during a hold

  /// Hold = controlAudioMode(1) (live stream), release = controlAudioMode(0),
  /// then decode + save whatever frames arrived. Logs every packet type seen
  /// during the hold so we can tell how (or whether) live audio is delivered.
  Future<void> _handlePtt(bool down) async {
    if (down) {
      if (_pttActive) return;
      _pttActive = true;
      _pttCmdCounts.clear();
      _parser.reset();
      _set(SR116Status.syncing, '● Recording (holding)…');
      debugPrint('SR116 PTT DOWN -> controlAudioMode(1)');
      try {
        await _write34(sr116ControlAudioMode(1));
      } catch (e) {
        debugPrint('SR116 PTT start write failed: $e');
      }
    } else {
      if (!_pttActive) return;
      debugPrint('SR116 PTT UP -> controlAudioMode(0); frames='
          '${_parser.opusFrames.length} cmds=$_pttCmdCounts');
      try {
        await _write34(sr116ControlAudioMode(0));
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 800)); // trailing frames
      final frames = List<Uint8List>.from(_parser.opusFrames);
      final ts = _parser.firstAudioTimestamp;
      _pttActive = false;
      debugPrint('SR116 PTT done: ${frames.length} frames, cmds=$_pttCmdCounts');
      if (frames.isNotEmpty) {
        await _decodeAndSave(frames, ts);
        await blinkLed(2);
        _set(SR116Status.connected,
            'Saved push-to-talk clip (${(frames.length * 0.02).toStringAsFixed(1)}s).');
      } else {
        _set(SR116Status.connected, 'Push-to-talk: no live audio received.');
      }
    }
  }

  bool get isConnected =>
      status == SR116Status.connected ||
      status == SR116Status.syncing ||
      status == SR116Status.measuring;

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
    if (isConnected) return true;
    if (!store.isPaired) {
      _set(SR116Status.idle, 'No ring paired — Settings → Pair a ring.');
      return false;
    }
    if (_connecting) return false;
    _connecting = true;
    try {
      return await _connectInner();
    } finally {
      _connecting = false;
    }
  }

  Future<bool> _connectInner() async {
    _set(SR116Status.scanning, 'Looking for ${store.pairedRingName ?? 'your ring'}…');
    try {
      await FlutterBluePlus.turnOn();
    } catch (_) {}
    try {
      await FlutterBluePlus.adapterState
          .where((s) => s == BluetoothAdapterState.on)
          .first
          .timeout(const Duration(seconds: 8));
    } catch (_) {}

    ScanResult? found;
    final sub = FlutterBluePlus.onScanResults.listen((results) {
      for (final r in results) {
        final n = r.advertisementData.advName;
        final isRing = n.toUpperCase().startsWith('SR116') ||
            r.advertisementData.serviceUuids.any((g) => _short(g) == 'fef5');
        // Match the paired ring by address OR by name. BLE rings often rotate
        // their advertised address, which breaks an address-only match even
        // though the ring is right there — the name (SR116-xxxx) is stable and
        // unique per ring, so fall back to it.
        final mine = r.device.remoteId.str == store.pairedRingId ||
            (store.pairedRingName != null &&
                n.isNotEmpty &&
                n == store.pairedRingName);
        if (isRing) {
          debugPrint('SR116 scan saw: name="$n" id=${r.device.remoteId.str} '
              'rssi=${r.rssi} svcs=${r.advertisementData.serviceUuids.map(_short).join(",")} mine=$mine');
          // Prefer the exact paired ring, but fall back to any SR116 device —
          // the user has one ring, and the advertised address can rotate so an
          // exact match alone makes it undiscoverable.
          if (mine) {
            found = r;
          } else {
            found ??= r;
          }
        }
      }
    });
    await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 10),
        androidScanMode: AndroidScanMode.lowLatency);
    final start = DateTime.now();
    while (found == null &&
        DateTime.now().difference(start) < const Duration(seconds: 11)) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    await FlutterBluePlus.stopScan();
    await sub.cancel();

    if (found == null) {
      _set(SR116Status.idle,
          '${store.pairedRingName ?? 'Ring'} not found. Wake it and retry.');
      return false;
    }

    final dev = found!.device;
    deviceName = found!.advertisementData.advName;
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
                if (v.isNotEmpty) batteryPercent = v[0];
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
      return true;
    } catch (e) {
      _set(SR116Status.idle, 'Connect failed: $e');
      return false;
    }
  }

  bool _autoConnect = false;
  Timer? _reconnectTimer;
  Timer? _autoSyncTimer;
  Timer? _activityPollTimer;
  Timer? _heartbeatTimer;

  // Pull new offline recordings automatically: once shortly after connecting,
  // then periodically — so a 4-tap voice note appears without a manual sync.
  void _startAutoSync() {
    _autoSyncTimer?.cancel();
    Future.delayed(const Duration(seconds: 2), () async {
      if (_write == null) return;
      await refreshActivity(quiet: true); // load today's steps on connect
      await syncRecordings();
      await syncSleep();
      await syncHealthHistory();
      store.markSynced();
    });
    _autoSyncTimer = Timer.periodic(const Duration(seconds: 120), (_) {
      if (status == SR116Status.connected) syncRecordings();
    });
    // Keep the BLE link alive: the ring drops idle connections, so send the
    // app-heartbeat (0x3E) it expects every 25s while connected.
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 25), (_) async {
      if (_write == null) return;
      try {
        await _write34(sr116AppHeartbeat());
      } catch (_) {}
    });
    // Poll steps more often so the count visibly tracks movement.
    _activityPollTimer?.cancel();
    _activityPollTimer = Timer.periodic(const Duration(seconds: 45), (_) {
      if (status == SR116Status.connected) refreshActivity(quiet: true);
    });
  }

  /// Keep the ring connected like the R13 (auto-reconnect on drop).
  bool _connecting = false;

  static const _bgChannel = MethodChannel('ringularity/bgsync');

  /// Start/stop the Android foreground service that keeps this process alive in
  /// the background so the sync loop keeps running with the app backgrounded.
  Future<void> applyBackgroundSync() async {
    try {
      final on = store.backgroundSync && store.isPaired;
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
    // Sparse re-attempts: Android downgrades/throttles apps that scan too often,
    // which silently returns empty scan results. 90s keeps us well under the
    // limit; the user's Sync/Connect button scans immediately when they want it.
    _reconnectTimer = Timer.periodic(const Duration(seconds: 90), (_) {
      _tryAutoConnect();
    });
  }

  Future<void> _tryAutoConnect() async {
    if (!_autoConnect || isConnected || _connecting) return;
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
    _connSub?.cancel();
    _autoSyncTimer?.cancel();
    _activityPollTimer?.cancel();
    _heartbeatTimer?.cancel();
    _device = null;
    _write = null;
    _notify = null;
    _set(SR116Status.idle, 'Disconnected');
    if (_autoConnect) {
      _reconnectTimer?.cancel();
      _reconnectTimer = Timer(const Duration(seconds: 4), () {
        if (_autoConnect && !isConnected) connect();
      });
    }
  }

  Future<void> disconnect() async {
    try {
      await _device?.disconnect();
    } catch (_) {}
    _onDisconnected();
  }

  // ---------------------------------------------------------------- notify
  void _onNotify(List<int> value) {
    final packets = _parser.add(value);
    for (final p in packets) {
      // During a push-to-talk hold, tally every packet type and dump the first
      // of each so we can see how live audio is delivered.
      if (_pttActive && p.cmd != 0x28) {
        final n = (_pttCmdCounts[p.cmd] ?? 0) + 1;
        _pttCmdCounts[p.cmd] = n;
        if (n == 1) {
          final head = p.data.take(24).map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
          debugPrint('SR116 PTT first cmd=0x${p.cmd.toRadixString(16)} '
              'tot=${p.total} cur=${p.current} len=${p.data.length} [$head]');
        }
      }
      // Log every non-audio packet so we can spot gesture/press-hold events.
      if (p.cmd != SR116Cmd.getOfflineAudio) {
        debugPrint('SR116 pkt cmd=0x${p.cmd.toRadixString(16)} '
            'tot=${p.total} cur=${p.current} '
            'data=[${p.data.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ')}]');
      }
      switch (p.cmd) {
        case SR116Cmd.getOfflineAudio: // 0x34 — audio frames (parser collected)
          _lastAudioAt = DateTime.now();
          break;
        case 0x28: // press-and-hold gesture: [01]=down/start, [02]=up/release
          if (p.data.isNotEmpty && (p.data[0] == 1 || p.data[0] == 2)) {
            final down = p.data[0] == 1;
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
            isRecording = p.data[0] == 0x50;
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
            }
          }
          break;
        case 0x18: // SpO2 result
          if (p.data.isNotEmpty) {
            final v = p.data.last;
            if (v > 0 && !(_spo2Completer?.isCompleted ?? true)) {
              _spo2Completer!.complete(v);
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
    final r = _writeChain.then((_) => _doWrite(pkt));
    _writeChain = r.then((_) {}, onError: (_) {});
    return r;
  }

  Future<void> _doWrite(List<int> pkt) async {
    final c = _write;
    if (c == null) return;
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
  Future<SR116Recording?> syncRecordings() async {
    if (_pttActive) return null; // don't reset the parser mid push-to-talk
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

    // Nothing stored — don't sit through the long transfer wait.
    if (fileCount == 0) {
      _set(SR116Status.connected, 'No recordings on the ring.');
      return null;
    }

    SR116Recording? last;
    var saved = 0;
    int? prevSig;
    final maxIter = (fileCount != null && fileCount > 0) ? fileCount : 20;

    for (var iter = 0; iter < maxIter; iter++) {
      final frames = await _pullOneFile();
      if (frames.isEmpty) break; // nothing (more) on the ring
      final sig = _sigOf(frames);
      if (prevSig != null && sig == prevSig) break; // clear didn't advance
      prevSig = sig;

      last = await _decodeAndSave(frames, _parser.firstAudioTimestamp);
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

  /// Request one offline file and collect its Opus frames until idle.
  Future<List<Uint8List>> _pullOneFile() async {
    _parser.reset();
    _lastAudioAt = DateTime.fromMillisecondsSinceEpoch(0);
    await _write34(sr116StopTransfer());
    await Future.delayed(const Duration(milliseconds: 1200));
    await _write34(sr116RequestOfflineAudio());
    final start = DateTime.now();
    while (DateTime.now().difference(start) < const Duration(seconds: 120)) {
      await Future.delayed(const Duration(milliseconds: 300));
      final n = _parser.opusFrames.length;
      // Transfer finished (idle after receiving data).
      if (n > 0 &&
          DateTime.now().difference(_lastAudioAt) >
              const Duration(milliseconds: 2500)) {
        break;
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

  Future<SR116Recording> _decodeAndSave(
      List<Uint8List> frames, int? tsRaw) async {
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
    final path = '${dir.path}/rec_$id.wav';
    await File(path).writeAsBytes(wav);
    // Use the ring's embedded record-time (6-byte ts, seconds or ms), not now.
    final recordedAt = (tsRaw != null && tsRaw > 0)
        ? (tsRaw > 100000000000
            ? DateTime.fromMillisecondsSinceEpoch(tsRaw)
            : DateTime.fromMillisecondsSinceEpoch(tsRaw * 1000))
        : DateTime.now();
    final rec = SR116Recording(
      id: id,
      recordedAt: recordedAt,
      durationSec: pcm.length / 16000.0,
      wavPath: path,
    );
    store.addRecording(rec);
    // Auto-transcribe in the background (serialized by the transcriber queue);
    // the transcript appears on the card when done.
    if (store.autoTranscribe) {
      SR116Transcriber.instance
          .transcribeWav(rec.wavPath)
          .then((text) => store.setTranscript(rec.id, text, 'auto'))
          .catchError((_) {});
    }
    return rec;
  }

  /// Enable/disable the ring's built-in auto heart-rate (all day, every
  /// [intervalMin] minutes) — like the R13's periodic HR.
  /// Toggle auto heart-rate. Settable any time: the preference is stored now and
  /// pushed to the ring the next time it connects (this ring disconnects when
  /// idle, so settings can't require a live link).
  Future<void> setAutoHeartRate(bool enable, {int intervalMin = 5}) async {
    store.autoHr = enable;
    store.save();
    if (isConnected) {
      await _sendAutoHr();
      _set(SR116Status.connected,
          enable ? 'Auto heart rate on (every ${intervalMin}m).' : 'Auto heart rate off.');
    }
  }

  Future<void> _sendAutoHr() async {
    if (_write == null) return;
    try {
      await _write34(sr116BuildPacket(SR116Cmd.setAutoHr,
          data: [0, 0, 23, 59, store.autoHr ? 1 : 0, 5]));
    } catch (_) {}
  }

  /// Push the stored ring settings (step goal, clock format, wear-hand +
  /// brightness). Called on connect and whenever one changes while connected.
  Future<void> _applyRingSettings() async {
    if (_write == null) return;
    await _write34(sr116SetSportTarget(store.stepGoal));
    await _write34(sr116SetTimeFormat(store.is24h));
    await _write34(sr116SetAuxFunction(
        wearHand: store.wearHand, brightness: store.ledBrightness));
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

  Future<void> setWearHand(int hand) async {
    store.setWearHand(hand);
    if (isConnected) {
      await _write34(sr116SetAuxFunction(
          wearHand: store.wearHand, brightness: store.ledBrightness));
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
      _set(SR116Status.connected, 'HR measurement timed out.');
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
      _set(SR116Status.connected, 'SpO2 measurement timed out.');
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
    _lastHistAt = DateTime.fromMillisecondsSinceEpoch(0);
    await _write34(sr116BuildPacket(SR116Cmd.sleepData, data: [0]));
    await _awaitHistIdle();
    debugPrint('SR116 SLEEP(0x22) collected ${_sleepBuf.length}B');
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
      recs.add([ts, b[o + 6]]); // raw motion level
    }
    recs.sort((x, y) => x[0].compareTo(y[0]));
    // Keep each 5-min record as its own segment (raw motion) so the staging
    // step can correlate it with per-5-min HR; lastNightSegments() merges after.
    final segs = <SleepSegment>[];
    for (final r in recs) {
      final start = DateTime.fromMillisecondsSinceEpoch(r[0] * 1000);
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
      final at = DateTime.fromMillisecondsSinceEpoch(ts * 1000);
      final h = b[o + 6], s = b[o + 7];
      if (h >= 30 && h <= 230) hr.add(SR116Reading(at, h));
      if (s >= 70 && s <= 100) sp.add(SR116Reading(at, s));
    }
    if (hr.isNotEmpty || sp.isNotEmpty) store.mergeReadings(hr, sp);
  }

  // Set the ring's clock (its date was ~7 months off) so new data is stamped
  // correctly. 6-byte LE unix seconds + a trailing 0.
  Future<void> _setClock() async {
    if (_write == null) return;
    final secs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final b = [for (var i = 0; i < 6; i++) (secs >> (i * 8)) & 0xff, 0];
    await _write34(sr116BuildPacket(SR116Cmd.setTime, data: b));
  }

  Future<void> syncHealthHistory() async {
    if (_write == null) return;
    _healthBuf.clear();
    _lastHistAt = DateTime.fromMillisecondsSinceEpoch(0);
    await _write34(sr116BuildPacket(SR116Cmd.healthRecord, data: [0]));
    await _awaitHistIdle();
    debugPrint('SR116 HEALTH(0x24) collected ${_healthBuf.length}B');
    await _saveRaw('sr116_health.raw', _healthBuf);
    _parseHealthHistory();
  }

  Future<void> _awaitHistIdle() async {
    final start = DateTime.now();
    while (DateTime.now().difference(start) < const Duration(seconds: 25)) {
      await Future.delayed(const Duration(milliseconds: 300));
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
    _connSub?.cancel();
    super.dispose();
  }
}
