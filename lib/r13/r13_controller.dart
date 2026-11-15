import 'dart:async';

import 'package:flutter/foundation.dart';

import 'r13_protocol.dart';
import 'ring_scroll.dart';
import 'r13_store.dart';

typedef R13Writer = Future<void> Function(List<int> bytes);

enum R13SyncState { idle, syncing, done, failed }

/// Talks to a connected R13: refresh, history sync, live measurement, settings.
class R13Controller extends ChangeNotifier {
  R13Controller(this.store);

  final R13Store store;
  R13Writer? _writer;
  bool get attached => _writer != null;

  int? battery;
  bool charging = false;
  int? steps;
  int? distanceM;
  int? calories;

  String? firmwareVersion;
  String? firmwareId;

  /// Ring's automatic sleep-tracking switch, once read.
  bool? sleepTracking;

  /// Scroll mode: ring taps swipe the phone screen to the next item.
  bool scrollMode = false;
  int scrollTaps = 0;
  DateTime _lastTap = DateTime(0);

  R13SyncState syncState = R13SyncState.idle;
  String syncLabel = '';
  double syncProgress = 0;

  R13Measure? measuring;

  /// The most recent measurement type; results keep arriving briefly after stop.
  R13Measure? lastMeasure;
  DateTime? measureStart;
  double? measureValue;
  final List<double> measureTrace = [];
  Timer? _measurePoll;
  Timer? _measureTimeout;
  static const measureDuration = Duration(seconds: 50);

  final _packets = StreamController<R13Packet>.broadcast();

  /// Every raw notification, for the remote-control sniffer.
  final rawPackets = StreamController<List<int>>.broadcast();
  Future<void> _queue = Future.value();

  void attach(R13Writer writer) {
    _writer = writer;
    notifyListeners();
    unawaited(_onConnected());
  }

  void detach() {
    _writer = null;
    measuring = null;
    if (syncState == R13SyncState.syncing) syncState = R13SyncState.idle;
    notifyListeners();
  }

  Future<void> _onConnected() async {
    await syncClock();
    await applySettings();
    // Also clears a camera screen ("CA") left over from a previous session.
    await cameraMode(scrollMode);
    // Gesture (HID) mode persists in the ring and misfires; keep it off unless
    // chosen this session.
    await send(R13Commands.gestureMode(gestureMode));
    await refresh();
    final last = store.lastSync;
    if (last == null ||
        DateTime.now().difference(last) > const Duration(minutes: 30)) {
      await syncHistory();
    }
  }

  /// Serialised write with a short gap so the ring keeps up.
  Future<void> send(List<int> bytes) {
    final w = _writer;
    if (w == null) return Future.value();
    _queue = _queue.then((_) async {
      try {
        await w(bytes);
      } catch (e) {
        debugPrint('R13 write failed: $e');
      }
      await Future.delayed(const Duration(milliseconds: 120));
    });
    return _queue;
  }

  void handle(List<int> data) {
    rawPackets.add(List.of(data));
    final p = R13Parser.parse(data);
    switch (p) {
      case R13DeviceInfo():
        firmwareVersion = p.version;
        firmwareId = p.firmwareId;
      case R13Battery():
        battery = p.percent;
        charging = p.charging;
      case R13Activity():
        steps = p.steps;
        distanceM = p.distanceM;
        calories = p.calories;
        store.setToday(p.steps, p.distanceM, p.calories);
      case R13Reading():
        if (p.metric == R13Metric.steps) {
          if (p.fromHistory) {
            if (p.value > 0) store.addReading(p.metric, p.time, p.value);
          } else {
            steps = p.value.round();
          }
        } else {
          // Per-second live samples aren't stored; the result is, on stop.
          if (!p.live) store.addReading(p.metric, p.time, p.value);
          if (lastMeasure != null &&
              !p.fromHistory &&
              _matchesMeasure(p.metric) &&
              p.time.isAfter(
                  measureStart!.subtract(const Duration(seconds: 5)))) {
            measureValue = p.value;
            measureTrace.add(p.value);
          }
        }
      case R13SleepSegment():
        store.addSleep(SleepSegment(p.start, p.end, p.stage));
      case R13SleepTracking():
        sleepTracking = p.on;
        debugPrint('R13 sleep tracking: ${p.on}');
      case R13CameraEvent():
        if (p.exit) {
          if (scrollMode) unawaited(cameraMode(true));
        } else if (scrollMode) {
          final now = DateTime.now();
          if (now.difference(_lastTap) > const Duration(milliseconds: 400)) {
            _lastTap = now;
            scrollTaps++;
            unawaited(RingScroll.swipe(next: true));
          }
        }
      case R13MeasureStatus():
        debugPrint('R13 measure status ${p.raw}');
      case R13HistoryCount():
      case R13HistoryDone():
      case R13Unknown():
        break;
    }
    _packets.add(p);
    notifyListeners();
  }

  bool _matchesMeasure(R13Metric m) => switch (lastMeasure) {
        R13Measure.heartRate => m == R13Metric.heartRate,
        R13Measure.spo2 => m == R13Metric.spo2,
        R13Measure.stress => m == R13Metric.stress,
        R13Measure.hrv => m == R13Metric.hrv,
        _ => false,
      };

  // ------------------------------------------------------------- actions

  Future<void> syncClock() => send(R13Commands.setClock(DateTime.now()));

  Future<void> applySettings() async {
    final p = store.profile;
    await send(R13Commands.userProfile(
        weightKg: p.weightKg, heightCm: p.heightCm, sex: p.sex, age: p.age));
    await send(R13Commands.goals(steps: p.stepGoal));
    await send(
        R13Commands.autoHeartRate(on: p.autoHr, minutes: p.autoHrMinutes));
    await send(
        R13Commands.autoSpo2(on: p.autoSpo2, minutes: p.autoSpo2Minutes));
    await send(R13Commands.timeFormat(h24: p.clock24));
    await syncClock(); // display picks up the format when the clock is set
  }

  Future<void> cameraMode(bool enter) => send(R13Commands.cameraMode(enter));

  Future<void> setScrollMode(bool on) async {
    scrollMode = on;
    scrollTaps = 0;
    notifyListeners();
    if (attached) await cameraMode(on);
  }

  R13Gesture? gestureMode;

  Future<void> setGestureMode(R13Gesture? mode) async {
    gestureMode = mode;
    notifyListeners();
    final cmd = R13Commands.gestureMode(mode);
    debugPrint('R13 gesture mode ${mode?.name ?? 'off'}: $cmd');
    await send(cmd);
  }

  Future<void> setSleepTracking(bool on) async {
    await send(R13Commands.sleepTracking(on));
    await send(R13Commands.sleepTracking());
  }

  Future<void> refresh() async {
    await send(R13Commands.deviceInfo());
    await send(R13Commands.battery());
    await send(R13Commands.sleepTracking());
    await send(R13Commands.todayActivity());
    for (final m in [
      R13Metric.heartRate,
      R13Metric.spo2,
      R13Metric.stress,
      R13Metric.hrv,
      R13Metric.temperature
    ]) {
      await send(R13Commands.health(m, R13Sub.last));
    }
  }

  /// Pull every history buffer: ask for the count, then stream the records.
  Future<void> syncHistory() async {
    if (!attached || syncState == R13SyncState.syncing) return;
    syncState = R13SyncState.syncing;
    syncProgress = 0;
    notifyListeners();
    const order = [
      R13Metric.sleep,
      R13Metric.heartRate,
      R13Metric.spo2,
      R13Metric.hrv,
      R13Metric.stress,
      R13Metric.temperature,
      R13Metric.steps,
    ];
    try {
      for (var i = 0; i < order.length; i++) {
        if (!attached) throw StateError('disconnected');
        final m = order[i];
        syncLabel = m.label;
        syncProgress = i / order.length;
        notifyListeners();
        final count = await _awaitCount(m);
        debugPrint('R13 sync ${m.name}: $count records');
        if (count > 0) await _awaitRecords(m, count);
      }
      store.lastSync = DateTime.now();
      store.save();
      syncState = R13SyncState.done;
    } catch (e) {
      debugPrint('R13 sync failed: $e');
      syncState = R13SyncState.failed;
    }
    syncProgress = 1;
    syncLabel = '';
    notifyListeners();
  }

  Future<int> _awaitCount(R13Metric m) async {
    final f = _packets.stream
        .where((p) => p is R13HistoryCount && p.metric == m)
        .cast<R13HistoryCount>()
        .first
        .timeout(const Duration(seconds: 3));
    await send(R13Commands.health(m, R13Sub.historyCount));
    try {
      return (await f).count;
    } on TimeoutException {
      return 0; // Ring doesn't support this metric.
    }
  }

  /// Requests pages until the ring has nothing left (pages hold up to 63).
  Future<void> _awaitRecords(R13Metric m, int count) async {
    var received = 0;
    for (var page = 0; page < 40 && attached; page++) {
      final got = await _awaitPage(m);
      received += got;
      debugPrint('R13 sync ${m.name}: page $page -> $got ($received/$count)');
      if (got == 0 || (got < 63 && received >= count)) break;
    }
  }

  Future<int> _awaitPage(R13Metric m) async {
    final done = Completer<void>();
    var got = 0;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    Timer idle = Timer(const Duration(seconds: 5), finish);
    final sub = _packets.stream.listen((p) {
      final (match, index, total) = switch (p) {
        R13Reading(metric: final pm, fromHistory: true) when pm == m => (
            true,
            p.index,
            p.total
          ),
        R13SleepSegment() when m == R13Metric.sleep => (true, p.index, p.total),
        R13HistoryDone(metric: final pm) when pm == m => (false, -1, null),
        _ => (false, null, null),
      };
      if (index == -1) return finish();
      if (!match) return;
      got++;
      idle.cancel();
      idle = Timer(const Duration(seconds: 3), finish);
      if (index != null && total != null && index + 1 >= total) finish();
    });
    await send(R13Commands.health(m, R13Sub.historyData));
    await done.future;
    idle.cancel();
    await sub.cancel();
    return got;
  }

  R13Metric _metricFor(R13Measure t) => switch (t) {
        R13Measure.spo2 => R13Metric.spo2,
        R13Measure.stress => R13Metric.stress,
        R13Measure.hrv => R13Metric.hrv,
        _ => R13Metric.heartRate,
      };

  /// Starts an on-demand reading; polls the ring's latest value meanwhile.
  Future<void> startMeasure(R13Measure type) async {
    if (measuring != null) await stopMeasure();
    measuring = type;
    lastMeasure = type;
    measureStart = DateTime.now();
    measureValue = null;
    measureTrace.clear();
    notifyListeners();
    await send(R13Commands.measure(type));
    _measurePoll = Timer.periodic(const Duration(seconds: 3), (_) {
      send(R13Commands.health(_metricFor(type), R13Sub.last));
    });
    _measureTimeout = Timer(measureDuration, stopMeasure);
  }

  Future<void> stopMeasure() async {
    _measurePoll?.cancel();
    _measureTimeout?.cancel();
    final type = measuring;
    if (type == null) return;
    measuring = null;
    final v = measureValue;
    if (v != null) store.addReading(_metricFor(type), DateTime.now(), v);
    notifyListeners();
    await send(R13Commands.measure(R13Measure.stop));
    await send(R13Commands.health(_metricFor(type), R13Sub.last));
  }

  Future<void> updateProfile(void Function(R13Profile p) change) async {
    change(store.profile);
    store.save();
    await applySettings();
  }

  @override
  void dispose() {
    _packets.close();
    super.dispose();
  }
}
