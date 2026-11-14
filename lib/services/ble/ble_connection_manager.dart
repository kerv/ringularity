import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ble_constants.dart';
import 'ble_logger.dart';

/// Manages the raw Bluetooth connection, service discovery, and characteristic subscription.
/// Decouples the low-level BLE logic from the high-level application service.
class BleConnectionManager extends ChangeNotifier {
  final BleLogger logger;
  final Function(List<int>) onDataReceived;

  BleConnectionManager({
    required this.logger,
    required this.onDataReceived,
  });

  // --- Connection State ---
  BluetoothDevice? _connectedDevice;
  BluetoothCharacteristic? _writeChar;
  BluetoothCharacteristic? _writeCharV2;
  BluetoothCharacteristic? _notifyChar;
  BluetoothCharacteristic? _notifyCharV2;

  BluetoothDevice? get connectedDevice => _connectedDevice;
  String? get currentDeviceId => _connectedDevice?.remoteId.toString();

  StreamSubscription<List<int>>? _notifySubscription;
  StreamSubscription<List<int>>? _notifySubscriptionV2;
  StreamSubscription<BluetoothConnectionState>? _connectionStateSubscription;

  String _status = "Disconnected";
  String get status => _status;

  bool get isConnected => _connectedDevice != null && _writeChar != null;
  bool isR13 = false;
  int? r13Battery;
  int? r13Steps;
  int? r13HeartRate;
  int? r13Hrv;
  bool _refreshingR13 = false;
  Future<void> syncR13Clock() async {
    final char = _writeChar;
    if (!isR13 || char == null) throw StateError('Ring is not connected');
    final now = DateTime.now();
    int bcd(int n) => ((n ~/ 10) << 4) | (n % 10);
    final values = [
      now.year % 100,
      now.month,
      now.day,
      now.hour,
      now.minute,
      now.second,
      now.weekday % 7
    ];
    final packet = [
      0xfc,
      0x00,
      ...values.map(bcd),
      0x55,
      ...List<int>.filled(10, 0)
    ];
    await char.write(packet,
        withoutResponse: char.properties.writeWithoutResponse);
  }

  List<Map<String, dynamic>> r13Snapshots = [];

  Future<void> loadR13Snapshots() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('r13_snapshots');
    if (saved != null) {
      try {
        r13Snapshots = (jsonDecode(saved) as List)
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      } catch (_) {
        r13Snapshots = [];
      }
    }
    notifyListeners();
  }

  Future<void> saveR13Snapshot() async {
    if (r13HeartRate == null && r13Steps == null) return;
    r13Snapshots.insert(0, {
      'time': DateTime.now().toIso8601String(),
      'heartRate': r13HeartRate,
      'steps': r13Steps,
      'hrv': r13Hrv
    });
    if (r13Snapshots.length > 500) r13Snapshots = r13Snapshots.sublist(0, 500);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('r13_snapshots', jsonEncode(r13Snapshots));
    notifyListeners();
  }

  Future<void> refreshR13() async {
    if (!isR13 || _writeChar == null || _refreshingR13) return;
    _refreshingR13 = true;
    r13Steps = null;
    r13HeartRate = null;
    r13Hrv = null;
    notifyListeners();
    try {
      // 0x03/0x07 = today's live totals. Hourly history (0x1a/0x04) is not
      // requested yet: reading it appears to advance the ring's buffer, so it
      // must only be fetched once we persist the records.
      for (final cmd in [
        [0x0f, 0x06],
        [0x03, 0x07], // ECTRI getStep: flags 1=steps 2=distance 4=calories
        [0x0a, 0x00],
        [0x5d, 0x00]
      ]) {
        final char = _writeChar;
        if (!isR13 || char == null) return;
        await char.write([0xfc, ...cmd, ...List<int>.filled(17, 0)],
            withoutResponse: char.properties.writeWithoutResponse);
        await Future.delayed(const Duration(milliseconds: 700));
      }
      if (isR13 && isConnected) await saveR13Snapshot();
    } finally {
      _refreshingR13 = false;
    }
  }

  // --- Auto-Reconnect Helpers ---
  // Store the last connected device ID to local storage to enable auto-reconnection on next app launch.
  String? _lastDeviceId;
  String? get lastDeviceId => _lastDeviceId;

  Future<void> loadLastDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    await loadR13Snapshots();
    _lastDeviceId = prefs.getString('last_device_id');
    if (_lastDeviceId != null) {
      debugPrint("Loaded Last Device ID: $_lastDeviceId");
    }
  }

  Future<void> saveLastDeviceId(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_device_id', id);
    _lastDeviceId = id;
    debugPrint("Saved Last Device ID: $id");
  }

  // --- Connection Logic ---
  // Handles the sequence of connecting, bonding (Android), and service discovery.

  Future<void> connectToDevice(BluetoothDevice device) async {
    _status = "Connecting to ${device.platformName}...";
    notifyListeners();

    try {
      await device.connect();
      _connectedDevice = device;

      _connectionStateSubscription = device.connectionState.listen((state) {
        if (state == BluetoothConnectionState.disconnected) {
          _cleanup();
          _status = "Disconnected";
          notifyListeners();
        }
      });

      if (Platform.isAndroid) {
        try {
          await device.requestMtu(512);
        } catch (e) {
          debugPrint("MTU Request Failed: $e");
        }
      }

      await _discoverServices(device);

      if (isR13) {
        await saveLastDeviceId(device.remoteId.str);
        _status = 'R13 connected; checking battery...';
        notifyListeners();
        unawaited(refreshR13());
        return;
      }

      debugPrint("Waiting 2s for ring to settle...");
      await Future.delayed(const Duration(seconds: 2));

      _status = "Connected to ${device.platformName}";

      // Save as last device for auto-reconnect
      await saveLastDeviceId(device.remoteId.str);

      notifyListeners();
    } catch (e) {
      _status = "Connection Failed: $e";
      _cleanup();
      notifyListeners();
      rethrow; // Re-throw so the UI or Service can handle the specific error if needed
    }
  }

  Future<void> disconnect() async {
    if (_connectedDevice != null) {
      await _connectedDevice!.disconnect();
    }
    _cleanup();
    _status = 'Disconnected';
    notifyListeners();
  }

  // --- Service Discovery ---
  // Iterates through discovered services to find the specific Nordic UART or Colmi V2 service uuids.
  // This is critical to identify which characteristics to write commands to.

  Future<void> _discoverServices(BluetoothDevice device) async {
    List<BluetoothService> services = await device.discoverServices();
    for (final service in services) {
      debugPrint(
          'RING_SERVICE ${service.uuid}: ${service.characteristics.map((c) => c.uuid).join(', ')}');
    }
    _writeChar = null;
    _writeCharV2 = null;
    _notifyChar = null;
    _notifyCharV2 = null;
    isR13 = false;

    for (final s in services) {
      if (s.uuid.toString().toLowerCase() ==
          'f000efe0-0451-4000-0000-00000000b000') {
        for (final c in s.characteristics) {
          final id = c.uuid.toString().toLowerCase();
          if (id == 'f000efe1-0451-4000-0000-00000000b000') _writeChar = c;
          if (id == 'f000efe3-0451-4000-0000-00000000b000') _notifyChar = c;
        }
        isR13 = _writeChar != null && _notifyChar != null;
      }
    }
    if (isR13) {
      await _notifyChar!.setNotifyValue(true);
      _notifySubscription =
          _notifyChar!.lastValueStream.listen(_onInternalDataReceived);
      return;
    }

    // Standard Nordic UART Service (V1)
    try {
      var service = services.firstWhere(
        (s) => s.uuid.toString().toUpperCase() == BleConstants.serviceUuid,
      );
      for (var c in service.characteristics) {
        if (c.uuid.toString().toUpperCase() == BleConstants.writeCharUuid) {
          _writeChar = c; // Primary write channel
        }
        if (c.uuid.toString().toUpperCase() == BleConstants.notifyCharUuid) {
          _notifyChar = c;
        }
      }
    } catch (e) {
      debugPrint("Nordic UART service not found: $e");
    }

    // V2 Service (Newer Colmi rings)
    // Some rings use a secondary service for specific data (like sleep or big data sync).
    try {
      var serviceV2 = services.firstWhere(
        (s) =>
            s.uuid.toString().toLowerCase() ==
            BleConstants.serviceUuidV2.toLowerCase(),
      );
      for (var c in serviceV2.characteristics) {
        String uuid = c.uuid.toString().toLowerCase();
        if (uuid == BleConstants.notifyCharUuidV2.toLowerCase()) {
          _notifyCharV2 = c;
        }
        if (uuid == BleConstants.writeCharUuidV2.toLowerCase()) {
          _writeCharV2 = c;
        }
      }
    } catch (e) {
      debugPrint("Colmi V2 Service not found (V1-only?)");
    }

    // Fallback
    if (_writeChar == null) {
      for (var s in services) {
        if (s.uuid.toString().startsWith("000018")) continue;
        for (var c in s.characteristics) {
          if (_writeChar == null &&
              (c.properties.write || c.properties.writeWithoutResponse)) {
            _writeChar = c;
          }
          if (_notifyChar == null && c.properties.notify) {
            _notifyChar = c;
          }
        }
      }
    }

    // Subscribe V1
    if (_notifyChar != null) {
      await _notifySubscription?.cancel();
      await _notifyChar!.setNotifyValue(true);
      _notifySubscription = _notifyChar!.lastValueStream.listen(
        _onInternalDataReceived,
      );
    }

    // Subscribe V2
    if (_notifyCharV2 != null) {
      await _notifySubscriptionV2?.cancel();
      await _notifyCharV2!.setNotifyValue(true);
      _notifySubscriptionV2 = _notifyCharV2!.lastValueStream.listen(
        _onInternalDataReceived,
      );
    }
  }

  void _onInternalDataReceived(List<int> data) {
    if (isR13) {
      if (data.isEmpty) return;
      debugPrint('R13_PACKET $data');
      final packet = data.first == 0xfc ? data : [0xfc, ...data];
      if (packet.length > 9 && packet[1] == 0x0f && packet[2] == 0x06) {
        r13Battery = packet[9];
        _status =
            'R13 connected; battery: $r13Battery%${r13Steps == null ? '' : ' · steps: $r13Steps'}';
        notifyListeners();
      } else if (data.length >= 18 && data[0] == 0x1a) {
        _handleR13StepPacket(data);
      } else if (packet.length >= 6 && packet[1] == 0x03) {
        // Reply to FC 03 07: [0x03, flags, steps(3), distance(3), calories(3)].
        r13Steps = (packet[3] << 16) | (packet[4] << 8) | packet[5];
        _status =
            'R13 connected; battery: ${r13Battery ?? '–'}% · steps: $r13Steps';
        notifyListeners();
      } else if (packet.length > 13 && packet[1] == 0x0a && packet[2] == 0) {
        final value = packet[13];
        r13HeartRate = value >= 40 && value <= 220 ? value : null;
        notifyListeners();
      } else if (packet.length > 13 && packet[1] == 0x5d) {
        final value = packet[13];
        r13Hrv = value > 0 && value <= 200 ? value : null;
        notifyListeners();
      }
      return;
    }
    onDataReceived(data);
  }

  int _be(List<int> b) => b.fold(0, (v, x) => (v << 8) | (x & 0xff));

  // Mirrors ECTRI's HealthStepBean: [0x1a, type, sum/number(3), steps(3),
  // calories(3), distance(3), ring-local unix seconds(4)].
  void _handleR13StepPacket(List<int> d) {
    final type = d[1];
    final sum = ((d[2] << 4) | (d[3] >> 4)) & 0xfff;
    final number = (((d[3] & 0xf) << 8) | d[4]) & 0xfff;
    final steps = _be(d.sublist(5, 8));
    final ts = _be(d.sublist(14, 18));
    final when = DateTime.fromMillisecondsSinceEpoch(ts * 1000, isUtc: true);
    debugPrint(
        'R13_STEP type=$type sum=$sum n=$number steps=$steps cal=${_be(d.sublist(8, 11))} dist=${_be(d.sublist(11, 14))} at=$when');
    if (type == 0x08) {
      // Ring-initiated push of the current step count.
      r13Steps = steps;
      notifyListeners();
    }
  }

  void _cleanup() {
    _connectedDevice = null;
    _writeChar = null;
    _notifyChar = null;
    _notifyCharV2 = null;
    _notifySubscription?.cancel();
    _notifySubscriptionV2?.cancel();
    _connectionStateSubscription?.cancel();
    isR13 = false;
    // Do NOT clear logger here, keep logs
  }

  // --- Output ---

  Future<void> sendData(List<int> data) async {
    if (_writeChar != null) {
      await _writeChar!.write(data);
    } else {
      debugPrint("Attempted to send data but _writeChar is null");
    }
  }

  Future<void> sendDataV2(List<int> data) async {
    if (_writeCharV2 != null) {
      await _writeCharV2!.write(data);
    } else {
      // Fallback or error? For now assume V1 fallback handled by caller or just warn
      debugPrint("Attempted to send V2 data but _writeCharV2 is null");
    }
  }

  // Expose check if V2 is available
  bool get hasV2Service => _writeCharV2 != null;
}
