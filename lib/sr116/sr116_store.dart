// Local, private persistence for the SR116 recorder ring: recordings (WAV on
// disk + metadata/transcript) and on-demand health readings. JSON in app docs,
// audio files in a subfolder. Nothing leaves the device.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// A sleep stage block. 1 deep, 2 light, 3 awake, 4 REM.
class SleepSegment {
  SleepSegment(this.start, this.end, this.stage);
  final DateTime start;
  final DateTime end;
  final int stage;
  Duration get duration => end.difference(start);
  Map<String, dynamic> toJson() => {
        's': start.millisecondsSinceEpoch,
        'e': end.millisecondsSinceEpoch,
        'k': stage,
      };
  static SleepSegment fromJson(Map<String, dynamic> j) => SleepSegment(
      DateTime.fromMillisecondsSinceEpoch(j['s']),
      DateTime.fromMillisecondsSinceEpoch(j['e']),
      j['k']);
}

String dayKey(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

class SR116Activity {
  SR116Activity(this.steps, this.distanceM, this.calories, this.at);
  final int steps;
  final int distanceM;
  final int calories;
  final DateTime at;
  Map<String, dynamic> toJson() =>
      {'s': steps, 'd': distanceM, 'c': calories, 't': at.millisecondsSinceEpoch};
  static SR116Activity fromJson(Map<String, dynamic> j) => SR116Activity(
      j['s'] ?? 0,
      j['d'] ?? 0,
      j['c'] ?? 0,
      DateTime.fromMillisecondsSinceEpoch(j['t'] ?? 0));
}

/// Whisper sometimes gets stuck on silence or noise and repeats one phrase
/// many times. Collapse any run of 3+ identical consecutive phrases (1 to 16
/// words; 4+ for a single word) down to one.
String collapseRepeats(String text) {
  final words = text.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.length < 4) return text.trim();
  final key = [
    for (final w in words)
      w.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '')
  ];
  final out = <String>[];
  var i = 0;
  while (i < words.length) {
    var collapsed = false;
    for (var n = 16; n >= 1; n--) {
      if (i + 2 * n > words.length) continue;
      var reps = 1;
      while (i + (reps + 1) * n <= words.length) {
        var same = true;
        for (var k = 0; k < n; k++) {
          if (key[i + k] != key[i + reps * n + k]) {
            same = false;
            break;
          }
        }
        if (!same) break;
        reps++;
      }
      if (reps >= (n == 1 ? 4 : 3)) {
        out.addAll(words.sublist(i, i + n));
        i += reps * n;
        collapsed = true;
        break;
      }
    }
    if (!collapsed) out.add(words[i++]);
  }
  return out.join(' ');
}

class SR116Recording {
  SR116Recording({
    required this.id,
    required this.recordedAt,
    required this.durationSec,
    required this.wavPath,
    this.transcript,
    this.language,
    this.kind,
    this.sentToHermes = false,
  });

  final String id;
  final DateTime recordedAt;
  double durationSec;
  final String wavPath;
  String? transcript;
  String? language;

  /// How it was captured: 'ptt' (live push-to-talk stream) or 'ring'
  /// (recorded on the ring, pulled by sync). Null for older recordings.
  final String? kind;
  bool sentToHermes;

  Map<String, dynamic> toJson() => {
        'id': id,
        't': recordedAt.millisecondsSinceEpoch,
        'dur': durationSec,
        'wav': wavPath,
        'transcript': transcript,
        'lang': language,
        if (kind != null) 'kind': kind,
        if (sentToHermes) 'hermes': true,
      };

  static SR116Recording fromJson(Map<String, dynamic> j) => SR116Recording(
        id: j['id'],
        recordedAt: DateTime.fromMillisecondsSinceEpoch(j['t']),
        durationSec: (j['dur'] as num).toDouble(),
        wavPath: j['wav'],
        transcript: j['transcript'],
        language: j['lang'],
        kind: j['kind'],
        sentToHermes: j['hermes'] == true,
      );
}

class SR116Reading {
  SR116Reading(this.at, this.value);
  final DateTime at;
  final int value;
  Map<String, dynamic> toJson() => {'t': at.millisecondsSinceEpoch, 'v': value};
  static SR116Reading fromJson(Map<String, dynamic> j) =>
      SR116Reading(DateTime.fromMillisecondsSinceEpoch(j['t']), j['v']);
}

class SR116Store extends ChangeNotifier {
  final List<SR116Recording> recordings = [];
  final List<SR116Reading> heartRate = [];
  final List<SR116Reading> spo2 = [];

  /// Ring battery % over time (oldest first), for drain-rate testing.
  final List<SR116Reading> batteryLog = [];
  void addBatteryReading(int pct) {
    final now = DateTime.now();
    if (batteryLog.isNotEmpty &&
        now.difference(batteryLog.last.at) < const Duration(minutes: 4) &&
        batteryLog.last.value == pct) {
      return; // no change since a moment ago
    }
    batteryLog.add(SR116Reading(now, pct));
    if (batteryLog.length > 3000) batteryLog.removeRange(0, batteryLog.length - 3000);
    save();
    notifyListeners();
  }

  /// Drain in %/hour over the last [window], from the oldest and newest
  /// readings in it; null if there isn't enough data (needs >= 30 min and a
  /// drop of at least 1%, ignoring charging).
  double? batteryDrainPerHour({Duration window = const Duration(hours: 3)}) {
    if (batteryLog.length < 2) return null;
    final cutoff = DateTime.now().subtract(window);
    final pts = [for (final r in batteryLog) if (r.at.isAfter(cutoff)) r];
    if (pts.length < 2) return null;
    // Only the span since the last charge (a rise means it was charging).
    var start = 0;
    for (var i = 1; i < pts.length; i++) {
      if (pts[i].value > pts[i - 1].value) start = i;
    }
    final a = pts[start], b = pts.last;
    final hrs = b.at.difference(a.at).inSeconds / 3600.0;
    if (hrs < 0.5) return null;
    return (a.value - b.value) / hrs;
  }
  SR116Activity? activity;
  // Daily step rollover — guarantees a midnight reset even if the ring's own
  // counter doesn't (it over-counts hand motion and only got a correct clock on
  // 2026-11-27). Works whether the ring resets at its midnight or keeps a
  // running total.
  int _stepBaseline = 0; // ring count at the start of today
  String _stepBaselineDay = '';
  int _stepPrevDayLast = 0; // last ring count seen on the previous tracked day

  /// Ring-clock seconds before which stored ring history is ignored. Set once
  /// when the app first switches the ring to LOCAL time: anything older was
  /// stamped in UTC and would decode shifted by the timezone offset.
  /// = max(utcNow, localNow) at the switch, so no UTC-stamped record passes.
  int ringHistCutoff = 0;

  /// Ring-mic push-to-talk (long mic) enabled — persisted.
  bool ringMicPtt = false;

  /// Send short ring push-to-talk clips to Hermes via the Kerv voice bridge.
  /// (Pairing state + device key live natively in Android Keystore.)
  bool hermesEnabled = false;
  bool _purgeLegacy = false;

  /// V132 tap-remote gestures (shortVideoControl): 1 tap / 2 taps -> HID.
  bool tapRemote = false;
  void setTapRemote(bool v) {
    tapRemote = v;
    save();
    notifyListeners();
  }
  void setHermesEnabled(bool v) {
    hermesEnabled = v;
    save();
    notifyListeners();
  }
  void setRingHistCutoff(int secs) {
    ringHistCutoff = secs;
    save();
  }
  List<SleepSegment> sleep = [];

  int get todaySteps {
    final a = activity;
    if (a == null) return 0;
    return (a.steps - _stepBaseline).clamp(0, 1 << 30);
  }

  int get todayDistanceM {
    final a = activity;
    if (a == null || a.steps == 0) return 0;
    return (a.distanceM * todaySteps / a.steps).round();
  }

  int get todayCalories {
    final a = activity;
    if (a == null || a.steps == 0) return 0;
    return (a.calories * todaySteps / a.steps).round();
  }
  bool autoTranscribe = true;
  bool autoHr = false;

  /// Minutes between automatic heart-rate/SpO2 readings. The stock ring
  /// firmware accepts 5 or more as given; anything lower it replaces with 15.
  int autoHrMinutes = 5;
  bool backgroundSync = false; // keep syncing via a foreground service
  void setBackgroundSync(bool v) {
    backgroundSync = v;
    save();
  }

  // Ring settings pushed on connect.
  int stepGoal = 8000;
  bool is24h = true;
  int wearHand = 0; // 0 = left, 1 = right
  int ledBrightness = 100; // 0-100
  void setStepGoal(int v) {
    stepGoal = v.clamp(500, 100000);
    save();
  }

  void setTimeFormat24(bool v) {
    is24h = v;
    save();
  }

  void setWearHand(int v) {
    wearHand = v;
    save();
  }
  // Wearer profile the ring uses to compute calories/distance (setUserInfo 0x02).
  int? profileGender; // 0 = female, 1 = male
  int? profileAge; // years
  int? profileHeightCm;
  int? profileWeightKg;
  bool get hasProfile =>
      profileGender != null &&
      profileAge != null &&
      profileHeightCm != null &&
      profileWeightKg != null;

  // Pairing: the one ring this app talks to, and the random 12-byte app id we
  // bind it with (setAppInfo 0x1A). The id is random — it identifies nothing.
  String? pairedRingId; // BLE remoteId (MAC on Android)
  String? pairedRingName;
  DateTime? lastSyncAt;
  void markSynced() {
    lastSyncAt = DateTime.now();
    save();
  }

  // Persisted device metadata (shown in Settings even while disconnected).
  int? devFw;
  String? devMac;
  int? devModel;
  int? devMfr;
  int? devSuota;
  String? get devProjectCode =>
      (devModel != null && devMfr != null) ? '$devModel-$devMfr' : null;
  void setDeviceInfo({int? fw, String? mac, int? model, int? mfr, int? suota}) {
    if (fw != null) devFw = fw;
    if (mac != null) devMac = mac;
    if (model != null) devModel = model;
    if (mfr != null) devMfr = mfr;
    if (suota != null) devSuota = suota;
    save();
  }
  String? _appIdHex;
  bool get isPaired => pairedRingId != null;

  List<int> get appId {
    if (_appIdHex == null || _appIdHex!.length != 24) {
      final r = Random.secure();
      _appIdHex = List.generate(12, (_) => r.nextInt(256))
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      save();
    }
    return [
      for (var i = 0; i < 24; i += 2)
        int.parse(_appIdHex!.substring(i, i + 2), radix: 16)
    ];
  }

  void setPairedRing(String? id, String? name) {
    pairedRingId = id;
    pairedRingName = name;
    save();
  }
  bool loaded = false;
  Timer? _saveTimer;

  Future<File> _file() async {
    final d = await getApplicationDocumentsDirectory();
    return File('${d.path}/sr116_data.json');
  }

  Future<Directory> recordingsDir() async {
    final d = await getApplicationDocumentsDirectory();
    final r = Directory('${d.path}/sr116_recordings');
    if (!await r.exists()) await r.create(recursive: true);
    return r;
  }

  Future<void> load() async {
    try {
      final f = await _file();
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        recordings
          ..clear()
          ..addAll((j['recordings'] as List? ?? [])
              .map((e) => SR116Recording.fromJson(e)));
        // Clean up repeated-phrase loops in transcripts saved by older builds.
        for (final r in recordings) {
          final t = r.transcript;
          if (t != null && t.length > 40) r.transcript = collapseRepeats(t);
        }
        heartRate
          ..clear()
          ..addAll(
              (j['hr'] as List? ?? []).map((e) => SR116Reading.fromJson(e)));
        spo2
          ..clear()
          ..addAll(
              (j['spo2'] as List? ?? []).map((e) => SR116Reading.fromJson(e)));
        activity =
            j['activity'] != null ? SR116Activity.fromJson(j['activity']) : null;
        sleep = (j['sleep'] as List? ?? [])
            .map((e) => SleepSegment.fromJson(e))
            .toList();
        autoTranscribe = j['autoTranscribe'] ?? true;
        autoHr = j['autoHr'] ?? false;
        autoHrMinutes = j['autoHrMin'] ?? 5;
        backgroundSync = j['bgSync'] ?? false;
        stepGoal = j['stepGoal'] ?? 8000;
        is24h = j['is24h'] ?? true;
        wearHand = j['wearHand'] ?? 0;
        ledBrightness = j['ledBright'] ?? 100;
        profileGender = j['pGender'];
        profileAge = j['pAge'];
        profileHeightCm = j['pHeight'];
        profileWeightKg = j['pWeight'];
        _stepBaseline = j['stBase'] ?? 0;
        _stepBaselineDay = j['stBaseDay'] ?? '';
        _stepPrevDayLast = j['stPrev'] ?? 0;
        ringHistCutoff = j['ringCut'] ?? 0;
        batteryLog
          ..clear()
          ..addAll([
            for (final e in (j['battLog'] as List? ?? const []))
              SR116Reading.fromJson(Map<String, dynamic>.from(e))
          ]);
        ringMicPtt = j['ringMic'] ?? false;
        hermesEnabled = j['hermesOn'] ?? false;
        tapRemote = j['tapRemote'] ?? false;
        // Gemini integration removed: rewrite the file now so the old Gemini
        // API key/settings don't linger on disk.
        if (j.containsKey('gemKey') || j.containsKey('gemOn')) _purgeLegacy = true;
        pairedRingId = j['pairId'];
        pairedRingName = j['pairName'];
        _appIdHex = j['appId'];
        lastSyncAt = j['lastSync'] != null
            ? DateTime.fromMillisecondsSinceEpoch(j['lastSync'])
            : null;
        devFw = j['devFw'];
        devMac = j['devMac'];
        devModel = j['devModel'];
        devMfr = j['devMfr'];
        devSuota = j['devSuota'];
      }
    } catch (e) {
      debugPrint('SR116Store load failed: $e');
    }
    loaded = true;
    if (_purgeLegacy) {
      _purgeLegacy = false;
      save();
    }
    notifyListeners();
  }

  Map<String, dynamic> _toJson() => {
        'recordings': recordings.map((r) => r.toJson()).toList(),
        'hr': heartRate.map((r) => r.toJson()).toList(),
        'spo2': spo2.map((r) => r.toJson()).toList(),
        'activity': activity?.toJson(),
        'sleep': sleep.map((s) => s.toJson()).toList(),
        'autoTranscribe': autoTranscribe,
        'autoHr': autoHr,
        'autoHrMin': autoHrMinutes,
        'bgSync': backgroundSync,
        'stepGoal': stepGoal,
        'is24h': is24h,
        'wearHand': wearHand,
        'ledBright': ledBrightness,
        'pGender': profileGender,
        'pAge': profileAge,
        'pHeight': profileHeightCm,
        'pWeight': profileWeightKg,
        'stBase': _stepBaseline,
        'stBaseDay': _stepBaselineDay,
        'stPrev': _stepPrevDayLast,
        'ringCut': ringHistCutoff,
        'battLog': [for (final r in batteryLog) r.toJson()],
        'ringMic': ringMicPtt,
        'hermesOn': hermesEnabled,
        'tapRemote': tapRemote,
        'pairId': pairedRingId,
        'pairName': pairedRingName,
        'appId': _appIdHex,
        'lastSync': lastSyncAt?.millisecondsSinceEpoch,
        'devFw': devFw,
        'devMac': devMac,
        'devModel': devModel,
        'devMfr': devMfr,
        'devSuota': devSuota,
      };

  void setProfile(
      {required int gender,
      required int age,
      required int heightCm,
      required int weightKg}) {
    profileGender = gender;
    profileAge = age;
    profileHeightCm = heightCm;
    profileWeightKg = weightKg;
    save();
  }

  void setAutoTranscribe(bool v) {
    autoTranscribe = v;
    save();
  }

  void setActivity(SR116Activity a) {
    activity = a;
    _rollStep(a.steps, a.at);
    save();
  }

  // Maintain the daily baseline so todaySteps resets at local midnight.
  void _rollStep(int raw, DateTime at) {
    final day = dayKey(at.toLocal());
    if (_stepBaselineDay.isEmpty) {
      _stepBaselineDay = day;
      _stepBaseline = 0;
    } else if (day != _stepBaselineDay) {
      // New day: if the ring's count dropped it reset too (start at 0),
      // otherwise subtract yesterday's final count so today begins at zero.
      _stepBaseline = raw < _stepPrevDayLast ? 0 : _stepPrevDayLast;
      _stepBaselineDay = day;
    } else if (raw < _stepBaseline) {
      _stepBaseline = raw; // ring reset mid-day — rebase
    }
    _stepPrevDayLast = raw;
  }

  /// Merge freshly synced sleep records into the stored history (the ring
  /// only holds 7 days; the phone keeps ~40). Same-start records are replaced.
  void setSleep(List<SleepSegment> segs) {
    final byStart = <int, SleepSegment>{
      for (final s in sleep) s.start.millisecondsSinceEpoch: s,
      for (final s in segs) s.start.millisecondsSinceEpoch: s,
    };
    final cutoff = DateTime.now().subtract(const Duration(days: 40));
    sleep = [
      for (final s in byStart.values)
        if (s.start.isAfter(cutoff)) s
    ]..sort((a, b) => a.start.compareTo(b.start));
    save();
    notifyListeners();
  }

  /// Merge history readings (from the ring's stored HR/SpO2 log), de-duping by
  /// timestamp, newest first.
  void mergeReadings(List<SR116Reading> hr, List<SR116Reading> sp) {
    void merge(List<SR116Reading> into, List<SR116Reading> add) {
      final seen = into.map((r) => r.at.millisecondsSinceEpoch).toSet();
      for (final r in add) {
        if (seen.add(r.at.millisecondsSinceEpoch)) into.add(r);
      }
      into.sort((a, b) => b.at.compareTo(a.at));
      if (into.length > 12000) into.removeRange(12000, into.length);
    }

    merge(heartRate, hr);
    merge(spo2, sp);
    save();
  }

  void save() {
    notifyListeners();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), () async {
      try {
        await (await _file()).writeAsString(jsonEncode(_toJson()));
      } catch (e) {
        debugPrint('SR116Store save failed: $e');
      }
    });
  }

  void addRecording(SR116Recording r) {
    recordings.insert(0, r);
    save();
  }

  Future<void> deleteRecording(SR116Recording r) async {
    recordings.removeWhere((x) => x.id == r.id);
    try {
      final f = File(r.wavPath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    save();
  }

  void markSentToHermes(String id) {
    for (final r in recordings) {
      if (r.id == id) r.sentToHermes = true;
    }
    save();
    notifyListeners();
  }

  /// Recordings no longer than [maxSec] (test taps, accidental holds).
  List<SR116Recording> shortClips(double maxSec) =>
      [for (final r in recordings) if (r.durationSec <= maxSec) r];

  Future<int> deleteShortClips(double maxSec) async {
    final victims = shortClips(maxSec);
    for (final r in victims) {
      await deleteRecording(r);
    }
    return victims.length;
  }

  /// A continuation piece was appended to this recording's WAV.
  void extendRecording(String id, double addSec) {
    final r = recordings.firstWhere((x) => x.id == id);
    r.durationSec += addSec;
    save();
    notifyListeners();
  }

  void appendTranscript(String id, String text) {
    if (text.trim().isEmpty) return;
    final r = recordings.firstWhere((x) => x.id == id);
    final cur = r.transcript ?? '';
    final add = collapseRepeats(text);
    r.transcript = cur.isEmpty ? add : '$cur $add';
    r.language ??= 'auto';
    save();
    notifyListeners();
  }

  void setTranscript(String id, String text, String? lang) {
    final r = recordings.firstWhere((x) => x.id == id);
    r.transcript = collapseRepeats(text);
    r.language = lang;
    save();
  }

  void addHeartRate(int v) {
    heartRate.insert(0, SR116Reading(DateTime.now(), v));
    save();
  }

  void addSpo2(int v) {
    spo2.insert(0, SR116Reading(DateTime.now(), v));
    save();
  }

  SR116Reading? get lastHr => heartRate.isEmpty ? null : heartRate.first;
  SR116Reading? get lastSpo2 => spo2.isEmpty ? null : spo2.first;
}
