// Private voice messaging to Hermes through the Kerv voice bridge
// (https://kerv.net/voice/v1). All signing, key handling and HTTPS live in the
// native VoiceBridgeClient (Android Keystore, background thread); this is a
// thin Dart wrapper. Nothing sensitive (secrets, signatures, headers, bodies)
// is logged or kept here.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

enum HermesStage { idle, uploading, transcribing, thinking, complete, failed }

String hermesStageLabel(HermesStage s) => switch (s) {
      HermesStage.idle => 'Ready',
      HermesStage.uploading => 'Uploading…',
      HermesStage.transcribing => 'Transcribing…',
      HermesStage.thinking => 'Hermes is thinking…',
      HermesStage.complete => 'Complete',
      HermesStage.failed => 'Failed',
    };

class HermesExchange {
  HermesExchange(this.at, this.transcript, this.response);
  final DateTime at;
  final String transcript;
  final String response;
}

class HermesResult {
  HermesResult(this.transcript, this.response);
  final String transcript;
  final String response;
}

class HermesBridge {
  HermesBridge._();
  static final HermesBridge instance = HermesBridge._();

  static const _ch = MethodChannel('ringularity/voice');
  static const _tts = MethodChannel('ringularity/tts');

  Future<bool> isEnrolled() async =>
      (await _ch.invokeMethod<bool>('isEnrolled')) ?? false;

  /// One-time enrollment. Returns 'enrolled' or 'already_enrolled'.
  /// The caller must drop its own copy of [secret] immediately after.
  Future<String> enroll(String secret) async =>
      (await _ch.invokeMethod<String>('enroll', {'secret': secret})) ?? '';

  Future<void> resetPairing() => _ch.invokeMethod('reset');

  Future<String> selfTest() async =>
      (await _ch.invokeMethod<String>('selfTest')) ?? '';

  /// Upload [wavPath], then poll every 1.5 s (up to 5 min) until the job is
  /// completed/failed. [onStage] reports progress.
  Future<HermesResult> ask(String wavPath,
      {required void Function(HermesStage) onStage}) async {
    onStage(HermesStage.uploading);
    final job = jsonDecode(await _ch.invokeMethod<String>(
            'submit', {'path': wavPath, 'mime': 'audio/wav'}) ??
        '{}') as Map<String, dynamic>;
    final id = job['id'] as String?;
    if (id == null || id.isEmpty) {
      throw PlatformException(code: 'http', message: 'Server returned no job id.');
    }
    final deadline = DateTime.now().add(const Duration(minutes: 5));
    var status = job['status'] as String? ?? 'queued';
    while (true) {
      switch (status) {
        case 'queued':
        case 'transcribing':
          onStage(HermesStage.transcribing);
        case 'thinking':
          onStage(HermesStage.thinking);
      }
      if (DateTime.now().isAfter(deadline)) {
        throw PlatformException(code: 'timeout', message: 'Hermes took too long (5 min).');
      }
      await Future.delayed(const Duration(milliseconds: 1500));
      final j = jsonDecode(await _ch.invokeMethod<String>('poll', {'id': id}) ?? '{}')
          as Map<String, dynamic>;
      status = j['status'] as String? ?? status;
      if (status == 'completed') {
        return HermesResult((j['transcript'] ?? '').toString().trim(),
            (j['response'] ?? '').toString().trim());
      }
      if (status == 'failed') {
        throw PlatformException(
            code: 'job_failed', message: (j['error'] ?? 'Job failed').toString());
      }
    }
  }

  Future<void> speak(String text) async {
    try {
      await _tts.invokeMethod('speak', {'text': text});
    } catch (_) {}
  }

  /// Short haptic cue (works in the background: native notification-usage
  /// vibration).
  Future<void> vibrate(List<int> patternMs) async {
    try {
      await _tts.invokeMethod('vibrate', {'pattern': patternMs});
    } catch (_) {}
  }

  Future<void> stopSpeaking() async {
    try {
      await _tts.invokeMethod('stop');
    } catch (_) {}
  }
}
