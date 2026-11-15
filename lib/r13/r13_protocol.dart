// R13 (Manridy) ring protocol.
//
// Every command is a 20-byte write starting with 0xFC; every notification is
// 20 bytes whose first byte echoes the command. Layouts follow the
// manufacturer's ECTRI app (studied for interoperability, no code copied).

/// Sub-commands shared by the health-history commands.
class R13Sub {
  static const last = 0x00;
  static const historyData = 0x01;
  static const historyCount = 0x02;
}

/// Health metrics with BCD-timestamped history.
enum R13Metric {
  heartRate(0x0a, 'Heart rate', 'bpm'),
  spo2(0x12, 'Blood oxygen', '%'),
  stress(0x5d, 'Stress', ''),
  hrv(0x64, 'HRV', 'ms'),
  temperature(0x40, 'Temperature', '°C'),
  sleep(0x0c, 'Sleep', ''),
  steps(0x1a, 'Steps', '');

  const R13Metric(this.cmd, this.label, this.unit);
  final int cmd;
  final String label;
  final String unit;

  static R13Metric? fromCmd(int cmd) {
    for (final m in values) {
      if (m.cmd == cmd) return m;
    }
    return null;
  }
}

/// Live measurement types for FC 09.
enum R13Measure {
  stop(0),
  heartRate(2),
  spo2(6),
  stress(9),
  hrv(11);

  const R13Measure(this.code);
  final int code;
}

List<int> _pad(List<int> bytes) =>
    [...bytes, ...List<int>.filled(20 - bytes.length, 0)];

int _bcd(int n) => ((n ~/ 10) << 4) | (n % 10);
int _fromBcd(int b) => (b >> 4) * 10 + (b & 0x0f);
int _be(List<int> b) => b.fold(0, (v, x) => (v << 8) | (x & 0xff));

/// Gesture-control modes from ECTRI's HidTouchType / BleCmd.
enum R13Gesture {
  shortVideo('Short videos', [0x61, 3, 1]),
  book('Page turning', [0x61, 3, 2]),
  camera('Camera', [0x61, 3, 7]),
  music('Music', [0x61, 3, 10]),
  musicControl('Music control', [0x62, 3, 9, 0, 8]);

  const R13Gesture(this.label, this.body);
  final String label;
  final List<int> body;
}

class R13Commands {
  static List<int> battery() => _pad([0xfc, 0x0f, 0x06]);

  /// Firmware version and ID (ECTRI SystemReadDeviceInfo).
  static List<int> deviceInfo() => _pad([0xfc, 0x0f, 0x05]);

  /// Today's totals; flags 1=steps 2=distance 4=calories.
  static List<int> todayActivity() => _pad([0xfc, 0x03, 0x07]);

  static List<int> setClock(DateTime now) => _pad([
        0xfc,
        0x00,
        ...[
          now.year % 100,
          now.month,
          now.day,
          now.hour,
          now.minute,
          now.second,
          now.weekday % 7
        ].map(_bcd),
        0x55,
      ]);

  static List<int> health(R13Metric m, int sub) {
    if (m == R13Metric.steps) {
      // Step history uses 2 = count, 4 = data.
      return _pad([0xfc, m.cmd, sub == R13Sub.historyData ? 0x04 : 0x02]);
    }
    return _pad([0xfc, m.cmd, sub]);
  }

  /// Automatic sleep tracking: null reads the current setting.
  static List<int> sleepTracking([bool? on]) =>
      _pad([0xfc, 0x0f, 0x65, on == null ? 0 : 1, on == true ? 1 : 0]);

  /// Camera-remote mode (ECTRI `FC 19`): the ring may send shutter events.
  static List<int> cameraMode(bool enter) =>
      _pad([0xfc, 0x19, enter ? 0x81 : 0x80, 0]);

  /// Find-device alert (ECTRI WriteFindDevice). The R13 has no motor; it lights
  /// its screen.
  static List<int> findRing(bool on) => _pad([0xfc, 0x10, 0, on ? 1 : 0]);

  /// Gesture control (ECTRI "HID touch", FC 5E): the ring acts as a Bluetooth
  /// remote over its HID service once bonded. null turns it off.
  static List<int> gestureMode(R13Gesture? mode) {
    final body = List<int>.filled(17, 0);
    if (mode != null) body.setAll(0, mode.body);
    final b = [0xfc, 0x5e, ...body];
    final sum = b.fold<int>(0, (a, x) => a + x);
    return [...b, (-sum) & 0xff];
  }

  /// Ring clock display format (ECTRI WriteTimeFormat). Works on fw >= 1.4.0.
  static List<int> timeFormat({required bool h24}) =>
      _pad([0xfc, 0x18, 0, h24 ? 0 : 1]);

  static List<int> measure(R13Measure type) => _pad([0xfc, 0x09, type.code]);

  /// weight kg, height cm, sex 0 = male / 1 = female, age, strides in cm.
  static List<int> userProfile(
          {required int weightKg,
          required int heightCm,
          required int sex,
          required int age,
          int? walkStrideCm,
          int? runStrideCm}) =>
      _pad([
        0xfc,
        0x06,
        weightKg,
        heightCm,
        sex,
        age,
        0x55,
        walkStrideCm ?? (heightCm * 0.415).round(),
        runStrideCm ?? (heightCm * 0.6).round(),
      ]);

  static List<int> goals(
          {required int steps, int distanceM = 0, int calories = 0}) =>
      _pad([
        0xfc,
        0x07,
        0x0d,
        (steps >> 16) & 0xff,
        (steps >> 8) & 0xff,
        steps & 0xff,
        0,
        0,
        0,
        (distanceM >> 16) & 0xff,
        (distanceM >> 8) & 0xff,
        distanceM & 0xff,
        (calories >> 16) & 0xff,
        (calories >> 8) & 0xff,
        calories & 0xff,
      ]);

  /// Automatic heart-rate (and HRV) monitoring every [minutes].
  static List<int> autoHeartRate(
          {required bool on, required int minutes, bool hrv = true}) =>
      _pad([
        0xfc,
        0x22,
        1,
        0,
        on ? 1 : 0,
        (minutes >> 8) & 0xff,
        minutes & 0xff,
        0x55,
        hrv ? 1 : 0,
      ]);

  /// Automatic blood-oxygen monitoring between start and end (24h clock).
  static List<int> autoSpo2(
          {required bool on,
          required int minutes,
          int startH = 0,
          int startM = 0,
          int endH = 23,
          int endM = 59}) =>
      _pad([
        0xfc,
        0x63,
        1,
        on ? 1 : 0,
        (minutes >> 8) & 0xff,
        minutes & 0xff,
        _bcd(startH),
        _bcd(startM),
        _bcd(endH),
        _bcd(endM),
      ]);
}

// ---------------------------------------------------------------- parsing

sealed class R13Packet {
  const R13Packet();
}

class R13DeviceInfo extends R13Packet {
  const R13DeviceInfo(this.version, this.firmwareId);
  final String version;
  final String firmwareId; // vendor fw_id, e.g. "9042"
}

class R13Battery extends R13Packet {
  const R13Battery(this.percent, this.charging);
  final int percent;
  final bool charging;
}

class R13SleepTracking extends R13Packet {
  const R13SleepTracking(this.on);
  final bool on;
}

class R13Activity extends R13Packet {
  const R13Activity(this.steps, this.distanceM, this.calories);
  final int steps;
  final int distanceM;
  final int calories;
}

/// A count reply to a history request.
class R13HistoryCount extends R13Packet {
  const R13HistoryCount(this.metric, this.count);
  final R13Metric metric;
  final int count;
}

/// One reading, either from history or the "last" / live reply.
class R13Reading extends R13Packet {
  const R13Reading(this.metric, this.time, this.value,
      {required this.fromHistory,
      this.live = false,
      this.index,
      this.total,
      this.extra});
  final R13Metric metric;
  final DateTime time;
  final double value;
  final bool fromHistory;

  /// Streamed once a second during an on-demand measurement.
  final bool live;
  final int? index;
  final int? total;

  /// Calories / distance for step records.
  final Map<String, num>? extra;
}

/// End of one page of history (the ring sends at most 63 records per page).
class R13HistoryDone extends R13Packet {
  const R13HistoryDone(this.metric);
  final R13Metric metric;
}

class R13SleepSegment extends R13Packet {
  const R13SleepSegment(this.start, this.end, this.stage,
      {this.index, this.total});
  final DateTime start;
  final DateTime end;

  /// 1 deep, 2 light, 3 awake, 4 REM.
  final int stage;
  final int? index;
  final int? total;
}

class R13MeasureStatus extends R13Packet {
  const R13MeasureStatus(this.raw);
  final List<int> raw;
}

/// Ring-initiated camera event: a shutter tap, or the ring leaving camera mode.
class R13CameraEvent extends R13Packet {
  const R13CameraEvent({required this.exit});
  final bool exit;
}

class R13Unknown extends R13Packet {
  const R13Unknown(this.raw);
  final List<int> raw;
}

DateTime? _bcdTime(List<int> b) {
  try {
    final p = b.map(_fromBcd).toList();
    if (p[1] < 1 || p[1] > 12 || p[2] < 1 || p[2] > 31) return null;
    return DateTime(
        2000 + p[0], p[1], p[2], p[3], p[4], p.length > 5 ? p[5] : 0);
  } catch (_) {
    return null;
  }
}

class R13Parser {
  static R13Packet parse(List<int> d) {
    if (d.length < 12) return R13Unknown(d);
    final cmd = d[0];

    if (cmd == 0x0f && d[1] == 0x06) {
      return R13Battery(d[8], d[9] == 1);
    }
    if (cmd == 0x0f && d[1] == 0x05) {
      final version = '${d[7]}.${d[8]}.${d[9]}';
      // When d[10] == 0x55 the next two bytes are the BCD firmware id.
      final id = d[10] == 0x55
          ? d[11].toRadixString(16).padLeft(2, '0') +
              d[12].toRadixString(16).padLeft(2, '0')
          : '';
      return R13DeviceInfo(version, id);
    }
    if (cmd == 0x0f && d[1] == 0x65) return R13SleepTracking(d[3] == 1);
    if (cmd == 0x03) {
      return R13Activity(
          _be(d.sublist(2, 5)), _be(d.sublist(5, 8)), _be(d.sublist(8, 11)));
    }
    if (cmd == 0x09) return R13MeasureStatus(d);
    // The ring sends FC 19 itself: 00 81 = shutter tap, 80 = left camera mode.
    if (cmd == 0xfc && d[1] == 0x19) {
      if (d[2] == 0x80) return const R13CameraEvent(exit: true);
      if (d[3] == 0x81) return const R13CameraEvent(exit: false);
    }

    final metric = R13Metric.fromCmd(cmd);
    if (metric == null) return R13Unknown(d);
    final h = d.sublist(1); // ECTRI's iArr

    if (metric == R13Metric.steps) {
      final type = h[0];
      final sum = ((h[1] << 4) | (h[2] >> 4)) & 0xfff;
      final number = (((h[2] & 0xf) << 8) | h[3]) & 0xfff;
      if (type == 0x02) return R13HistoryCount(metric, sum);
      final secs = _be(h.sublist(13, 17));
      final utc = DateTime.fromMillisecondsSinceEpoch(secs * 1000, isUtc: true);
      final local =
          DateTime(utc.year, utc.month, utc.day, utc.hour, utc.minute);
      return R13Reading(metric, local, _be(h.sublist(4, 7)).toDouble(),
          fromHistory: type == 0x04,
          index: number,
          total: sum,
          extra: {
            'calories': _be(h.sublist(7, 10)),
            'distance': _be(h.sublist(10, 13)),
          });
    }

    if (metric == R13Metric.sleep) {
      final type = h[0];
      if (type == R13Sub.historyCount) return R13HistoryCount(metric, h[1]);
      if (type == 0x03) return R13HistoryDone(metric);
      if (type != R13Sub.historyData) return R13Unknown(d);
      final start = _bcdTime(h.sublist(3, 8));
      final end = _bcdTime(h.sublist(8, 13));
      if (start == null || end == null) return R13Unknown(d);
      return R13SleepSegment(start, end, h[15], index: h[2], total: h[1]);
    }

    final type = h[0];
    final sum = (h[1] << 8) | h[2];
    final number = (h[3] << 8) | h[4];
    if (type == R13Sub.historyCount) return R13HistoryCount(metric, sum);
    final time = _bcdTime(h.sublist(5, 11));
    if (time == null) return R13Unknown(d);
    final double value;
    switch (metric) {
      case R13Metric.spo2:
        final dec = h[12].toString();
        value = double.parse('${h[11]}.${dec[0]}');
      case R13Metric.temperature:
        final t = ((h[11] << 8) | h[12]) / 10.0;
        value = h[13] != 0 ? -t : t;
      default:
        value = h[11].toDouble();
    }
    return R13Reading(metric, time, value,
        fromHistory: type == R13Sub.historyData,
        live: type == 0x03,
        index: number,
        total: sum);
  }
}
