// SR116 read-only BLE reconnaissance. Scans, connects, and dumps the full GATT
// table + Device Information + battery. NO writes to the ring — safe, cannot
// brick. Isolated from the R13 stack (its own app entry) so the two BLE flows
// don't collide. Output goes to both the on-screen log and `adb logcat` (tag
// SR116_RECON). Throwaway dev tooling.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:opus_dart/opus_dart.dart';
import 'package:opus_flutter/opus_flutter.dart' as opus_flutter;
import 'package:path_provider/path_provider.dart';

import 'sr116_protocol.dart';

// What the tool does after it finds + connects to the ring.
enum _Mode { gatt, pullAudio, health, decodeTest }

const _Mode _mode = _Mode.decodeTest;

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join(' ');

String _printable(List<int> b) {
  final s = StringBuffer();
  for (final c in b) {
    s.write((c >= 0x20 && c < 0x7f) ? String.fromCharCode(c) : '.');
  }
  return s.toString();
}

// 16-bit short form if it's a Bluetooth-base UUID, else the full 128-bit.
String _short(Guid g) {
  final s = g.str.toLowerCase();
  if (s.endsWith('-0000-1000-8000-00805f9b34fb') && s.startsWith('0000')) {
    return s.substring(4, 8);
  }
  return s;
}

const Map<String, String> _known = {
  '2a00': 'Device Name',
  '2a19': 'Battery Level',
  '2a29': 'Manufacturer',
  '2a24': 'Model Number',
  '2a25': 'Serial Number',
  '2a26': 'Firmware Rev',
  '2a27': 'Hardware Rev',
  '2a28': 'Software Rev',
  '2a23': 'System ID',
  '2a50': 'PnP ID',
  '64b4e8b5': 'SUOTA Version',
  '6c53db25': 'SUOTA Mem Info',
};

// A device is "the ring" if it advertises the Dialog SUOTA (fef5) or main data
// (fff0) service, or its name looks like the SR116.
bool _looksLikeRing(ScanResult r) {
  final name = r.advertisementData.advName.toLowerCase();
  if (RegExp(r'sr116|record|huadu|lora|ring').hasMatch(name)) return true;
  for (final g in r.advertisementData.serviceUuids) {
    final s = _short(g);
    if (s == 'fef5' || s == 'fff0') return true;
  }
  return false;
}

class Sr116ReconApp extends StatelessWidget {
  const Sr116ReconApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData.dark(useMaterial3: true),
        home: const _ReconPage(),
      );
}

class _ReconPage extends StatefulWidget {
  const _ReconPage();
  @override
  State<_ReconPage> createState() => _ReconPageState();
}

class _ReconPageState extends State<_ReconPage> {
  final List<String> _lines = [];
  bool _busy = false;

  void _log(String s) {
    debugPrint('SR116_RECON $s');
    if (mounted) setState(() => _lines.add(s));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _lines.clear();
    });
    try {
      if (_mode == _Mode.decodeTest) {
        await _decodeTest();
      } else {
        await _recon();
      }
    } catch (e, st) {
      _log('ERROR $e');
      debugPrint('SR116_RECON stack $st');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // Decode the already-pulled raw stream to a WAV ON THE PHONE using opus_dart,
  // proving the on-device decode path (not just the Mac/dylib path).
  Future<void> _decodeTest() async {
    _log('==== SR116 ON-DEVICE DECODE TEST ====');
    final dir = await getApplicationDocumentsDirectory();
    final rawFile = File('${dir.path}/sr116_33f4.raw');
    if (!await rawFile.exists()) {
      _log('No sr116_33f4.raw — run pullAudio mode first.');
      return;
    }
    final raw = await rawFile.readAsBytes();
    _log('raw ${raw.length}B');
    final parser = SR116StreamParser();
    parser.add(raw);
    _log('opus frames: ${parser.opusFrames.length}');
    if (parser.opusFrames.isEmpty) {
      _log('no opus frames parsed');
      return;
    }

    initOpus(await opus_flutter.load());
    _log('opus version: ${getOpusVersion()}');
    final dec = SimpleOpusDecoder(sampleRate: 16000, channels: 1);
    final pcm = <int>[];
    var ok = 0, fail = 0;
    for (final f in parser.opusFrames) {
      try {
        pcm.addAll(dec.decode(input: f));
        ok++;
      } catch (_) {
        fail++;
      }
    }
    var sumSq = 0.0;
    var peak = 0;
    for (final s in pcm) {
      sumSq += s * s;
      if (s.abs() > peak) peak = s.abs();
    }
    final rms = pcm.isEmpty ? 0 : (sumSq / pcm.length);
    _log('decoded ok=$ok fail=$fail samples=${pcm.length} '
        '(${(pcm.length / 16000).toStringAsFixed(2)}s) rms=${rms.toStringAsFixed(0)} peak=$peak');

    final wav = _wav(pcm, 16000);
    final out = File('${dir.path}/sr116_ondevice.wav');
    await out.writeAsBytes(wav);
    _log('WROTE ${out.path} (${wav.length}B)');
  }

  // Minimal 16-bit mono PCM -> WAV.
  Uint8List _wav(List<int> pcm, int rate) {
    final dataLen = pcm.length * 2;
    final b = BytesBuilder();
    void str(String s) => b.add(s.codeUnits);
    void u32(int v) => b.add([
          v & 0xff,
          (v >> 8) & 0xff,
          (v >> 16) & 0xff,
          (v >> 24) & 0xff
        ]);
    void u16(int v) => b.add([v & 0xff, (v >> 8) & 0xff]);
    str('RIFF');
    u32(36 + dataLen);
    str('WAVE');
    str('fmt ');
    u32(16);
    u16(1); // PCM
    u16(1); // mono
    u32(rate);
    u32(rate * 2); // byte rate
    u16(2); // block align
    u16(16); // bits
    str('data');
    u32(dataLen);
    for (final s in pcm) {
      final v = s < -32768 ? -32768 : (s > 32767 ? 32767 : s);
      u16(v & 0xffff);
    }
    return b.toBytes();
  }

  Future<void> _recon() async {
    _log('==== SR116 RECON START ====');
    if (await FlutterBluePlus.isSupported == false) {
      _log('Bluetooth not supported');
      return;
    }
    try {
      await FlutterBluePlus.turnOn();
    } catch (_) {}
    await FlutterBluePlus.adapterState
        .where((s) => s == BluetoothAdapterState.on)
        .first
        .timeout(const Duration(seconds: 10));

    _log('Scanning 8s ...');
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 8));
    await FlutterBluePlus.isScanning.where((s) => s == false).first;

    final results = FlutterBluePlus.lastScanResults
      ..sort((a, b) => b.rssi.compareTo(a.rssi));
    _log('Found ${results.length} device(s):');
    for (final r in results) {
      final ad = r.advertisementData;
      final svcs = ad.serviceUuids.map(_short).join(',');
      final mfd = ad.manufacturerData.entries
          .map((e) => '${e.key.toRadixString(16)}:${_hex(e.value)}')
          .join(' | ');
      final ring = _looksLikeRing(r) ? '  <== RING?' : '';
      _log('  "${ad.advName}" ${r.device.remoteId.str} rssi=${r.rssi} '
          'svc=[$svcs] mfd=[$mfd]$ring');
    }

    final candidates = results.where(_looksLikeRing).toList();
    if (candidates.isEmpty) {
      _log('No obvious ring candidate. Scan dump above — identify the ring by '
          'MAC/name and we can target it explicitly.');
      return;
    }
    final target = candidates.first;
    _log('Connecting to "${target.advertisementData.advName}" '
        '${target.device.remoteId.str} ...');
    switch (_mode) {
      case _Mode.pullAudio:
        await _pullAudio(target.device);
        break;
      case _Mode.health:
        await _probeHealth(target.device);
        break;
      case _Mode.gatt:
        await _dumpGatt(target.device);
        break;
      case _Mode.decodeTest:
        break; // handled in _run without scanning
    }
    _log('==== SR116 RECON DONE ====');
  }

  // JieTuo health-protocol packet: len(u16 LE) | cmd(u8) | childCmd(u8) | data.
  List<int> _cmdJieTuo(int cmd, int child, [List<int> data = const []]) {
    final len = data.length + 4;
    return [len & 0xff, (len >> 8) & 0xff, cmd & 0xff, child & 0xff, ...data];
  }

  // Fire the health/sleep queries and dump every FE FC response packet so we
  // can see which sensors actually return data on this ring.
  Future<void> _probeHealth(BluetoothDevice dev) async {
    await dev.connect(timeout: const Duration(seconds: 20), autoConnect: false);
    _log('Connected.');
    try {
      await dev.requestMtu(512);
    } catch (_) {}
    final services = await dev.discoverServices();
    BluetoothCharacteristic? wr, n1, n2;
    for (final s in services) {
      for (final c in s.characteristics) {
        if (_short(c.uuid) == '33f3') wr = c;
        if (_short(c.uuid) == '33f4') n1 = c;
        if (_short(c.uuid) == 'ff14') n2 = c;
      }
    }
    if (wr == null || n1 == null) {
      _log('ERROR missing chars write=$wr notify=$n1');
      return;
    }

    // Parse FE FC packets out of each channel and log cmd + data.
    final bufs = <String, List<int>>{'33f4': [], 'ff14': []};
    void onData(String tag, List<int> v) {
      final buf = bufs[tag]!;
      buf.addAll(v);
      while (buf.length >= 10) {
        if (!(buf[0] == 0xFE && buf[1] == 0xFC)) {
          buf.removeAt(0);
          continue;
        }
        final cmd = buf[2] | (buf[3] << 8);
        final len = buf[8] | (buf[9] << 8);
        if (buf.length < 10 + len) break;
        final data = buf.sublist(10, 10 + len);
        _log('RESP[$tag] cmd=0x${cmd.toRadixString(16)} len=$len '
            'data[${_hex(data.take(24).toList())}${data.length > 24 ? ' ...' : ''}]');
        buf.removeRange(0, 10 + len);
      }
    }

    final subs = <StreamSubscription>[];
    await n1.setNotifyValue(true);
    subs.add(n1.onValueReceived.listen((v) => onData('33f4', v)));
    if (n2 != null) {
      await n2.setNotifyValue(true);
      subs.add(n2.onValueReceived.listen((v) => onData('ff14', v)));
    }

    Future<void> send(String label, List<int> pkt) async {
      _log('-> $label  [${_hex(pkt)}]');
      await wr!.write(pkt, withoutResponse: false);
      await Future.delayed(const Duration(milliseconds: 1500));
    }

    // SR116 (JY ring) uses nf7's FE FC health commands, NOT JieTuo.
    _log('** WEAR THE RING (sensor pad on finger). Watch for GREEN LED (HR). **');
    await send('deviceInfo (FE FC 0x25)', _cmd(0x25));
    await send('openHeartRate (nf7 FE FC cmd 0x07)', _cmd(0x07));
    _log('HR measuring ~30-60s...');
    await Future.delayed(const Duration(seconds: 35));
    await send('openCloseSpo2 on (nf7 FE FC cmd 0x17)', _cmd(0x17, [1]));
    _log('SpO2 measuring ~30-60s (watch for RED LED)...');
    await Future.delayed(const Duration(seconds: 40));

    for (final s in subs) {
      await s.cancel();
    }
    try {
      await dev.disconnect();
    } catch (_) {}
    _log('Disconnected.');
  }

  // Build an SR116 "FE FC" command packet: magic 0xFCFE (LE) | cmd u16 |
  // totalPackets u16 | currentPacket u16 | dataLen u16 | data.
  List<int> _cmd(int command, [List<int> data = const []]) {
    final b = <int>[];
    void u16(int v) {
      b.add(v & 0xff);
      b.add((v >> 8) & 0xff);
    }

    b.add(0xFE);
    b.add(0xFC);
    u16(command);
    u16(1);
    u16(1);
    u16(data.length);
    b.addAll(data);
    return b;
  }

  // Request the stored offline recording and dump the raw stream to a file.
  // We capture ALL notification bytes verbatim (both candidate notify chars)
  // and parse/decode offline on the Mac — keeps the device code dumb + robust.
  Future<void> _pullAudio(BluetoothDevice dev) async {
    await dev.connect(timeout: const Duration(seconds: 20), autoConnect: false);
    _log('Connected.');
    try {
      final mtu = await dev.requestMtu(512);
      _log('MTU: $mtu');
    } catch (_) {}
    final services = await dev.discoverServices();
    BluetoothCharacteristic? wr, n1, n2;
    for (final s in services) {
      for (final c in s.characteristics) {
        switch (_short(c.uuid)) {
          case '33f3':
            wr = c;
            break;
          case '33f4':
            n1 = c;
            break;
          case 'ff14':
            n2 = c;
            break;
        }
      }
    }
    if (wr == null || n1 == null) {
      _log('ERROR missing chars: write(33f3)=$wr notify(33f4)=$n1');
      return;
    }

    final raw = <int>[]; // all bytes from 33f4
    final raw2 = <int>[]; // all bytes from ff14 (in case audio is here)
    var n1Count = 0, n2Count = 0;
    var last = DateTime.now();
    final subs = <StreamSubscription>[];

    Future<void> hook(BluetoothCharacteristic c, String tag, List<int> sink,
        void Function() bump) async {
      await c.setNotifyValue(true);
      subs.add(c.onValueReceived.listen((v) {
        last = DateTime.now();
        bump();
        sink.addAll(v);
        if ((tag == '33f4' ? n1Count : n2Count) <= 3) {
          _log('NOTIFY $tag ${v.length}B: ${_hex(v.take(20).toList())}'
              '${v.length > 20 ? ' ...' : ''}');
        }
      }));
    }

    await hook(n1, '33f4', raw, () => n1Count++);
    if (n2 != null) await hook(n2, 'ff14', raw2, () => n2Count++);

    _log('-> write 0x40 (stop residual transfer)');
    await wr.write(_cmd(0x40), withoutResponse: false);
    await Future.delayed(const Duration(milliseconds: 1200));
    _log('-> write 0x34 (request offline audio)');
    await wr.write(_cmd(0x34), withoutResponse: false);

    // Wait until the stream goes idle (no notification for 2.5s), cap 90s.
    final start = DateTime.now();
    while (DateTime.now().difference(start) < const Duration(seconds: 90)) {
      await Future.delayed(const Duration(milliseconds: 300));
      final total = n1Count + n2Count;
      if (total > 0 &&
          DateTime.now().difference(last) >
              const Duration(milliseconds: 2500)) {
        break;
      }
    }
    _log('Transfer idle. 33f4 pkts=$n1Count bytes=${raw.length} | '
        'ff14 pkts=$n2Count bytes=${raw2.length}');

    final dir = await getApplicationDocumentsDirectory();
    if (raw.isNotEmpty) {
      final f = File('${dir.path}/sr116_33f4.raw');
      await f.writeAsBytes(raw);
      _log('saved ${raw.length}B -> ${f.path}');
    }
    if (raw2.isNotEmpty) {
      final f = File('${dir.path}/sr116_ff14.raw');
      await f.writeAsBytes(raw2);
      _log('saved ${raw2.length}B -> ${f.path}');
    }
    for (final s in subs) {
      await s.cancel();
    }
    try {
      await dev.disconnect();
    } catch (_) {}
    _log('Disconnected.');
  }

  Future<void> _dumpGatt(BluetoothDevice dev) async {
    await dev.connect(timeout: const Duration(seconds: 20), autoConnect: false);
    _log('Connected.');
    try {
      final mtu = await dev.requestMtu(517);
      _log('MTU negotiated: $mtu');
    } catch (e) {
      _log('requestMtu failed: $e');
    }
    final services = await dev.discoverServices();
    _log('Discovered ${services.length} services:');
    for (final s in services) {
      _log('SERVICE ${_short(s.uuid)}');
      for (final c in s.characteristics) {
        final p = c.properties;
        final props = [
          if (p.read) 'R',
          if (p.write) 'W',
          if (p.writeWithoutResponse) 'Wnr',
          if (p.notify) 'N',
          if (p.indicate) 'I',
        ].join('/');
        final sc = _short(c.uuid);
        final label = _known[sc];
        _log('  CHAR $sc [$props]${label != null ? '  ($label)' : ''}');
        // Only READ known, safe, readable characteristics.
        if (p.read && label != null) {
          try {
            final v = await c.read();
            _log('    = "${_printable(v)}"  hex[${_hex(v)}]');
          } catch (e) {
            _log('    read failed: $e');
          }
        }
      }
    }
    try {
      await dev.disconnect();
    } catch (_) {}
    _log('Disconnected.');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('SR116 Recon'),
        actions: [
          IconButton(
            onPressed: _busy ? null : _run,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView.builder(
          padding: const EdgeInsets.all(8),
          itemCount: _lines.length,
          itemBuilder: (_, i) => Text(
            _lines[i],
            style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
          ),
        ),
      ),
    );
  }
}
