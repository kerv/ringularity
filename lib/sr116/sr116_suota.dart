// Dialog SUOTA firmware flasher for the SR116 (Bluetrum AB202x emulating
// Dialog SUOTA on service fef5).
//
// Mirrors the procedure of the official Dialog `com.dialog.otacore` library as
// bundled in the vendor app LoraFit (and the same defaults in the sibling
// jyring/jyoupro apps):
//   1. enable SERV_STATUS notifications
//   2. MEM_DEV  <- (19 << 24) | bank 0 = 0x13000000      -> wait status 0x10
//   3. GPIO_MAP <- (miso<<24)|(mosi<<16)|(cs<<8)|sck = 0x05060300
//   4. PATCH_LEN <- 240 (u16)   (re-written before a shorter last block)
//   5. PATCH_DATA <- block in chunks, write-without-response, one at a time
//                                                         -> wait status 0x02
//   6. MEM_DEV  <- 0xFE000000 (end of transfer)           -> wait status 0x02
//   7. MEM_DEV  <- 0xFD000000 (reboot)
// The whole file is sent as-is (including the 64-byte "pa" header) with one
// extra byte appended: the XOR of every file byte (OtaFile.calculateCrc).
// All values little-endian. 30 s timeout per wait; any other status aborts.

import 'dart:async';
import 'dart:typed_data';
import 'dart:io';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

class SuotaUuids {
  static const service = '0000fef5-0000-1000-8000-00805f9b34fb';
  static const servStatus = '5f78df94-798c-46f5-990a-b3eb6a065c88';
  static const memDev = '8082caa8-41a6-4021-91c6-56f9b954cc34';
  static const gpioMap = '724249f0-5ec3-4b5f-8804-42345af08651';
  static const memInfo = '6c53db25-47a1-45fe-a022-7c92fb334fd4';
  static const patchLen = '9d84b9a3-000c-49d8-9183-855b673fda31';
  static const patchData = '457871e8-d516-4ca1-9116-57d0b17b9cb2';
  static const patchDataCharSize = '42c3dfdd-77be-4d9c-8454-8f875267fb3b';
  static const mtu = 'b7de1eea-823d-43bb-a3af-c4903dfce23c';
}

/// SERV_STATUS codes handled by the Dialog library.
const Map<int, String> suotaStatusNames = {
  0x01: 'SPOTA started (wrong protocol)',
  0x02: 'OK',
  0x03: 'forced exit',
  0x04: 'patch data CRC mismatch',
  0x05: 'patch length mismatch',
  0x06: 'external memory write failed',
  0x07: 'not enough internal memory',
  0x08: 'invalid memory device',
  0x09: 'application error',
  0x10: 'image started',
  0x11: 'invalid image bank',
  0x12: 'invalid image header',
  0x13: 'invalid image size',
  0x14: 'invalid product header',
  0x15: 'same image',
  0x16: 'external memory read failed',
};

class SuotaException implements Exception {
  SuotaException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Result of validating a SUOTA "pa" image (same checks Upmee's
/// validateAb202xSuotaFirmware describes: header magic, payload size, CRC32,
/// inner POT\0 container).
class SuotaImageInfo {
  SuotaImageInfo(this.version, this.payloadSize, this.crcOk, this.potOk);
  final String version;
  final int payloadSize;
  final bool crcOk;
  final bool potOk;
}

SuotaImageInfo validateSuotaImage(Uint8List b) {
  if (b.length < 0x100 || b[0] != 0x70 || b[1] != 0x61) {
    throw SuotaException('Not a SUOTA image (missing "pa" header)');
  }
  int u32(int o) => b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
  final payloadSize = u32(4);
  final storedCrc = u32(8);
  if (payloadSize != b.length - 64) {
    throw SuotaException(
        'Payload size $payloadSize does not match file (${b.length - 64})');
  }
  final crc = _crc32(b, 64, b.length);
  final verEnd = b.indexOf(0, 12);
  final version = String.fromCharCodes(
      b.sublist(12, (verEnd < 0 || verEnd > 28) ? 28 : verEnd));
  final pot = b.length > 0x84 &&
      b[0x80] == 0x50 && b[0x81] == 0x4F && b[0x82] == 0x54 && b[0x83] == 0;
  return SuotaImageInfo(version, payloadSize, crc == storedCrc, pot);
}

int _crc32(Uint8List b, int start, int end) {
  var crc = 0xFFFFFFFF;
  for (var i = start; i < end; i++) {
    crc ^= b[i];
    for (var k = 0; k < 8; k++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

class SR116Suota {
  SR116Suota(this.device, {this.log, this.onProgress});

  final BluetoothDevice device;
  final void Function(String)? log;
  final void Function(double fraction, String stage)? onProgress;

  // LoraFit / OtaTransferConfig.spi() defaults.
  static const int memTypeSpi = 19;
  static const int imageBank = 0;
  static const int blockSize = 240;
  static const int misoGpio = 5, mosiGpio = 6, csGpio = 3, sckGpio = 0;
  static const Duration waitTimeout = Duration(seconds: 30);

  final _statusQueue = StreamController<int>.broadcast();
  StreamSubscription<List<int>>? _statusSub;

  void _log(String m) => log?.call(m);

  static Uint8List _u32(int v) => Uint8List.fromList(
      [v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, (v >> 24) & 0xff]);
  static Uint8List _u16(int v) => Uint8List.fromList([v & 0xff, (v >> 8) & 0xff]);

  BluetoothCharacteristic _char(BluetoothService s, String uuid) {
    for (final c in s.characteristics) {
      if (c.uuid.str128.toLowerCase() == uuid) return c;
    }
    throw SuotaException('SUOTA characteristic $uuid missing');
  }

  Future<int> _waitStatus(Set<int> want, String what) async {
    try {
      final v = await _statusQueue.stream.first.timeout(waitTimeout);
      if (want.contains(v)) return v;
      throw SuotaException(
          '$what: ring reported 0x${v.toRadixString(16)} '
          '(${suotaStatusNames[v] ?? 'unknown'})');
    } on TimeoutException {
      throw SuotaException('$what: no status from ring within 30 s');
    }
  }

  /// Write with up to 3 retries 150 ms apart (Dialog library behaviour).
  Future<void> _write(BluetoothCharacteristic c, List<int> v,
      {bool noResponse = false}) async {
    for (var attempt = 0;; attempt++) {
      try {
        await c.write(v, withoutResponse: noResponse, timeout: 15);
        return;
      } catch (e) {
        if (attempt >= 3) rethrow;
        await Future.delayed(const Duration(milliseconds: 150));
      }
    }
  }

  /// Flash [file] (raw .bin as distributed). Throws [SuotaException] on any
  /// failure. Returns normally after the reboot command was sent.
  Future<void> flash(Uint8List file) async {
    // Payload = file + XOR of every byte.
    var xor = 0;
    for (final b in file) {
      xor ^= b;
    }
    final data = Uint8List(file.length + 1)
      ..setRange(0, file.length, file)
      ..[file.length] = xor;
    _log('SUOTA payload ${data.length} B (xor 0x${xor.toRadixString(16)})');

    final services = device.servicesList.isNotEmpty
        ? device.servicesList
        : await device.discoverServices();
    final svc = services.firstWhere(
        (s) => s.uuid.str128.toLowerCase() == SuotaUuids.service,
        orElse: () => throw SuotaException('SUOTA service fef5 not found'));
    final status = _char(svc, SuotaUuids.servStatus);
    final memDev = _char(svc, SuotaUuids.memDev);
    final gpio = _char(svc, SuotaUuids.gpioMap);
    _char(svc, SuotaUuids.memInfo); // library requires it to exist
    final patchLen = _char(svc, SuotaUuids.patchLen);
    final patchData = _char(svc, SuotaUuids.patchData);

    // Chunk size = min(patchDataCharSize, ringMtu - 3); defaults 20 / 23 when
    // the characteristics return fewer than 2 bytes (as on this ring).
    var patchDataSize = 20;
    var ringMtu = 23;
    Future<int?> readU16(String uuid) async {
      try {
        final v = await _char(svc, uuid).read();
        if (v.length >= 2) return v[0] | (v[1] << 8);
      } catch (_) {}
      return null;
    }

    patchDataSize = await readU16(SuotaUuids.patchDataCharSize) ?? patchDataSize;
    ringMtu = await readU16(SuotaUuids.mtu) ?? ringMtu;
    // A larger negotiated link MTU also counts (onMtuChanged in the library).
    final linkMtu = device.mtuNow;
    if (linkMtu > ringMtu && patchDataSize > 20) ringMtu = linkMtu;
    var chunk = patchDataSize < ringMtu - 3 ? patchDataSize : ringMtu - 3;
    if (chunk < 1) chunk = 20;
    final block = chunk > blockSize ? chunk : blockSize; // OtaFile rule
    _log('SUOTA patchDataSize=$patchDataSize ringMtu=$ringMtu linkMtu=$linkMtu '
        '-> chunk=$chunk block=$block');

    try {
      await device.requestConnectionPriority(
          connectionPriorityRequest: ConnectionPriority.high);
    } catch (_) {}

    // 1. notifications on SERV_STATUS.
    _statusSub = status.onValueReceived.listen((v) {
      final code = v.isEmpty ? 0xFFF7 : v[0];
      _log('SUOTA status 0x${code.toRadixString(16)} '
          '(${suotaStatusNames[code] ?? '?'})');
      _statusQueue.add(code);
    });
    try {
      await status.setNotifyValue(true);

      // 2. memory device -> wait IMAGE_STARTED.
      onProgress?.call(0, 'Starting');
      final started = _waitStatus({0x10}, 'Start');
      await _write(memDev, _u32((memTypeSpi << 24) | imageBank));
      await started;

      // 3. GPIO map (write callback advances; no status expected).
      await _write(gpio,
          _u32((misoGpio << 24) | (mosiGpio << 16) | (csGpio << 8) | sckGpio));

      // 4-5. blocks.
      final total = data.length;
      final nBlocks = (total + block - 1) ~/ block;
      var lastLen = -1;
      for (var bi = 0; bi < nBlocks; bi++) {
        final bStart = bi * block;
        final bEnd = (bStart + block) > total ? total : bStart + block;
        final len = bEnd - bStart;
        if (len != lastLen) {
          await _write(patchLen, _u16(len));
          lastLen = len;
        }
        final ack = _waitStatus({0x02}, 'Block ${bi + 1}/$nBlocks');
        for (var o = bStart; o < bEnd; o += chunk) {
          final e = (o + chunk) > bEnd ? bEnd : o + chunk;
          await _write(patchData, data.sublist(o, e), noResponse: true);
        }
        await ack;
        onProgress?.call((bi + 1) / nBlocks,
            'Block ${bi + 1}/$nBlocks');
        if ((bi + 1) % 50 == 0 || bi + 1 == nBlocks) {
          _log('SUOTA block ${bi + 1}/$nBlocks ok');
        }
      }

      // 6. end of transfer -> wait OK.
      onProgress?.call(1, 'Finishing');
      final done = _waitStatus({0x02}, 'End of transfer');
      await _write(memDev, _u32(0xFE000000));
      await done;
      _log('SUOTA end-of-transfer acknowledged');

      // 7. reboot (a write failure here is expected/ignored: ring resets).
      try {
        await _write(memDev, _u32(0xFD000000));
      } catch (_) {}
      _log('SUOTA reboot command sent');
    } finally {
      await _statusSub?.cancel();
      await _statusQueue.close();
    }
  }

  static Future<Uint8List> readFile(String path) async =>
      Uint8List.fromList(await File(path).readAsBytes());
}
