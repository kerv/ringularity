import 'package:flutter_application_1/r13/r13_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

// Packets below were captured from a real R13 on 2026-11-14.
void main() {
  test('battery', () {
    final p = R13Parser.parse(
        [15, 6, 26, 11, 14, 9, 49, 30, 100, 0, 0, 0, 51, 0, 4, 17, 102, 0, 0, 0]);
    expect((p as R13Battery).percent, 100);
  });

  test('today activity', () {
    final p = R13Parser.parse(
        [3, 7, 0, 0, 76, 0, 0, 63, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    p as R13Activity;
    expect([p.steps, p.distanceM, p.calories], [76, 63, 3]);
  });

  test('last heart rate with BCD time', () {
    final p = R13Parser.parse(
        [10, 0, 0, 0, 0, 0, 38, 17, 20, 9, 85, 3, 71, 0, 0, 0, 0, 0, 0, 0]);
    p as R13Reading;
    expect(p.value, 71);
    expect(p.time, DateTime(2026, 11, 14, 9, 55, 3));
    expect(p.fromHistory, false);
  });

  test('hourly step record', () {
    final p = R13Parser.parse(
        [26, 4, 3, 240, 36, 0, 0, 0, 0, 0, 0, 0, 0, 0, 105, 106, 194, 240, 60, 0]);
    p as R13Reading;
    expect(p.fromHistory, true);
    expect(p.total, 63);
    expect(p.index, 36);
    expect(p.time, DateTime(2026, 1, 16, 23));
  });

  test('commands are 20 bytes', () {
    for (final c in [
      R13Commands.battery(),
      R13Commands.todayActivity(),
      R13Commands.setClock(DateTime(2026, 11, 14, 9, 5, 7)),
      R13Commands.health(R13Metric.heartRate, R13Sub.historyCount),
      R13Commands.goals(steps: 8000),
      R13Commands.userProfile(weightKg: 80, heightCm: 180, sex: 0, age: 40),
      R13Commands.autoHeartRate(on: true, minutes: 10),
      R13Commands.autoSpo2(on: true, minutes: 60),
    ]) {
      expect(c.length, 20);
    }
    expect(R13Commands.setClock(DateTime(2026, 11, 14, 9, 5, 7)).sublist(0, 10),
        [0xfc, 0, 0x26, 0x11, 0x14, 0x09, 0x05, 0x07, 6, 0x55]);
    expect(R13Commands.health(R13Metric.steps, R13Sub.historyData)[2], 4);
  });

  test('live measurement sample', () {
    final p = R13Parser.parse(
        [10, 3, 0, 0, 0, 0, 38, 17, 20, 16, 22, 2, 56, 0, 0, 0, 0, 0, 0, 0]);
    p as R13Reading;
    expect(p.live, true);
    expect(p.value, 56);
    expect(p.time, DateTime(2026, 11, 14, 10, 16, 2));
  });

  test('ring camera events', () {
    final tap = R13Parser.parse(
        [252, 25, 0, 129, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    expect((tap as R13CameraEvent).exit, false);
    expect(R13Commands.cameraMode(true).sublist(0, 4), [0xfc, 0x19, 0x81, 0]);
  });
}
