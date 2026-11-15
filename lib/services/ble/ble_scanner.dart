import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'ble_constants.dart';

class BleScanner extends ChangeNotifier {
  StreamSubscription<List<ScanResult>>? _resultsSubscription;
  StreamSubscription<bool>? _scanningSubscription;
  List<ScanResult> _scanResults = [];
  List<ScanResult> get scanResults => _scanResults;

  List<BluetoothDevice> _bondedDevices = [];
  List<BluetoothDevice> get bondedDevices => _bondedDevices;

  bool _isScanning = false;
  bool get isScanning => _isScanning;

  Future<void> loadBondedDevices() async {
    try {
      final devices = await FlutterBluePlus.bondedDevices;
      // Filter bonded devices to only those matching our target names (Colmi, R02, etc.)
      _bondedDevices = devices.where((d) {
        String name = d.platformName;
        // Check platform name against our whitelist in BleConstants
        return BleConstants.targetDeviceNames
            .any((target) => name.contains(target));
      }).toList();
      notifyListeners();
    } catch (e) {
      debugPrint("Error loading bonded devices: $e");
    }
  }

  Future<void> startScan() async {
    if (_isScanning) return;

    await loadBondedDevices();

    _scanResults.clear();
    notifyListeners();

    try {
      await FlutterBluePlus.startScan(
        withServices: [], // Scan all
        timeout: const Duration(seconds: 10),
      );
      _isScanning = true;
      notifyListeners();

      await _resultsSubscription?.cancel();
      _resultsSubscription = FlutterBluePlus.scanResults.listen((results) {
        for (final r in results) {
          final n = r.advertisementData.advName;
          if (n.toUpperCase().startsWith('R1')) {
            debugPrint('R13_ADV_NAME "$n" (${r.device.remoteId.str})');
          }
        }
        _scanResults = results.toList()
          ..sort((a, b) {
            final aRing =
                a.advertisementData.advName.toUpperCase().startsWith('R13');
            final bRing =
                b.advertisementData.advName.toUpperCase().startsWith('R13');
            if (aRing != bRing) return aRing ? -1 : 1;
            return b.rssi.compareTo(a.rssi);
          });
        notifyListeners();
      });

      await _scanningSubscription?.cancel();
      _scanningSubscription = FlutterBluePlus.isScanning.listen((scanning) {
        _isScanning = scanning;
        notifyListeners();
      });
    } catch (e) {
      debugPrint("Scan Error: $e");
    }
  }

  @override
  void dispose() {
    _resultsSubscription?.cancel();
    _scanningSubscription?.cancel();
    super.dispose();
  }

  Future<void> stopScan() async {
    try {
      await FlutterBluePlus.stopScan();
      _isScanning = false;
      notifyListeners();
    } catch (e) {
      debugPrint("Stop Scan Error: $e");
    }
  }
}
