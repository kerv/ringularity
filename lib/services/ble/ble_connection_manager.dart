import 'dart:async';
import 'package:flutter_application_1/r13/r13_controller.dart';
import 'dart:io';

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

  /// Handles the R13 protocol once a Manridy ring is connected.
  R13Controller? r13;

  // --- Auto-Reconnect Helpers ---
  // Store the last connected device ID to local storage to enable auto-reconnection on next app launch.
  String? _lastDeviceId;
  String? get lastDeviceId => _lastDeviceId;

  Future<void> loadLastDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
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
        _status = 'R13 connected';
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('last_device_is_r13', true);
        notifyListeners();
        final char = _writeChar!;
        r13?.attach((bytes) => char.write(bytes,
            withoutResponse: char.properties.writeWithoutResponse));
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

  /// Bond with the ring so Android connects to its HID (remote) service.
  Future<void> bond() async {
    final d = _connectedDevice;
    if (d == null) return;
    await d.createBond();
  }

  Future<String> bondState() async {
    final d = _connectedDevice;
    if (d == null) return 'not connected';
    return (await d.bondState.first).name;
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
      // Log the ring's GAP device name (0x1800/0x2A00) to observe name changes.
      if (s.uuid.toString().toLowerCase().contains('1800')) {
        for (final c in s.characteristics) {
          if (c.uuid.toString().toLowerCase().contains('2a00')) {
            try {
              final v = await c.read();
              debugPrint('R13_GAP_NAME ${String.fromCharCodes(v)}');
            } catch (_) {}
          }
        }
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
      r13?.handle(data);
      return;
    }
    onDataReceived(data);
  }

  void _cleanup() {
    r13?.detach();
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
