import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:nordic_dfu/nordic_dfu.dart';
import 'package:path_provider/path_provider.dart';

/// Result of a vendor firmware lookup.
class FirmwareRelease {
  FirmwareRelease(this.version, this.url);
  final String version; // e.g. "V1.4.0"
  final String url; // zip download link
}

enum FwState { idle, checking, downloading, flashing, done, failed }

/// Queries Manridy's firmware server and flashes an update over Nordic DFU.
///
/// Mirrors the ECTRI app: same vendor endpoint, same Nordic DFU library and
/// options (keepBond, buttonless secure DFU). We only ever replace the ring's
/// application image; the DFU bootloader is left untouched, so a bad flash is
/// recoverable by re-running DFU.
class R13Firmware extends ChangeNotifier {
  static const _base = 'https://open.manridy.top/';
  static const _queryPath = 'index.php/api//Goods/firmwareQuery';

  FwState state = FwState.idle;
  double progress = 0; // 0..1 during flashing
  String message = '';
  FirmwareRelease? available;

  void _set(FwState s, {String? msg, double? p}) {
    state = s;
    if (msg != null) message = msg;
    if (p != null) progress = p;
    notifyListeners();
  }

  /// Ask the vendor what the latest firmware is for this ring's [firmwareId].
  Future<FirmwareRelease?> check(String firmwareId) async {
    _set(FwState.checking, msg: 'Checking for updates…');
    try {
      final r = await http
          .post(Uri.parse('$_base$_queryPath'),
              headers: {'Content-Type': 'application/json; charset=utf-8'},
              body: jsonEncode({'fw_id': firmwareId}))
          .timeout(const Duration(seconds: 20));
      final j = jsonDecode(r.body) as Map<String, dynamic>;
      final list = j['data'] as List?;
      if (list == null || list.isEmpty) {
        _set(FwState.idle, msg: 'No firmware listed for this ring.');
        return null;
      }
      final vi = list.first['version_info'] as Map<String, dynamic>;
      final rel = FirmwareRelease(
          (vi['version'] ?? '').toString(), (vi['iband_package'] ?? '').toString());
      available = rel;
      _set(FwState.idle, msg: 'Latest available: ${rel.version}');
      return rel;
    } catch (e) {
      _set(FwState.failed, msg: 'Check failed: $e');
      return null;
    }
  }

  /// Download [rel]'s zip and flash it to the ring at [address] (its MAC).
  ///
  /// The caller must disconnect the app's own BLE link first, so the DFU
  /// library can take over the connection.
  Future<bool> flash(String address, FirmwareRelease rel) async {
    try {
      _set(FwState.downloading, msg: 'Downloading ${rel.version}…', p: 0);
      final resp =
          await http.get(Uri.parse(rel.url)).timeout(const Duration(seconds: 60));
      if (resp.statusCode != 200 || resp.bodyBytes.length < 1000) {
        _set(FwState.failed, msg: 'Download failed (${resp.statusCode}).');
        return false;
      }
      final dir = await getApplicationSupportDirectory();
      final file = File('${dir.path}/r13_fw_${rel.version}.zip');
      await file.writeAsBytes(resp.bodyBytes);

      return await flashFile(address, file.path, label: rel.version);
    } catch (e) {
      _set(FwState.failed, msg: 'Update failed: $e');
      return false;
    }
  }

  /// Flash an already-downloaded local zip (used for update and for dev test builds).
  Future<bool> flashFile(String address, String filePath,
      {String label = ''}) async {
    try {
      _set(FwState.flashing, msg: 'Starting update…', p: 0);
      await NordicDfu().startDfu(
        address,
        filePath,
        // The ring exposes the buttonless secure-DFU characteristic (8ec90001);
        // this lets it jump to its bootloader on its own.
        enableUnsafeExperimentalButtonlessServiceInSecureDfu: true,
        androidParameters: const AndroidParameters(
          keepBond: true,
          disableNotification: true,
          startAsForegroundService: false,
        ),
        dfuEventHandler: DfuEventHandler(
          onProgressChanged: (addr, percent, speed, avgSpeed, part, total) =>
              _set(FwState.flashing,
                  msg: 'Installing… $percent%', p: percent / 100),
          onDfuCompleted: (addr) =>
              _set(FwState.done, msg: 'Update complete.', p: 1),
          onError: (addr, error, errorType, msg) =>
              _set(FwState.failed, msg: 'Update failed: $msg'),
        ),
      );
      return state != FwState.failed;
    } catch (e) {
      _set(FwState.failed, msg: 'Update failed: $e');
      return false;
    }
  }

  void reset() => _set(FwState.idle, msg: '', p: 0);
}
