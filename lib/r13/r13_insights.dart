import 'dart:math';

import 'r13_protocol.dart';
import 'r13_store.dart';

/// One factor behind a score, 0–100.
class Contributor {
  const Contributor(this.label, this.score, this.detail);
  final String label;
  final int score;
  final String detail;

  String get rating => score >= 85
      ? 'Optimal'
      : score >= 70
          ? 'Good'
          : score >= 50
              ? 'Fair'
              : 'Pay attention';
}

class Score {
  const Score(this.value, this.contributors, {this.calibrating = false});
  final int? value;
  final List<Contributor> contributors;
  final bool calibrating;

  String get label {
    final v = value;
    if (v == null) return 'No data';
    if (v >= 85) return 'Optimal';
    if (v >= 70) return 'Good';
    if (v >= 50) return 'Fair';
    return 'Pay attention';
  }
}

class Night {
  Night(this.segments);
  final List<SleepSegment> segments;

  DateTime get start => segments.first.start;
  DateTime get end => segments.last.end;
  Duration _stage(int s) => segments
      .where((x) => x.stage == s)
      .fold(Duration.zero, (a, x) => a + x.duration);
  Duration get deep => _stage(1);
  Duration get light => _stage(2);
  Duration get awake => _stage(3);
  Duration get rem => _stage(4);
  Duration get asleep => deep + light + rem;
  Duration get inBed => end.difference(start);
  double get efficiency =>
      inBed.inMinutes == 0 ? 0 : asleep.inMinutes / inBed.inMinutes;
}

int _clamp(num v) => v.round().clamp(0, 100);

/// Linear 0–100 between [bad] and [good] (either direction).
int _scale(num v, num bad, num good) => _clamp((v - bad) / (good - bad) * 100);

String fmtDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes % 60;
  return h > 0 ? '${h}h ${m}m' : '${m}m';
}

class R13Insights {
  R13Insights(this.store, {DateTime? now}) : now = now ?? DateTime.now();
  final R13Store store;
  final DateTime now;

  DateTime get today => DateTime(now.year, now.month, now.day);

  /// The main sleep ending on [day]: segments between 6 pm the evening
  /// before and 2 pm, grouped where gaps are under 90 minutes.
  Night? nightEnding(DateTime day) {
    final d = DateTime(day.year, day.month, day.day);
    final segs = store.sleepBetween(
        d.subtract(const Duration(hours: 6)), d.add(const Duration(hours: 14)))
      ..sort((a, b) => a.start.compareTo(b.start));
    if (segs.isEmpty) return null;
    final groups = <List<SleepSegment>>[
      [segs.first]
    ];
    for (final s in segs.skip(1)) {
      if (s.start.difference(groups.last.last.end).inMinutes > 90) {
        groups.add([s]);
      } else {
        groups.last.add(s);
      }
    }
    groups.sort((a, b) => Night(b).asleep.compareTo(Night(a).asleep));
    final n = Night(groups.first);
    return n.asleep.inMinutes < 30 ? null : n;
  }

  List<double> _values(R13Metric m, DateTime from, DateTime to) =>
      store.series(m, from: from, to: to).map((e) => e.value).toList();

  double? _avg(List<double> v) =>
      v.isEmpty ? null : v.reduce((a, b) => a + b) / v.length;

  /// Lowest 30-minute average heart rate during the night (or the day's
  /// 10th percentile if no sleep was recorded).
  double? restingHr(DateTime day) {
    final n = nightEnding(day);
    final d = DateTime(day.year, day.month, day.day);
    final pts = n != null
        ? store.series(R13Metric.heartRate, from: n.start, to: n.end)
        : store.series(R13Metric.heartRate,
            from: d.subtract(const Duration(hours: 6)),
            to: d.add(const Duration(hours: 18)));
    if (pts.length < 3) return null;
    double? best;
    for (var i = 0; i < pts.length; i++) {
      final window = pts
          .skip(i)
          .takeWhile((e) => e.key.difference(pts[i].key).inMinutes <= 30)
          .map((e) => e.value)
          .toList();
      if (window.length < 2) continue;
      final a = _avg(window)!;
      if (best == null || a < best) best = a;
    }
    if (best != null) return best;
    final sorted = pts.map((e) => e.value).toList()..sort();
    return sorted[(sorted.length * 0.1).floor()];
  }

  double? avgHrv(DateTime day) {
    final n = nightEnding(day);
    final d = DateTime(day.year, day.month, day.day);
    return _avg(n != null
        ? _values(R13Metric.hrv, n.start, n.end)
        : _values(R13Metric.hrv, d, d.add(const Duration(days: 1))));
  }

  double? avgSpo2(DateTime day) {
    final n = nightEnding(day);
    final d = DateTime(day.year, day.month, day.day);
    return _avg(n != null
        ? _values(R13Metric.spo2, n.start, n.end)
        : _values(R13Metric.spo2, d, d.add(const Duration(days: 1))));
  }

  /// Average of [f] over the 14 days before [day], with the sample count.
  (double?, int) _baseline(double? Function(DateTime) f, DateTime day) {
    final v = <double>[];
    for (var i = 1; i <= 14; i++) {
      final x = f(day.subtract(Duration(days: i)));
      if (x != null) v.add(x);
    }
    return (_avg(v), v.length);
  }

  // --------------------------------------------------------------- scores

  Score sleepScore([DateTime? day]) {
    final n = nightEnding(day ?? today);
    if (n == null) return const Score(null, []);
    final asleepH = n.asleep.inMinutes / 60;
    final deepPct = n.asleep.inMinutes == 0
        ? 0
        : n.deep.inMinutes / n.asleep.inMinutes * 100;
    final remPct = n.asleep.inMinutes == 0
        ? 0
        : n.rem.inMinutes / n.asleep.inMinutes * 100;
    final mid = n.start.add(n.inBed ~/ 2);
    final midH = (mid.hour + mid.minute / 60 + 12) % 24 - 12; // -12..12
    final c = [
      Contributor('Total sleep', _scale(asleepH, 4.5, 8),
          '${fmtDuration(n.asleep)} asleep'),
      Contributor('Efficiency', _scale(n.efficiency * 100, 70, 92),
          '${(n.efficiency * 100).round()}% of time in bed'),
      Contributor('Deep sleep', _scale(deepPct, 5, 18),
          '${fmtDuration(n.deep)} · ${deepPct.round()}%'),
      Contributor('REM sleep', _scale(remPct, 8, 22),
          '${fmtDuration(n.rem)} · ${remPct.round()}%'),
      Contributor('Timing', _clamp(100 - max(0, (midH - 3.5).abs() - 1) * 30),
          'Midpoint ${mid.hour.toString().padLeft(2, '0')}:${mid.minute.toString().padLeft(2, '0')}'),
    ];
    const w = [0.35, 0.2, 0.15, 0.15, 0.15];
    var s = 0.0;
    for (var i = 0; i < c.length; i++) {
      s += c[i].score * w[i];
    }
    return Score(_clamp(s), c);
  }

  int stepsOn(DateTime day) => store.stepsOn(day);

  int streak() {
    final goal = store.profile.stepGoal;
    var n = 0;
    var d = today;
    if (stepsOn(d) < goal) d = d.subtract(const Duration(days: 1));
    while (stepsOn(d) >= goal) {
      n++;
      d = d.subtract(const Duration(days: 1));
    }
    return n;
  }

  Score activityScore([DateTime? day]) {
    final d = day ?? today;
    final goal = store.profile.stepGoal;
    final steps = stepsOn(d);
    final hourly = store.series(R13Metric.steps,
        from: d, to: d.add(const Duration(days: 1)));
    final activeHours = hourly.where((e) => e.value >= 250).length;
    final elapsedHours = d == today ? max(1, min(12, now.hour - 8)) : 12;
    var hitDays = 0;
    for (var i = 1; i <= 7; i++) {
      if (stepsOn(d.subtract(Duration(days: i))) >= goal * 0.75) hitDays++;
    }
    // Today, compare against where you'd be by now (waking day 7:00–21:00).
    final dayFrac = d == today
        ? ((now.hour + now.minute / 60 - 7) / 14).clamp(0.15, 1.0)
        : 1.0;
    final target = goal * dayFrac;
    final c = [
      Contributor(
          'Daily goal',
          _scale(steps, 0, target),
          d == today && dayFrac < 1
              ? '$steps steps · ${(steps / target * 100).round()}% of pace'
              : '$steps of $goal steps'),
      Contributor('Stay active', _scale(activeHours, 0, elapsedHours),
          '$activeHours active hours'),
      Contributor('Consistency', _scale(hitDays, 0, 5),
          '$hitDays of the last 7 days near goal'),
    ];
    return Score(
        _clamp(c[0].score * 0.6 + c[1].score * 0.25 + c[2].score * 0.15), c);
  }

  Score readinessScore([DateTime? day]) {
    final d = day ?? today;
    final rhr = restingHr(d);
    final hrv = avgHrv(d);
    final sleep = sleepScore(d);
    final (rhrBase, rhrN) = _baseline(restingHr, d);
    final (hrvBase, hrvN) = _baseline(avgHrv, d);
    final calibrating = rhrN < 3 && hrvN < 3;
    if (rhr == null && hrv == null && sleep.value == null) {
      return const Score(null, []);
    }
    final c = <Contributor>[];
    if (rhr != null) {
      final delta = rhrBase == null ? 0.0 : rhr - rhrBase;
      c.add(Contributor(
          'Resting heart rate',
          rhrBase == null ? 75 : _scale(delta, 6, -1),
          rhrBase == null
              ? '${rhr.round()} bpm · building baseline'
              : '${rhr.round()} bpm · ${delta >= 0 ? '+' : ''}${delta.toStringAsFixed(0)} vs usual'));
    }
    if (hrv != null) {
      final ratio = hrvBase == null ? 1.0 : hrv / hrvBase;
      c.add(Contributor(
          'HRV balance',
          hrvBase == null ? 75 : _scale(ratio, 0.75, 1.0),
          hrvBase == null
              ? '${hrv.round()} ms · building baseline'
              : '${hrv.round()} ms · ${((ratio - 1) * 100).round()}% vs usual'));
    }
    if (sleep.value != null) {
      c.add(Contributor('Sleep', sleep.value!, sleep.label));
    }
    final yesterday = stepsOn(d.subtract(const Duration(days: 1)));
    final goal = store.profile.stepGoal;
    final balance = yesterday / goal;
    c.add(Contributor(
        'Activity balance',
        balance > 1.6 ? _scale(balance, 2.5, 1.6) : _scale(balance, 0, 0.7),
        '$yesterday steps yesterday'));
    final v = c.map((e) => e.score).reduce((a, b) => a + b) / c.length;
    return Score(_clamp(v), c, calibrating: calibrating);
  }

  /// Stress estimate (0–100) from the latest heart rate and HRV relative to
  /// your resting heart rate and 7-day HRV average. The ring has no stress
  /// sensor of its own.
  (int, String)? stressEstimate() {
    final hr = store.latest(R13Metric.heartRate);
    final hrv = store.latest(R13Metric.hrv);
    if (hr == null || hrv == null) return null;
    if (now.difference(hr.key).inHours >= 3) return null;
    final rhr =
        restingHr(today) ?? restingHr(today.subtract(const Duration(days: 1)));
    final week =
        _values(R13Metric.hrv, now.subtract(const Duration(days: 7)), now);
    final hrvBase = _avg(week);
    if (rhr == null || hrvBase == null || hrvBase <= 0) return null;
    final v =
        _clamp(35 + (hr.value - rhr) * 2.2 - (hrv.value / hrvBase - 1) * 80);
    final label = v < 25
        ? 'Restored'
        : v < 50
            ? 'Relaxed'
            : v < 75
                ? 'Engaged'
                : 'Stressed';
    return (v, label);
  }

  /// One plain-language line for the top of the Today screen.
  String headline() {
    final r = readinessScore();
    final s = sleepScore();
    final a = activityScore();
    if (r.value == null && s.value == null) {
      return 'Wear your ring through the night and your scores will appear in the morning.';
    }
    if (r.calibrating) {
      return 'Your ring is learning your baseline. Scores get more personal after a few nights.';
    }
    final weakest = [...r.contributors, ...s.contributors]
      ..sort((x, y) => x.score.compareTo(y.score));
    if ((r.value ?? 0) >= 85) {
      return 'You look well recovered. A good day to push a little harder.';
    }
    if (weakest.isNotEmpty && weakest.first.score < 50) {
      return switch (weakest.first.label) {
        'Total sleep' => 'Short night. Consider an earlier bedtime tonight.',
        'Resting heart rate' =>
          'Your resting heart rate is up. Take it easy and hydrate.',
        'HRV balance' => 'HRV is below your usual. Prioritise recovery today.',
        'Timing' =>
          'Your sleep was later than usual. A steadier schedule helps.',
        'Activity balance' => 'Yesterday was a big day — keep today lighter.',
        _ => 'Some signals need attention. Listen to your body today.',
      };
    }
    if ((a.value ?? 0) < 40 && now.hour >= 15) {
      return 'Still time for a walk — you\'re ${store.profile.stepGoal - stepsOn(today)} steps from your goal.';
    }
    return 'Steady and balanced. Keep doing what you\'re doing.';
  }
}
