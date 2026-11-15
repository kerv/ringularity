import 'package:flutter/services.dart';

/// Bridge to the Android accessibility service that performs swipes.
class RingScroll {
  static const _ch = MethodChannel('ringularity/scroll');

  static Future<bool> isEnabled() async =>
      await _ch.invokeMethod<bool>('isEnabled') ?? false;

  static Future<void> openSettings() => _ch.invokeMethod('openSettings');

  static Future<bool> swipe({required bool next}) async =>
      await _ch.invokeMethod<bool>('swipe', {'next': next}) ?? false;
}
