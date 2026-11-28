// Ring press-and-hold → hands-free translation. The ring sends a 0x28 gesture
// (down/up); while held we record the PHONE mic, and on release we translate
// the clip on-device (whisper translate task) and show it in an overlay.
// (The ring itself only sends the trigger, not audio — see SR116_PROTOCOL.md.)
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:record/record.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

import '../r13/ui/r13_theme.dart';
import 'sr116_service.dart';

enum _Phase { idle, listening, translating, result }

class PressHoldTranslator extends StatefulWidget {
  const PressHoldTranslator(
      {super.key, required this.service, required this.child});
  final SR116Service service;
  final Widget child;
  @override
  State<PressHoldTranslator> createState() => _PressHoldTranslatorState();
}

class _PressHoldTranslatorState extends State<PressHoldTranslator> {
  final AudioRecorder _rec = AudioRecorder();
  final WhisperController _whisper = WhisperController();
  final BytesBuilder _pcm = BytesBuilder();
  StreamSubscription<Uint8List>? _audioSub;
  _Phase _phase = _Phase.idle;
  String _text = '';
  Timer? _hide;

  @override
  void initState() {
    super.initState();
    widget.service.onPressHold = _onPressHold;
  }

  @override
  void dispose() {
    if (identical(widget.service.onPressHold, _onPressHold)) {
      widget.service.onPressHold = null;
    }
    _audioSub?.cancel();
    _rec.dispose();
    _hide?.cancel();
    super.dispose();
  }

  void _onPressHold(bool down) => down ? _start() : _stop();

  Future<void> _start() async {
    _hide?.cancel();
    if (_phase == _Phase.listening) return;
    if (!await _rec.hasPermission()) {
      setState(() {
        _phase = _Phase.result;
        _text = 'Microphone permission needed for translation.';
      });
      _scheduleHide();
      return;
    }
    _pcm.clear();
    try {
      final stream = await _rec.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
      ));
      _audioSub = stream.listen(_pcm.add);
      setState(() {
        _phase = _Phase.listening;
        _text = '';
      });
    } catch (e) {
      setState(() {
        _phase = _Phase.result;
        _text = 'Mic error: $e';
      });
      _scheduleHide();
    }
  }

  Future<void> _stop() async {
    if (_phase != _Phase.listening) return;
    try {
      await _rec.stop();
    } catch (_) {}
    await _audioSub?.cancel();
    final bytes = _pcm.toBytes();
    if (bytes.length < 16000) {
      // < ~0.5s of audio — ignore accidental taps.
      setState(() => _phase = _Phase.idle);
      return;
    }
    setState(() => _phase = _Phase.translating);
    try {
      final modelPath = await _whisper.downloadModel(WhisperModel.base);
      final session = await startWhisperLiveSession(
        modelPath: modelPath,
        lang: 'auto',
        translate: true,
        keepModelLoaded: true,
      );
      session.partials.listen((t) {
        if (mounted && _phase == _Phase.translating) setState(() => _text = t);
      });
      session.feed(bytes);
      final finalText = await session.stop();
      setState(() {
        _phase = _Phase.result;
        _text = finalText.trim().isEmpty ? '(no speech detected)' : finalText.trim();
      });
    } catch (e) {
      setState(() {
        _phase = _Phase.result;
        _text = 'Translate failed: $e';
      });
    }
    _scheduleHide();
  }

  void _scheduleHide() {
    _hide?.cancel();
    _hide = Timer(const Duration(seconds: 7), () {
      if (mounted) setState(() => _phase = _Phase.idle);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Stack(children: [
      widget.child,
      if (_phase != _Phase.idle)
        Positioned(left: 16, right: 16, bottom: 24, child: _overlay()),
    ]);
  }

  Widget _overlay() {
    final listening = _phase == _Phase.listening;
    final translating = _phase == _Phase.translating;
    final color = listening ? RC.heart : RC.hrv;
    final status = listening
        ? 'Listening… release the ring to translate'
        : translating
            ? 'Translating…'
            : 'Translation';
    return Material(
      color: RC.cardHi,
      borderRadius: BorderRadius.circular(20),
      elevation: 8,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withValues(alpha: 0.5)),
        ),
        padding: const EdgeInsets.all(18),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            if (translating)
              SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: color),
              )
            else
              Icon(listening ? Icons.mic_rounded : Icons.translate_rounded,
                  color: color, size: 20),
            const SizedBox(width: 10),
            Expanded(
                child: Text(status.toUpperCase(),
                    style: Txt.eyebrow.copyWith(color: color))),
          ]),
          if (_text.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(_text, style: Txt.body.copyWith(fontSize: 17, height: 1.4)),
          ],
        ]),
      ),
    );
  }
}
