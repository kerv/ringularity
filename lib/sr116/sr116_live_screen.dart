// Live transcription / translation. Uses the phone mic (matching the ring's
// "press-and-hold translate" online flow, which also uses the phone mic) and
// whisper.cpp's live streaming session — fully on-device, nothing leaves the
// phone. Tap the mic to start/stop; "Translate to English" uses Whisper's
// translate task.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:record/record.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

import '../r13/ui/r13_theme.dart';

const Color _accent = RC.hrv;

class SR116LiveScreen extends StatefulWidget {
  const SR116LiveScreen({super.key});
  @override
  State<SR116LiveScreen> createState() => _SR116LiveScreenState();
}

class _SR116LiveScreenState extends State<SR116LiveScreen> {
  final AudioRecorder _rec = AudioRecorder();
  final WhisperController _controller = WhisperController();

  WhisperLiveSession? _session;
  StreamSubscription<Uint8List>? _audioSub;
  StreamSubscription<String>? _partSub;

  bool _running = false;
  bool _busy = false;
  bool _translate = false;
  String _text = '';
  String _status = '';

  Future<void> _toggle() async {
    if (_running) {
      await _stop();
    } else {
      await _start();
    }
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _status = 'Preparing…';
      _text = '';
    });
    try {
      final perm = await _rec.hasPermission();
      debugPrint('SR116 live: mic permission = $perm');
      if (!perm) {
        setState(() => _status =
            'Microphone permission needed — enable it in Settings.');
        return;
      }
      setState(() => _status = 'Loading model…');
      final modelPath = await _controller.downloadModel(WhisperModel.base);

      final session = await startWhisperLiveSession(
        modelPath: modelPath,
        lang: _translate ? 'auto' : 'en',
        translate: _translate,
      );
      _session = session;
      _partSub = session.partials.listen((t) {
        if (mounted) setState(() => _text = t);
      });

      final stream = await _rec.startStream(const RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
      ));
      _audioSub = stream.listen(session.feed);

      setState(() {
        _running = true;
        _status = _translate ? 'Listening · translating…' : 'Listening…';
      });
    } catch (e, st) {
      debugPrint('SR116 live: start failed: $e\n$st');
      setState(() => _status = 'Failed: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stop() async {
    setState(() {
      _busy = true;
      _status = 'Finishing…';
    });
    try {
      await _rec.stop();
      await _audioSub?.cancel();
      final finalText = await _session?.stop();
      await _partSub?.cancel();
      _session = null;
      if (finalText != null && finalText.trim().isNotEmpty) {
        setState(() => _text = finalText.trim());
      }
      setState(() => _status = 'Stopped.');
    } catch (e) {
      setState(() => _status = 'Stop error: $e');
    } finally {
      if (mounted) {
        setState(() {
          _running = false;
          _busy = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _audioSub?.cancel();
    _partSub?.cancel();
    _rec.dispose();
    _session?.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GlowBackground(
      tint: _accent,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('LIVE', style: Txt.eyebrow),
              const SizedBox(height: 6),
              Text(_translate ? 'Translate' : 'Transcribe', style: Txt.title),
              const SizedBox(height: 16),
              RCard(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: _accent,
                  title: const Text('Translate to English', style: Txt.body),
                  subtitle: Text('Any language → English, on-device',
                      style: Txt.small),
                  value: _translate,
                  onChanged: _running ? null : (v) => setState(() => _translate = v),
                ),
              ),
              const SizedBox(height: 16),
              Expanded(
                child: RCard(
                  child: SingleChildScrollView(
                    reverse: true,
                    child: Text(
                      _text.isEmpty
                          ? (_running
                              ? 'Speak now…'
                              : 'Tap the mic and speak. Transcribed live, '
                                  'entirely on your phone.')
                          : _text,
                      style: _text.isEmpty
                          ? Txt.small
                          : Txt.body.copyWith(fontSize: 18, height: 1.5),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              if (_status.isNotEmpty)
                Center(child: Text(_status, style: Txt.small)),
              const SizedBox(height: 10),
              Center(
                child: GestureDetector(
                  onTap: _busy ? null : _toggle,
                  child: Container(
                    width: 84,
                    height: 84,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _running
                          ? RC.heart.withValues(alpha: 0.9)
                          : _accent.withValues(alpha: 0.9),
                      boxShadow: [
                        BoxShadow(
                            color: (_running ? RC.heart : _accent)
                                .withValues(alpha: 0.4),
                            blurRadius: 24,
                            spreadRadius: 2),
                      ],
                    ),
                    child: _busy
                        ? const Padding(
                            padding: EdgeInsets.all(28),
                            child: CircularProgressIndicator(
                                color: Colors.white, strokeWidth: 3))
                        : Icon(
                            _running ? Icons.stop_rounded : Icons.mic_rounded,
                            color: Colors.white,
                            size: 40),
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }
}
