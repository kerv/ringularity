// Oura/R13-style health insights derived from the SR116's own logged data
// (sleep stages 0x22, HR + SpO2 0x24, daily activity 0x1D). Pure functions —
// no BLE, no I/O — so they're easy to reason about and test.
//
// IMPORTANT: scores are heuristic wellness estimates, not medical readings.
// Sleep-stage byte semantics on this ring are still provisional (see
// SR116Service._parseSleep); the mapping lives in one place (`_StageMap`) so it
// can be corrected as we confirm more real nights.
import 'sr116_store.dart';

/// Canonical sleep-stage codes (produced by SR116Service._normStage):
/// 1 deep, 2 light, 3 awake, 4 REM.
class _StageMap {
  static bool isAwake(int s) => s == 3;
  static bool isDeep(int s) => s == 1;
  static bool isRem(int s) => s == 4;
}

/// Turn the ring's raw per-5-min MOTION log (segment.stage = raw byte 6, 0 =
/// stillest) into a scored last-night hypnogram with canonical stages
/// (1 deep, 2 light, 3 awake, 4 REM).
///
/// The ring only senses motion, so sedentary wake (evening on the couch, late-
/// night coding) looks identical to still sleep. We therefore:
///  1. take the most recent contiguous session (a >3h gap starts a new night);
///  2. set sleep onset to the END of the last elevated-motion burst that begins
///     in the first ~45% of the session — i.e. after you stop moving and
///     actually settle (your ~1:44am for the 2am-bed night), dropping the
///     evening + pre-bed activity;
///  3. stage by motion + time: still (raw<=1) early = Deep, still late = Light,
///     moderate motion = Light, raw>=4 = REM; and insert Awake for logging gaps
///     >= 10 min (the ring stops logging when you're up).
/// HEURISTIC — tuned to real nights; a manual bed/wake override can refine it.
List<SleepSegment> lastNightSegments(List<SleepSegment> allRaw,
    [List<SR116Reading> hrAll = const []]) {
  if (allRaw.any((s) => s.stage & 0x100 != 0)) {
    return _flaggedNight(allRaw, hrAll);
  }
  return _legacyNight(allRaw, hrAll);
}

/// Last night from records that carry the ring's own asleep flag (V132+).
///
/// Each 5-minute record is `class | flag << 4 | 0x100`:
///   flag 0 = asleep, 1 = brief movement, 2 = awake (the ring logs all day);
///   class 4 = deeper/stiller sleep, 3 = lighter (only meaningful when asleep).
///
/// Checked against a reference watch (2026-11-29): the flag puts sleep at
/// 1:30–9:05 vs the watch's 1:22–9:17. Stage detail is much weaker — the
/// ring's class 4 overstates deep sleep about 2x and it has no REM signal,
/// and 5-minute heart rate did not recover REM (best rules ~54% agreement vs
/// 52% for "all light"). So:
///   * the session is the ring's asleep run (awake stretches > 30 min split
///     sessions; the longest session ending in the last 24 h is "last night");
///   * Deep = class 4 with heart rate near the night's low (trims the
///     overstatement), everything else asleep = Light, no REM;
///   * Awake = the ring's explicit awake flag for 10+ minutes, or 30+ minutes
///     of continuous movement; shorter blips are tossing and turning (Light).
/// The night that ended on calendar [day] (the longest sleep session whose
/// last asleep record falls on that date). Empty if there is none.
List<SleepSegment> nightSegmentsFor(List<SleepSegment> allRaw,
        List<SR116Reading> hrAll, DateTime day) =>
    _flaggedNight(allRaw, hrAll, day: day);

List<SleepSegment> _flaggedNight(
    List<SleepSegment> allRaw, List<SR116Reading> hrAll,
    {DateTime? day}) {
  final segs = [
    for (final s in allRaw)
      if (s.stage & 0x100 != 0) s
  ]..sort((a, b) => a.start.compareTo(b.start));
  if (segs.isEmpty) return const [];
  int flag(SleepSegment s) => (s.stage >> 4) & 0xf;
  int cls(SleepSegment s) => s.stage & 0xf;

  // Sessions = spans from a first to a last asleep record, split wherever
  // more than 30 minutes pass between asleep records.
  final sessions = <(int, int)>[];
  int? first, last;
  for (var i = 0; i < segs.length; i++) {
    if (flag(segs[i]) != 0) continue;
    if (first != null &&
        segs[i].start.difference(segs[last!].end).inMinutes > 30) {
      sessions.add((first, last));
      first = null;
    }
    first ??= i;
    last = i;
  }
  if (first != null) sessions.add((first, last!));
  if (sessions.isEmpty) return const [];
  int asleepMin((int, int) r) {
    var m = 0;
    for (var i = r.$1; i <= r.$2; i++) {
      if (flag(segs[i]) == 0) m += segs[i].duration.inMinutes;
    }
    return m;
  }

  // "Last night" = the longest session that ended in the past 24 hours.
  final newest = segs.last.end;
  (int, int)? pick;
  var best = 0;
  for (final r in sessions) {
    final end = segs[r.$2].end;
    if (day != null) {
      if (end.year != day.year || end.month != day.month || end.day != day.day) {
        continue;
      }
    } else if (newest.difference(end).inHours >= 24) {
      continue;
    }
    final m = asleepMin(r);
    if (m > best) {
      best = m;
      pick = r;
    }
  }
  if (pick == null || best < 30) return const [];
  final night = segs.sublist(pick.$1, pick.$2 + 1);

  // Heart-rate context for trimming "deep".
  final hr = [
    for (final r in hrAll)
      if (r.value >= 35 &&
          r.value <= 130 &&
          !r.at.isBefore(night.first.start.subtract(const Duration(minutes: 8))) &&
          !r.at.isAfter(night.last.end))
        r
  ]..sort((a, b) => a.at.compareTo(b.at));
  int? baseline;
  if (hr.length >= 6) {
    final vs = [for (final r in hr) r.value]..sort();
    baseline = vs[(vs.length * 0.1).floor().clamp(0, vs.length - 1)];
  }
  int? nearHr(DateTime t) {
    SR116Reading? bestR;
    var bd = 1 << 30;
    for (final r in hr) {
      final d = r.at.difference(t).inSeconds.abs();
      if (d < bd) {
        bd = d;
        bestR = r;
      }
    }
    return bestR != null && bd <= 600 ? bestR.value : null;
  }

  final out = <SleepSegment>[];
  for (var i = 0; i < night.length; i++) {
    final s = night[i];
    if (i > 0 && s.start.difference(night[i - 1].end).inMinutes >= 7) {
      // Missing records inside the session: the ring was still in its sleep
      // run, so treat the hole as light sleep.
      out.add(SleepSegment(night[i - 1].end, s.start, 2));
    }
    int canon;
    if (flag(s) != 0) {
      // Awake = the ring's explicit awake flag for 10+ minutes (2 records in
      // a row), or 30+ minutes of continuous movement. Anything shorter is
      // tossing and turning. (Against the watch: 10 min / 1 awakening, same
      // as the watch; counting every 10-minute movement run gave 65 min.)
      final awake2 = flag(s) == 2 &&
          ((i > 0 && flag(night[i - 1]) == 2) ||
              (i + 1 < night.length && flag(night[i + 1]) == 2));
      var a = i, z = i;
      while (a > 0 && flag(night[a - 1]) != 0) {
        a--;
      }
      while (z + 1 < night.length && flag(night[z + 1]) != 0) {
        z++;
      }
      canon = (awake2 || z - a + 1 >= 6) ? 3 : 2;
    } else if (cls(s) == 4) {
      final h = nearHr(s.start);
      canon = (baseline == null || h == null || h <= baseline + 3) ? 1 : 2;
    } else {
      canon = 2;
    }
    out.add(SleepSegment(s.start, s.end, canon));
  }
  final merged = <SleepSegment>[];
  for (final s in out) {
    if (merged.isNotEmpty &&
        merged.last.stage == s.stage &&
        s.start.difference(merged.last.end).inMinutes.abs() <= 1) {
      final p = merged.removeLast();
      merged.add(SleepSegment(p.start, s.end, s.stage));
    } else {
      merged.add(s);
    }
  }
  return merged;
}

/// Older records without the asleep flag (motion level only).
List<SleepSegment> _legacyNight(
    List<SleepSegment> allRaw, List<SR116Reading> hrAll) {
  if (allRaw.isEmpty) return const [];
  final segs = [...allRaw]..sort((a, b) => a.start.compareTo(b.start));
  // 1. Most recent contiguous session.
  final sess = <SleepSegment>[segs.last];
  for (var i = segs.length - 2; i >= 0; i--) {
    if (sess.first.start.difference(segs[i].end).inMinutes > 180) break;
    sess.insert(0, segs[i]);
  }
  final sStart = sess.first.start, sEnd = sess.last.end;
  final totalMin = sEnd.difference(sStart).inMinutes;
  if (totalMin <= 0) return const [];
  // 2. Onset = end of the last elevated-motion (raw>=2) run starting in the
  //    first 45% of the session (drops the evening + pre-bed activity).
  final cutoff = sStart.add(Duration(minutes: (totalMin * 0.45).round()));
  var onset = sStart;
  var i = 0;
  while (i < sess.length) {
    if (sess[i].stage >= 2) {
      var j = i;
      while (j < sess.length && sess[j].stage >= 2) {
        j++;
      }
      if (sess[i].start.isBefore(cutoff)) onset = sess[j - 1].end;
      i = j;
    } else {
      i++;
    }
  }
  final night =
      sess.where((s) => !s.end.isBefore(onset) && s.start.isBefore(sEnd)).toList();
  if (night.isEmpty) return const [];
  final wake = night.last.end;

  // 3. HR context: a nightly baseline (low plateau) + nearest-sample lookup, so
  //    we can stage with heart rate, not just motion. REM = body still but HR
  //    elevated/variable (motion alone can't see it); Deep = still + HR near its
  //    nightly low; Awake = motion + HR spike.
  final hr = [
    for (final r in hrAll)
      if (r.value >= 35 &&
          r.value <= 130 &&
          !r.at.isBefore(onset.subtract(const Duration(minutes: 8))) &&
          !r.at.isAfter(wake))
        r
  ]..sort((a, b) => a.at.compareTo(b.at));
  int baseline = 55, median = 57;
  if (hr.isNotEmpty) {
    final vs = [for (final r in hr) r.value]..sort();
    baseline = vs[(vs.length * 0.1).floor().clamp(0, vs.length - 1)];
    median = vs[vs.length ~/ 2];
  }
  // REM concentrates in the back half of the night; mark still time there with
  // relatively elevated HR as REM (matches a reference watch far better than
  // HR spikes alone, which caught almost no REM).
  final remFrom = onset
      .add(Duration(minutes: (wake.difference(onset).inMinutes * 0.40).round()));
  int? nearHr(DateTime t) {
    if (hr.isEmpty) return null;
    SR116Reading? best;
    var bd = 1 << 30;
    for (final r in hr) {
      final d = r.at.difference(t).inSeconds.abs();
      if (d < bd) {
        bd = d;
        best = r;
      }
    }
    return bd <= 600 ? best!.value : null;
  }

  // 4. Stage each 5-min slot. Deep stays front-loaded with a ~90-min budget.
  var deepBudgetMin = 90;
  final out = <SleepSegment>[];
  SleepSegment? prev;
  int? prevHr;
  for (final s in night) {
    if (prev != null && s.start.difference(prev.end).inMinutes >= 10) {
      // Logging gap inside the session = ring stopped sampling while asleep
      // (the watch showed sleep here, not wake) -> Light, not Awake.
      out.add(SleepSegment(prev.end, s.start, 2));
    }
    final m = s.stage; // raw motion level
    final h = nearHr(s.start) ?? baseline;
    final variable = prevHr != null && (h - prevHr).abs() >= 7;
    int canon;
    if (m >= 3) {
      canon = h >= baseline + 13 ? 3 : 2; // awake (motion + HR spike) else light
    } else if (h >= baseline + 8 || (variable && h >= baseline + 4)) {
      canon = 4; // REM: still body, HR spike / variability
    } else if (m <= 1 && !s.start.isBefore(remFrom) && h >= median) {
      canon = 4; // REM: back-half still sleep with relatively elevated HR
    } else if (m <= 1 && h <= baseline + 4 && deepBudgetMin > 0) {
      canon = 1; // deep
      deepBudgetMin -= s.duration.inMinutes;
    } else {
      canon = 2; // light
    }
    out.add(SleepSegment(s.start, s.end, canon));
    prev = s;
    prevHr = h;
  }
  // 5. Merge consecutive same-stage blocks.
  final merged = <SleepSegment>[];
  for (final s in out) {
    if (merged.isNotEmpty &&
        merged.last.stage == s.stage &&
        s.start.difference(merged.last.end).inMinutes.abs() <= 1) {
      final p = merged.removeLast();
      merged.add(SleepSegment(p.start, s.end, s.stage));
    } else {
      merged.add(s);
    }
  }
  return merged;
}

/// One scored ring (0–100) with a label and a one-line read.
class ScoreCard {
  const ScoreCard(this.label, this.score, this.summary);
  final String label;
  final int? score; // null = not enough data
  final String summary;

  /// Oura-style band for colour/word choice.
  String get band {
    final s = score;
    if (s == null) return 'No data';
    if (s >= 85) return 'Optimal';
    if (s >= 70) return 'Good';
    if (s >= 55) return 'Fair';
    return 'Pay attention';
  }
}

class SleepBreakdown {
  const SleepBreakdown({
    required this.asleep,
    required this.deep,
    required this.light,
    required this.rem,
    required this.awake,
    required this.efficiency,
    required this.awakenings,
    required this.start,
    required this.end,
  });
  final Duration asleep, deep, light, rem, awake;
  final int efficiency; // %
  final int awakenings;
  final DateTime? start, end;
  Duration get inBed => asleep + awake;
}

class HealthInsights {
  const HealthInsights({
    required this.readiness,
    required this.sleep,
    required this.heart,
    required this.sleepBreakdown,
    required this.restingHr,
    required this.avgHr,
    required this.minHr,
    required this.maxHr,
    required this.avgSpo2,
    required this.minSpo2,
    required this.stress,
    required this.steps,
    required this.headline,
    required this.insights,
    required this.tips,
    required this.generatedAt,
  });

  final ScoreCard readiness; // overall recovery
  final ScoreCard sleep; // last night
  final ScoreCard heart; // cardio quality
  final SleepBreakdown? sleepBreakdown;
  final int? restingHr, avgHr, minHr, maxHr;
  final int? avgSpo2, minSpo2;
  final int? stress; // 0–100 (higher = more strain) — estimated
  final int? steps;
  final String headline; // the "how you're doing" sentence
  final List<String> insights; // supporting observations
  final List<String> tips; // actionable, Oura-style
  final DateTime generatedAt;

  bool get hasAnyData =>
      sleepBreakdown != null || restingHr != null || avgSpo2 != null;

  // ---------------------------------------------------------------- compute
  static HealthInsights compute(SR116Store store) {
    final sb = _lastNight(store.sleep, store.heartRate);
    final hrVals = _recentValues(store.heartRate, const Duration(hours: 28));
    final spVals = _recentValues(store.spo2, const Duration(hours: 28));

    final restingHr = _resting(hrVals);
    final avgHr = _avg(hrVals);
    final minHr = hrVals.isEmpty ? null : hrVals.reduce((a, b) => a < b ? a : b);
    final maxHr = hrVals.isEmpty ? null : hrVals.reduce((a, b) => a > b ? a : b);
    final avgSpo2 = _avg(spVals);
    final minSpo2 = spVals.isEmpty ? null : spVals.reduce((a, b) => a < b ? a : b);
    final steps = store.activity == null ? null : store.todaySteps;

    final sleepScore = _sleepScore(sb);
    final heartScore = _heartScore(restingHr, avgSpo2, minSpo2);
    final stress = _stress(restingHr, avgHr, maxHr);
    final readiness = _readiness(sleepScore, heartScore, stress);

    final narrative = _narrative(
      sb: sb,
      sleepScore: sleepScore,
      heartScore: heartScore,
      readiness: readiness,
      restingHr: restingHr,
      avgSpo2: avgSpo2,
      minSpo2: minSpo2,
      stress: stress,
      steps: steps,
    );

    return HealthInsights(
      readiness: ScoreCard('Readiness', readiness, _readinessLine(readiness)),
      sleep: ScoreCard('Sleep', sleepScore, _sleepLine(sb, sleepScore)),
      heart: ScoreCard('Heart', heartScore, _heartLine(restingHr, avgSpo2)),
      sleepBreakdown: sb,
      restingHr: restingHr,
      avgHr: avgHr,
      minHr: minHr,
      maxHr: maxHr,
      avgSpo2: avgSpo2,
      minSpo2: minSpo2,
      stress: stress,
      steps: steps,
      headline: narrative.$1,
      insights: narrative.$2,
      tips: narrative.$3,
      generatedAt: DateTime.now(),
    );
  }

  // ---------------------------------------------------------------- helpers
  static List<int> _recentValues(List<SR116Reading> rs, Duration window) {
    if (rs.isEmpty) return const [];
    final latest =
        rs.map((r) => r.at).reduce((a, b) => a.isAfter(b) ? a : b);
    final cutoff = latest.subtract(window);
    return [
      for (final r in rs)
        if (r.at.isAfter(cutoff)) r.value
    ];
  }

  static int? _avg(List<int> v) =>
      v.isEmpty ? null : (v.reduce((a, b) => a + b) / v.length).round();

  /// Resting HR ≈ the low plateau (10th percentile) of recent samples.
  static int? _resting(List<int> v) {
    if (v.isEmpty) return null;
    final s = [...v]..sort();
    return s[(s.length * 0.1).floor().clamp(0, s.length - 1)];
  }

  /// Breakdown of the most recent night (see [lastNightSegments]).
  static SleepBreakdown? _lastNight(
      List<SleepSegment> all, List<SR116Reading> hr) {
    final night = lastNightSegments(all, hr);
    if (night.isEmpty) return null;
    var deep = Duration.zero,
        light = Duration.zero,
        rem = Duration.zero,
        awake = Duration.zero;
    var awakenings = 0;
    for (var i = 0; i < night.length; i++) {
      final s = night[i];
      if (_StageMap.isDeep(s.stage)) {
        deep += s.duration;
      } else if (_StageMap.isRem(s.stage)) {
        rem += s.duration;
      } else if (_StageMap.isAwake(s.stage)) {
        awake += s.duration;
        if (i > 0 && i < night.length - 1) awakenings++;
      } else {
        light += s.duration;
      }
    }
    final asleep = deep + light + rem;
    final inBed = asleep + awake;
    final eff = inBed.inMinutes == 0
        ? 0
        : ((asleep.inMinutes / inBed.inMinutes) * 100).round();
    return SleepBreakdown(
      asleep: asleep,
      deep: deep,
      light: light,
      rem: rem,
      awake: awake,
      efficiency: eff,
      awakenings: awakenings,
      start: night.first.start,
      end: night.last.end,
    );
  }

  // --- scoring (0–100), transparent & clamped ---
  static int _clamp(num v) => v.round().clamp(0, 100);

  static int? _sleepScore(SleepBreakdown? sb) {
    if (sb == null || sb.inBed.inMinutes < 30) return null;
    final h = sb.asleep.inMinutes / 60.0;
    // Duration: full marks 7–9h, tapering outside.
    final dur = h >= 7 && h <= 9
        ? 100.0
        : h < 7
            ? (h / 7) * 100
            : (100 - (h - 9) * 8);
    // Deep sleep: target ~13–23% of asleep.
    final deepPct = sb.asleep.inMinutes == 0
        ? 0.0
        : sb.deep.inMinutes / sb.asleep.inMinutes * 100;
    final deepScore = deepPct >= 13 && deepPct <= 25
        ? 100.0
        : deepPct < 13
            ? (deepPct / 13) * 100
            : (100 - (deepPct - 25) * 3);
    final eff = sb.efficiency.toDouble();
    final wake = (100 - sb.awakenings * 7).clamp(0, 100).toDouble();
    // Weighted blend.
    return _clamp(dur * 0.45 + eff * 0.25 + deepScore * 0.20 + wake * 0.10);
  }

  static int? _heartScore(int? restingHr, int? avgSpo2, int? minSpo2) {
    if (restingHr == null && avgSpo2 == null) return null;
    double score = 70;
    if (restingHr != null) {
      // Lower resting HR is generally better; 48–60 excellent.
      if (restingHr <= 60) {
        score = 100 - (restingHr - 48).clamp(0, 12) * 1.0;
      } else {
        score = 88 - (restingHr - 60) * 1.4;
      }
    }
    if (avgSpo2 != null) {
      final spScore = avgSpo2 >= 96
          ? 100.0
          : avgSpo2 >= 90
              ? 60 + (avgSpo2 - 90) * 6.5
              : (avgSpo2 - 80).clamp(0, 10) * 6.0;
      score = restingHr != null ? (score * 0.6 + spScore * 0.4) : spScore;
    }
    if (minSpo2 != null && minSpo2 < 90) score -= (90 - minSpo2) * 1.5;
    return _clamp(score);
  }

  /// Rough daytime strain estimate (higher = more strain). Not a clinical
  /// stress/HRV measure — labelled "estimated" in the UI.
  static int? _stress(int? restingHr, int? avgHr, int? maxHr) {
    if (restingHr == null || avgHr == null) return null;
    final lift = (avgHr - restingHr).clamp(0, 60); // sustained elevation
    final peak = ((maxHr ?? avgHr) - restingHr).clamp(0, 90);
    return _clamp(lift * 1.6 + peak * 0.35);
  }

  static int? _readiness(int? sleep, int? heart, int? stress) {
    final parts = <double>[];
    final weights = <double>[];
    if (sleep != null) {
      parts.add(sleep.toDouble());
      weights.add(0.5);
    }
    if (heart != null) {
      parts.add(heart.toDouble());
      weights.add(0.35);
    }
    if (stress != null) {
      parts.add((100 - stress).toDouble());
      weights.add(0.15);
    }
    if (parts.isEmpty) return null;
    final wsum = weights.reduce((a, b) => a + b);
    var acc = 0.0;
    for (var i = 0; i < parts.length; i++) {
      acc += parts[i] * (weights[i] / wsum);
    }
    return _clamp(acc);
  }

  // --- narrative (Oura-style headline + observations + tips) ---
  static String _hm(Duration d) {
    final h = d.inHours, m = d.inMinutes % 60;
    return h > 0 ? '${h}h ${m}m' : '${m}m';
  }

  static String _readinessLine(int? r) => r == null
      ? 'Wear the ring overnight to get a readiness score.'
      : r >= 85
          ? 'You\'re primed — a great day to push.'
          : r >= 70
              ? 'Solid recovery. You\'re good to go.'
              : r >= 55
                  ? 'Partial recovery — keep it moderate.'
                  : 'Low recovery — prioritise rest today.';

  static String _sleepLine(SleepBreakdown? sb, int? score) {
    if (sb == null || score == null) return 'No sleep recorded yet.';
    return 'You slept ${_hm(sb.asleep)} (${sb.efficiency}% efficiency).';
  }

  static String _heartLine(int? resting, int? spo2) {
    if (resting == null && spo2 == null) return 'No heart data yet.';
    final parts = <String>[];
    if (resting != null) parts.add('resting HR $resting bpm');
    if (spo2 != null) parts.add('SpO₂ $spo2%');
    return parts.join(' · ');
  }

  static (String, List<String>, List<String>) _narrative({
    required SleepBreakdown? sb,
    required int? sleepScore,
    required int? heartScore,
    required int? readiness,
    required int? restingHr,
    required int? avgSpo2,
    required int? minSpo2,
    required int? stress,
    required int? steps,
  }) {
    final insights = <String>[];
    final tips = <String>[];

    if (sb != null && sleepScore != null) {
      final deepPct = sb.asleep.inMinutes == 0
          ? 0
          : (sb.deep.inMinutes / sb.asleep.inMinutes * 100).round();
      insights.add(
          'Slept ${_hm(sb.asleep)} with ${_hm(sb.deep)} deep ($deepPct%) '
          'and ${_hm(sb.light)} light; ${sb.awakenings} awakening(s).');
      if (sb.asleep.inMinutes < 390) {
        tips.add('You got under 6.5h of sleep — aim to be in bed 30–45 min '
            'earlier tonight.');
      }
      if (deepPct < 13) {
        tips.add('Deep sleep was low. Avoid screens and late caffeine, and '
            'keep the room cool to boost it.');
      }
      if (sb.efficiency < 85 && sb.efficiency > 0) {
        tips.add('Sleep efficiency was ${sb.efficiency}% — a consistent '
            'bedtime usually lifts this.');
      }
    } else {
      insights.add('No sleep recorded for last night yet — wear the ring to '
          'bed and sync in the morning.');
    }

    if (restingHr != null) {
      final q = restingHr <= 58
          ? 'excellent'
          : restingHr <= 68
              ? 'healthy'
              : restingHr <= 78
                  ? 'slightly elevated'
                  : 'elevated';
      insights.add('Resting heart rate ${restingHr} bpm — $q.');
      if (restingHr > 72) {
        tips.add('Resting HR is a touch high — hydration, lighter evening '
            'meals and an earlier night can bring it down.');
      }
    }
    if (avgSpo2 != null) {
      insights.add('Average blood oxygen ${avgSpo2}%'
          '${minSpo2 != null ? ' (low ${minSpo2}%)' : ''}.');
      if (minSpo2 != null && minSpo2 < 90) {
        tips.add('SpO₂ dipped below 90% — worth noting; if it\'s a pattern, '
            'mention it to a doctor.');
      }
    }
    if (stress != null) {
      final label = stress < 30
          ? 'low'
          : stress < 55
              ? 'moderate'
              : 'elevated';
      insights.add('Estimated strain today: $label.');
      if (stress >= 55) {
        tips.add('Strain looks elevated — a few minutes of slow breathing or '
            'a short walk can help you reset.');
      }
    }
    if (steps != null && steps > 0) {
      insights.add('$steps steps today.');
      if (steps < 4000) {
        tips.add('Under 4k steps — a 10-minute walk would nudge your recovery '
            'in the right direction.');
      }
    }
    if (tips.isEmpty) {
      tips.add('Nice work — your numbers look balanced. Keep the routine '
          'steady.');
    }

    // Headline
    String headline;
    if (readiness == null) {
      headline = 'Wear the ring overnight and sync in the morning for your '
          'first readiness read.';
    } else if (readiness >= 80) {
      headline = 'You\'re well recovered and ready to take on the day.';
    } else if (readiness >= 65) {
      headline = 'A balanced day — you\'ve recovered reasonably well.';
    } else if (readiness >= 50) {
      headline = 'You\'re running a little below your best. Ease into it.';
    } else {
      headline = 'Your body is asking for recovery today — keep things light.';
    }

    return (headline, insights, tips);
  }
}
