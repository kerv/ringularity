// On-device speech-to-text for SR116 recordings via whisper.cpp (whisper_ggml).
// Fully on-device — audio never leaves the phone. The one-time model download
// fetches an open Whisper model (not user audio).
//
// whisper.cpp holds a single native context, so concurrent transcriptions
// collide. We serialize all requests through a queue (one at a time) and keep
// the model loaded between runs for speed.
import 'dart:io';
import 'dart:async';

import 'package:whisper_ggml/whisper_ggml.dart';

class SR116Transcriber {
  SR116Transcriber._();
  static final SR116Transcriber instance = SR116Transcriber._();

  final WhisperController _controller = WhisperController();
  static const WhisperModel _model = WhisperModel.base;
  bool _modelReady = false;
  Future<void> _queue = Future<void>.value();

  /// Transcribe a 16 kHz mono WAV at [wavPath]. Calls are serialized: if
  /// several are requested at once they run one after another, not in parallel.
  Future<String> transcribeWav(
    String wavPath, {
    void Function(String)? onStatus,
  }) {
    Future<String> task() async {
      if (!_modelReady) {
        onStatus?.call('Preparing Whisper model (one-time ~150MB)…');
        await _controller.downloadModel(_model);
        _modelReady = true;
      }
      onStatus?.call('Transcribing on-device…');
      final result = await _controller.transcribe(
        model: _model,
        audioPath: wavPath,
        lang: 'en',
        keepModelLoaded: true,
        onProgress: (p) => onStatus?.call('Transcribing… $p%'),
      );
      if (result == null) {
        throw Exception('Whisper returned no result');
      }
      // The plugin converts its input to "<path>.wav" and leaves it behind.
      try {
        await File('$wavPath.wav').delete();
      } catch (_) {}
      final text = result.transcription.text.trim();
      onStatus?.call('Done.');
      return text.isEmpty ? '(no speech detected)' : text;
    }

    // Chain onto the queue so only one transcription runs at a time.
    final result = _queue.then((_) => task());
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }
}
