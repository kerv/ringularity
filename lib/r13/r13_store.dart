import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'r13_protocol.dart';

class SleepSegment {
  SleepSegment(this.start, this.end, this.stage);
  final DateTime start;
  final DateTime end;

  /// 1 deep, 2 light, 3 awake, 4 REM.
  final int stage;
  Duration get duration => end.difference(start);

  Map<String, dynamic> toJson() => {
        's': start.millisecondsSinceEpoch,
        'e': end.millisecondsSinceEpoch,
        'k': stage
      };
  static SleepSegment fromJson(Map<String, dynamic> j) => SleepSegment(
      DateTime.fromMillisecondsSinceEpoch(j['s']),
      DateTime.fromMillisecondsSinceEpoch(j['e']),
      j['k']);
}

class DailyActivity {
  DailyActivity(this.steps, this.distanceM, this.calories);
  int steps;
  int distanceM;
  int calories;
  Map<String, dynamic> toJson() => {'s': steps, 'd': distanceM, 'c': calories};
  static DailyActivity fromJson(Map<String, dynamic> j) =>
      DailyActivity(j['s'] ?? 0, j['d'] ?? 0, j['c'] ?? 0);
}

class R13Profile {
  int stepGoal = 8000;
  int heightCm = 175;
  int weightKg = 75;
  int age = 35;
  int sex = 0; // 0 male, 1 female
  bool autoHr = true;
  int autoHrMinutes = 10;
  bool autoSpo2 = true;
  int autoSpo2Minutes = 60;
  bool clock24 = false;

  Map<String, dynamic> toJson() => {
        'stepGoal': stepGoal,
        'heightCm': heightCm,
        'weightKg': weightKg,
        'age': age,
        'sex': sex,
        'autoHr': autoHr,
        'autoHrMinutes': autoHrMinutes,
        'autoSpo2': autoSpo2,
        'autoSpo2Minutes': autoSpo2Minutes,
        'clock24': clock24,
      };
  void load(Map<String, dynamic> j) {
    stepGoal = j['stepGoal'] ?? stepGoal;
    heightCm = j['heightCm'] ?? heightCm;
    weightKg = j['weightKg'] ?? weightKg;
    age = j['age'] ?? age;
    sex = j['sex'] ?? sex;
    autoHr = j['autoHr'] ?? autoHr;
    autoHrMinutes = j['autoHrMinutes'] ?? autoHrMinutes;
    autoSpo2 = j['autoSpo2'] ?? autoSpo2;
    autoSpo2Minutes = j['autoSpo2Minutes'] ?? autoSpo2Minutes;
    clock24 = j['clock24'] ?? clock24;
  }
}

String dayKey(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// Everything the ring has told us, persisted as JSON in app storage.
class R13Store extends ChangeNotifier {
  final Map<R13Metric, SplayTreeMap<int, double>> _series = {
    for (final m in R13Metric.values)
      if (m != R13Metric.sleep) m: SplayTreeMap<int, double>()
  };
  final SplayTreeMap<int, SleepSegment> _sleep = SplayTreeMap();
  final Map<String, DailyActivity> daily = {};
  final R13Profile profile = R13Profile();
  DateTime? lastSync;

  /// Records stamped before this are dropped: until the app first set the
  /// ring's clock, its timestamps can't be trusted.
  DateTime? trustFrom;
  bool loaded = false;
  Timer? _saveTimer;

  Future<File> _file() async {
    final dir = await getApplicationDocumentsDirectory();
    return File('${dir.path}/r13_data.json');
  }

  Future<void> load() async {
    try {
      final f = await _file();
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        for (final m in _series.keys) {
          final s = j['series']?[m.name] as Map<String, dynamic>?;
          s?.forEach(
              (k, v) => _series[m]![int.parse(k)] = (v as num).toDouble());
        }
        for (final s in (j['sleep'] as List? ?? [])) {
          final seg = SleepSegment.fromJson(s);
          _sleep[seg.start.millisecondsSinceEpoch] = seg;
        }
        (j['daily'] as Map<String, dynamic>? ?? {})
            .forEach((k, v) => daily[k] = DailyActivity.fromJson(v));
        profile.load(j['profile'] ?? {});
        if (j['trustFrom'] != null) {
          trustFrom = DateTime.fromMillisecondsSinceEpoch(j['trustFrom']);
        }
        if (j['lastSync'] != null) {
          lastSync = DateTime.fromMillisecondsSinceEpoch(j['lastSync']);
        }
      }
    } catch (e) {
      debugPrint('R13Store load failed: $e');
    }
    if (trustFrom == null) {
      trustFrom = DateTime.now().subtract(const Duration(hours: 1));
      save();
    }
    final cutoff = trustFrom!.millisecondsSinceEpoch;
    for (final series in _series.values) {
      series.removeWhere((k, _) => k < cutoff);
    }
    _sleep.removeWhere((k, s) => s.end.millisecondsSinceEpoch < cutoff);
    loaded = true;
    notifyListeners();
  }

  Map<String, dynamic> toJson() => {
        'series': {
          for (final e in _series.entries)
            e.key.name: {for (final p in e.value.entries) '${p.key}': p.value}
        },
        'sleep': _sleep.values.map((s) => s.toJson()).toList(),
        'daily': daily.map((k, v) => MapEntry(k, v.toJson())),
        'profile': profile.toJson(),
        'lastSync': lastSync?.millisecondsSinceEpoch,
        'trustFrom': trustFrom?.millisecondsSinceEpoch,
      };

  void save() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 1), () async {
      try {
        await (await _file()).writeAsString(jsonEncode(toJson()));
      } catch (e) {
        debugPrint('R13Store save failed: $e');
      }
    });
    notifyListeners();
  }

  bool _plausible(DateTime t) {
    final now = DateTime.now();
    final from = trustFrom ?? now.subtract(const Duration(days: 400));
    return t.isBefore(now.add(const Duration(hours: 1))) && t.isAfter(from);
  }

  void addReading(R13Metric m, DateTime t, double v) {
    if (!_plausible(t) || _series[m] == null) return;
    if (m == R13Metric.heartRate && (v < 30 || v > 230)) return;
    if (m == R13Metric.spo2 && (v < 70 || v > 100)) return;
    if ((m == R13Metric.hrv || m == R13Metric.stress) && v <= 0) return;
    if (m == R13Metric.temperature && (v < 25 || v > 45)) return;
    _series[m]![t.millisecondsSinceEpoch] = v;
    save();
  }

  void addSleep(SleepSegment s) {
    if (!_plausible(s.end) || !s.end.isAfter(s.start)) return;
    _sleep[s.start.millisecondsSinceEpoch] = s;
    save();
  }

  void setToday(int steps, int distanceM, int calories) {
    daily[dayKey(DateTime.now())] = DailyActivity(steps, distanceM, calories);
    save();
  }

  // ------------------------------------------------------------- queries

  List<MapEntry<DateTime, double>> series(R13Metric m,
      {DateTime? from, DateTime? to}) {
    final s = _series[m];
    if (s == null) return [];
    final lo = from?.millisecondsSinceEpoch ?? 0;
    final hi = to?.millisecondsSinceEpoch ?? 1 << 52;
    return [
      for (final e in s.entries)
        if (e.key >= lo && e.key <= hi)
          MapEntry(DateTime.fromMillisecondsSinceEpoch(e.key), e.value)
    ];
  }

  MapEntry<DateTime, double>? latest(R13Metric m) {
    final s = _series[m];
    if (s == null || s.isEmpty) return null;
    final k = s.lastKey()!;
    return MapEntry(DateTime.fromMillisecondsSinceEpoch(k), s[k]!);
  }

  List<SleepSegment> sleepBetween(DateTime from, DateTime to) => [
        for (final s in _sleep.values)
          if (s.end.isAfter(from) && s.start.isBefore(to)) s
      ];

  int count(R13Metric m) =>
      m == R13Metric.sleep ? _sleep.length : _series[m]?.length ?? 0;

  /// Steps for a day: the live total if we saw one, otherwise hourly history.
  int stepsOn(DateTime day) {
    final d = daily[dayKey(day)];
    final start = DateTime(day.year, day.month, day.day);
    final hourly = series(R13Metric.steps,
            from: start, to: start.add(const Duration(hours: 24)))
        .fold<double>(0, (a, e) => a + e.value)
        .round();
    return d == null ? hourly : (d.steps > hourly ? d.steps : hourly);
  }

  String toCsv() {
    final b = StringBuffer('metric,time,value\n');
    for (final e in _series.entries) {
      for (final p in e.value.entries) {
        b.writeln(
            '${e.key.name},${DateTime.fromMillisecondsSinceEpoch(p.key).toIso8601String()},${p.value}');
      }
    }
    const stages = {1: 'deep', 2: 'light', 3: 'awake', 4: 'rem'};
    for (final s in _sleep.values) {
      b.writeln(
          'sleep_${stages[s.stage] ?? s.stage},${s.start.toIso8601String()},${s.duration.inMinutes}');
    }
    for (final e in daily.entries) {
      b.writeln('daily_steps,${e.key},${e.value.steps}');
    }
    return b.toString();
  }
}
