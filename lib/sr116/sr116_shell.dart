// SR116 recorder-ring experience. Tabs: Record · Health · Activity · Settings.
// Fully on-device.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:provider/provider.dart';

import 'sr116_theme.dart';
import 'sr116_service.dart';
import 'sr116_store.dart';
import 'sr116_hermes.dart';
import 'sr116_insights.dart';
import 'sr116_transcriber.dart';

const Color _accent = RC.hrv; // purple — the recorder's signature colour

class SR116Shell extends StatefulWidget {
  const SR116Shell({super.key});
  @override
  State<SR116Shell> createState() => _SR116ShellState();
}

class _SR116ShellState extends State<SR116Shell> with WidgetsBindingObserver {
  int index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final svc = context.read<SR116Service>();
      final store = context.read<SR116Store>();
      svc.startAutoConnect();
      // Android only allows starting the foreground service while the app is
      // visible, so apply it here once settings have loaded (the call inside
      // startAutoConnect can run before the store is loaded).
      for (var i = 0; i < 50 && !store.loaded; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
      }
      svc.applyBackgroundSync();
      svc.refreshHermesPairing();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Re-assert the foreground service whenever the app comes to the front.
    final svc = context.read<SR116Service>();
    svc.appVisible = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      svc.applyBackgroundSync();
      if (svc.isConnected) svc.refreshActivity(quiet: true);
    }
  }

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light.copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: RC.bg),
        child: Theme(
          data: sr116Theme(),
          child: Scaffold(
            backgroundColor: RC.bg,
            body: IndexedStack(index: index, children: const [
              _HealthTab(),
              _ActivityTab(),
              _RecordTab(),
              _SettingsTab(),
            ]),
            bottomNavigationBar: DecoratedBox(
              decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: RC.line, width: 0.5))),
              child: NavigationBar(
                selectedIndex: index,
                onDestinationSelected: (i) {
                  setState(() => index = i);
                  // Refresh today's steps when opening Health/Activity.
                  if (i == 0 || i == 1) {
                    context.read<SR116Service>().refreshActivity(quiet: true);
                  }
                },
                labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                destinations: const [
                  NavigationDestination(
                      icon: Icon(Icons.favorite_border_rounded),
                      selectedIcon: Icon(Icons.favorite_rounded),
                      label: 'Health'),
                  NavigationDestination(
                      icon: Icon(Icons.directions_walk_rounded),
                      label: 'Activity'),
                  NavigationDestination(
                      icon: Icon(Icons.mic_none_rounded),
                      selectedIcon: Icon(Icons.mic_rounded),
                      label: 'Voice'),
                  NavigationDestination(
                      icon: Icon(Icons.tune_rounded), label: 'Settings'),
                ],
              ),
            ),
          ),
        ),
      );
}

// ---------------------------------------------------------------- shared bits
class _Header extends StatelessWidget {
  const _Header({required this.eyebrow, required this.title});
  final String eyebrow;
  final String title;
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final store = context.watch<SR116Store>();
    final busy = svc.status != SR116Status.idle &&
        svc.status != SR116Status.connected;
    final connected = svc.isConnected;
    final synced = store.lastSyncAt;
    // The ring disconnects when idle by design, so a dropped link after a sync
    // isn't an error — surface the last sync instead of a scary "Not connected".
    final dot = connected
        ? RC.readiness
        : busy
            ? _accent
            : (synced != null ? RC.readiness.withValues(alpha: 0.55) : RC.faint);
    final label = connected
        ? (svc.batteryPercent != null
            ? 'Connected · ${svc.batteryPercent}%'
            : 'Connected')
        : busy
            ? 'Working…'
            : (synced != null
                ? 'Synced ${ago(synced)}'
                : (store.isPaired ? 'Ring idle' : 'Not paired'));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Row(children: [
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                  color: RC.card.withValues(alpha: 0.8),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: RC.line)),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (busy)
                  const SizedBox.square(
                      dimension: 10,
                      child:
                          CircularProgressIndicator(strokeWidth: 2, color: _accent))
                else
                  Container(
                      width: 8,
                      height: 8,
                      decoration:
                          BoxDecoration(color: dot, shape: BoxShape.circle)),
                const SizedBox(width: 8),
                Text(label, style: Txt.small.copyWith(color: RC.text)),
              ]),
            ),
            const Spacer(),
            if (!connected && !busy)
              TextButton(
                  onPressed: () => svc.connect(),
                  child: const Text('Connect',
                      style: TextStyle(color: _accent))),
          ]),
        ),
        const SizedBox(height: 18),
        Text(eyebrow.toUpperCase(), style: Txt.eyebrow),
        const SizedBox(height: 6),
        Text(title, style: Txt.title),
      ],
    );
  }
}

class _StatusLine extends StatelessWidget {
  const _StatusLine({this.measurementsOnly = false});

  /// On the Health tab only show measurement progress/results, not unrelated
  /// status such as recording sync messages.
  final bool measurementsOnly;
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    if (svc.lastMessage.isEmpty) return const SizedBox.shrink();
    if (measurementsOnly) {
      final m = svc.lastMessage.toLowerCase();
      final relevant = svc.status == SR116Status.measuring ||
          m.contains('heart rate') ||
          m.contains('blood oxygen') ||
          m.contains('measur') ||
          m.contains('spo2');
      if (!relevant) return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text(svc.lastMessage, style: Txt.small),
    );
  }
}

// ---------------------------------------------------------------- Record tab
class _RecordTab extends StatelessWidget {
  const _RecordTab();
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final store = context.watch<SR116Store>();
    final syncing = svc.status == SR116Status.syncing;
    return GlowBackground(
      tint: _accent,
      child: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: () => context.read<SR116Service>().syncAll(),
          color: RC.hrv,
          backgroundColor: RC.card,
          child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
          children: [
            const _Header(eyebrow: 'Ring', title: 'Voice'),
            const SizedBox(height: 24),
            const _AssistantCard(),
            RCard(
              onTap: syncing ? null : () => svc.syncRecordings(),
              padding: const EdgeInsets.all(22),
              child: Row(children: [
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                      color: _accent.withValues(alpha: 0.15),
                      shape: BoxShape.circle),
                  child: syncing
                      ? const Padding(
                          padding: EdgeInsets.all(14),
                          child: CircularProgressIndicator(
                              strokeWidth: 2.5, color: _accent))
                      : const Icon(Icons.sync_rounded, color: _accent),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          !store.isPaired
                              ? 'Pair your ring'
                              : (syncing ? 'Syncing…' : 'Sync from ring'),
                          style: Txt.h2),
                      const SizedBox(height: 4),
                      Text(
                          !store.isPaired
                              ? 'Go to Settings → Pair a ring to get started.'
                              : 'Recordings made on the ring arrive here '
                                  'automatically. Tap to sync now.',
                          style: Txt.small),
                    ],
                  ),
                ),
              ]),
            ),
            const _StatusLine(),
            const SizedBox(height: 14),
            const _GestureCard(),
            SectionTitle('Recordings',
                trailing: store.recordings.isEmpty
                    ? null
                    : Builder(builder: (ctx) {
                        final t = store.recordings
                            .fold<double>(0, (s, r) => s + r.durationSec)
                            .round();
                        final mmss = t >= 3600
                            ? '${t ~/ 3600}h ${(t % 3600) ~/ 60}m'
                            : '${t ~/ 60}m ${t % 60}s';
                        final short = store.shortClips(_shortClipSec).length;
                        return Row(mainAxisSize: MainAxisSize.min, children: [
                          Text('${store.recordings.length} · $mmss',
                              style: Txt.small),
                          if (short > 0)
                            TextButton(
                              style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  foregroundColor: _accent),
                              onPressed: () => _confirmCleanUp(ctx, short),
                              child: const Text('Clean up'),
                            ),
                        ]);
                      })),
            if (store.recordings.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 40),
                child: Center(
                    child: Text('No recordings yet.', style: Txt.small)),
              )
            else
              ..._groupedRecordings(store),
          ],
        ),
        ),
      ),
    );
  }
}

class _RecordingCard extends StatefulWidget {
  const _RecordingCard({super.key, required this.rec});
  final SR116Recording rec;
  @override
  State<_RecordingCard> createState() => _RecordingCardState();
}

class _RecordingCardState extends State<_RecordingCard> {
  static final AudioPlayer _player = AudioPlayer();
  /// Id of the recording the shared player is on (playing or paused).
  static final ValueNotifier<String?> _active = ValueNotifier(null);
  bool _playing = false;
  bool _transcribing = false;
  Duration _pos = Duration.zero;
  double? _drag; // seconds, while the user drags the slider
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<void>? _doneSub;

  bool get _isActive => _active.value == widget.rec.id;

  @override
  void initState() {
    super.initState();
    _active.addListener(_onActiveChanged);
    _posSub = _player.onPositionChanged.listen((p) {
      if (_isActive && mounted && _drag == null) setState(() => _pos = p);
    });
    _doneSub = _player.onPlayerComplete.listen((_) {
      if (!_isActive) return;
      _active.value = null;
    });
  }

  void _onActiveChanged() {
    if (!mounted) return;
    if (!_isActive && (_playing || _pos != Duration.zero)) {
      setState(() {
        _playing = false;
        _pos = Duration.zero;
      });
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _active.removeListener(_onActiveChanged);
    _posSub?.cancel();
    _doneSub?.cancel();
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_isActive) {
      if (_playing) {
        await _player.pause();
      } else {
        await _player.resume();
      }
      setState(() => _playing = !_playing);
      return;
    }
    await _player.stop();
    _active.value = widget.rec.id;
    await _player.play(DeviceFileSource(widget.rec.wavPath));
    if (mounted) setState(() => _playing = true);
  }

  Future<void> _seekTo(double sec) async {
    final max = widget.rec.durationSec;
    final t = sec.clamp(0.0, max > 0.5 ? max - 0.5 : 0.0);
    await _player.seek(Duration(milliseconds: (t * 1000).round()));
    if (mounted) setState(() => _pos = Duration(milliseconds: (t * 1000).round()));
  }

  static String _mmss(double sec) {
    final s = sec.round();
    final h = s ~/ 3600, m = (s % 3600) ~/ 60;
    return h > 0 ? '$h:${_2(m)}:${_2(s % 60)}' : '$m:${_2(s % 60)}';
  }

  Widget _seekBar() {
    final dur = widget.rec.durationSec;
    final cur = (_drag ?? _pos.inMilliseconds / 1000.0).clamp(0.0, dur);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(children: [
        IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.replay_10_rounded, color: RC.muted),
          onPressed: () => _seekTo(cur - 10),
        ),
        Text(_mmss(cur), style: Txt.small),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape:
                    const RoundSliderOverlayShape(overlayRadius: 14)),
            child: Slider(
              value: cur,
              max: dur <= 0 ? 1 : dur,
              activeColor: _accent,
              inactiveColor: RC.line,
              onChanged: (v) => setState(() => _drag = v),
              onChangeEnd: (v) async {
                await _seekTo(v);
                if (mounted) setState(() => _drag = null);
              },
            ),
          ),
        ),
        Text(_mmss(dur), style: Txt.small),
        IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.forward_30_rounded, color: RC.muted),
          onPressed: () => _seekTo(cur + 30),
        ),
      ]),
    );
  }

  static const _files = MethodChannel('ringularity/files');

  /// "2026-12-03 11.06 ring recording" — safe as a file name.
  String _exportName() {
    final d = widget.rec.recordedAt;
    return '${d.year}-${_2(d.month)}-${_2(d.day)} ${_2(d.hour)}.${_2(d.minute)} '
        'ring recording';
  }

  Future<void> _onMenu(String action) async {
    final r = widget.rec;
    final store = context.read<SR116Store>();
    final messenger = ScaffoldMessenger.of(context);
    void say(String m) => messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(m)));
    final ext = r.wavPath.endsWith('.ogg') ? 'ogg' : 'wav';
    final mime = ext == 'ogg' ? 'audio/ogg' : 'audio/wav';
    try {
      switch (action) {
        case 'copy':
          await Clipboard.setData(ClipboardData(text: r.transcript ?? ''));
          say('Transcript copied');
        case 'save':
          final name = _exportName();
          final saved = await _files.invokeMethod<String>('saveToDownloads',
              {'path': r.wavPath, 'name': '$name.$ext', 'mime': mime});
          var extra = '';
          if (r.transcript != null && r.transcript!.isNotEmpty) {
            final tmp = File('${Directory.systemTemp.path}/$name.txt');
            await tmp.writeAsString(r.transcript!);
            await _files.invokeMethod<String>('saveToDownloads',
                {'path': tmp.path, 'name': '$name.txt', 'mime': 'text/plain'});
            try {
              await tmp.delete();
            } catch (_) {}
            extra = ' (with transcript)';
          }
          say('Saved to $saved$extra');
        case 'share':
          await SharePlus.instance.share(ShareParams(
            files: [XFile(r.wavPath, mimeType: mime, name: '${_exportName()}.$ext')],
            text: r.transcript,
          ));
        case 'delete':
          if (_isActive) await _player.stop();
          await store.deleteRecording(r);
      }
    } catch (e) {
      say('Could not ${action == 'save' ? 'save' : action}: $e');
    }
  }

  Future<void> _transcribe() async {
    final store = context.read<SR116Store>();
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _transcribing = true);
    final svc = context.read<SR116Service>();
    String? tmpWav;
    try {
      final (wavPath, temporary) = await svc.wavFor(widget.rec);
      if (temporary) tmpWav = wavPath;
      final text = await SR116Transcriber.instance.transcribeWav(
        wavPath,
        onStatus: (s) => messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(s))),
      );
      store.setTranscript(widget.rec.id, text, 'auto');
    } catch (e) {
      messenger.showSnackBar(
          SnackBar(content: Text('Transcription failed: $e')));
    } finally {
      for (final p in [tmpWav, if (tmpWav != null) '$tmpWav.wav']) {
        try {
          if (p != null) await File(p).delete();
        } catch (_) {}
      }
      if (mounted) setState(() => _transcribing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.rec;
    final store = context.watch<SR116Store>();
    final tags = <String>[
      _fmtDuration(r.durationSec),
      if (r.kind == 'ptt') 'Push-to-talk',
      if (r.kind == 'ring') 'On-ring',
      if (r.sentToHermes) 'Hermes',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Dismissible(
        key: ValueKey('rec-${r.id}'),
        direction: DismissDirection.endToStart,
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 24),
          decoration: BoxDecoration(
              color: RC.heart.withValues(alpha: 0.18),
              borderRadius: BorderRadius.circular(22)),
          child: const Icon(Icons.delete_outline_rounded, color: RC.heart),
        ),
        onDismissed: (_) => context.read<SR116Store>().deleteRecording(r),
        child: RCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                InkWell(
                  onTap: _toggle,
                  borderRadius: BorderRadius.circular(30),
                  child: Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                        color: _accent.withValues(alpha: 0.15),
                        shape: BoxShape.circle),
                    child: Icon(
                        _playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        color: _accent,
                        size: 28),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_fmtClock(r.recordedAt, store.is24h),
                          style: Txt.h2.copyWith(fontSize: 16)),
                      const SizedBox(height: 2),
                      Text(tags.join(' · '), style: Txt.small),
                    ],
                  ),
                ),
                IconButton(
                  icon: _transcribing
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _accent))
                      : const Icon(Icons.subtitles_outlined, color: RC.muted),
                  onPressed: _transcribing ? null : _transcribe,
                ),
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_vert_rounded, color: RC.muted),
                  color: RC.cardHi,
                  onSelected: _onMenu,
                  itemBuilder: (_) => [
                    if (r.transcript != null && r.transcript!.isNotEmpty)
                      const PopupMenuItem(
                          value: 'copy', child: Text('Copy transcript')),
                    const PopupMenuItem(
                        value: 'save', child: Text('Save to Downloads')),
                    const PopupMenuItem(value: 'share', child: Text('Share…')),
                    const PopupMenuItem(
                        value: 'delete',
                        child: Text('Delete',
                            style: TextStyle(color: RC.heart))),
                  ],
                ),
              ]),
              if (_isActive) _seekBar(),
              if (r.transcript != null && r.transcript!.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                      color: RC.cardHi,
                      borderRadius: BorderRadius.circular(14)),
                  child: Text(r.transcript!, style: Txt.body),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- Health tab
class _HealthTab extends StatelessWidget {
  const _HealthTab();

  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final store = context.watch<SR116Store>();
    final busy = svc.status == SR116Status.measuring;
    return GlowBackground(
      tint: RC.heart,
      child: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: () => context.read<SR116Service>().syncAll(),
          color: RC.hrv,
          backgroundColor: RC.card,
          child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
          children: [
            const _Header(eyebrow: 'Vitals', title: 'Health'),
            const SizedBox(height: 24),
            _InsightsCard(HealthInsights.compute(store)),
            const SizedBox(height: 16),
            const _LastNightCard(),
            Row(children: [
              Expanded(
                child: _MetricCard(
                  label: 'Heart Rate',
                  value: store.lastHr?.value.toString() ?? '–',
                  unit: 'bpm',
                  color: RC.heart,
                  icon: Icons.favorite_rounded,
                  sub: store.lastHr != null
                      ? ago(store.lastHr!.at)
                      : 'tap measure',
                  onMeasure: busy ? null : () => svc.measureHeartRate(),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: _MetricCard(
                  label: 'Blood Oxygen',
                  value: store.lastSpo2?.value.toString() ?? '–',
                  unit: '%',
                  color: RC.oxygen,
                  icon: Icons.bloodtype_rounded,
                  sub: store.lastSpo2 != null
                      ? ago(store.lastSpo2!.at)
                      : 'tap measure',
                  onMeasure: busy ? null : () => svc.measureSpo2(),
                ),
              ),
            ]),
            const _StatusLine(measurementsOnly: true),
            const _VitalHistory(heart: true),
            const _VitalHistory(heart: false),
          ],
        ),
        ),
      ),
    );
  }
}

DateTime _dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// Section title with its own ‹ day › stepper on the right. [day] null means
/// the live view (today / last night).
class _DayTitle extends StatelessWidget {
  const _DayTitle({
    required this.title,
    required this.day,
    required this.oldest,
    required this.onChanged,
    this.liveLabel = 'Today',
  });
  final String title;
  final DateTime? day;
  final DateTime oldest;
  final ValueChanged<DateTime?> onChanged;
  final String liveLabel;

  @override
  Widget build(BuildContext context) {
    final today = _dateOnly(DateTime.now());
    final shown = day ?? today;
    final canBack = shown.isAfter(oldest);
    Widget arrow(IconData icon, VoidCallback? onTap, String tip) => IconButton(
          onPressed: onTap,
          icon: Icon(icon),
          iconSize: 22,
          visualDensity: VisualDensity.compact,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
          color: RC.text,
          disabledColor: RC.faint.withValues(alpha: 0.35),
          tooltip: tip,
        );
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 22, 0, 8),
      child: Row(children: [
        Expanded(child: Text(title.toUpperCase(), style: Txt.eyebrow)),
        arrow(
            Icons.chevron_left_rounded,
            canBack
                ? () => onChanged(
                    _dateOnly(shown.subtract(const Duration(days: 1))))
                : null,
            'Previous day'),
        InkWell(
          onTap: day == null ? null : () => onChanged(null),
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(day == null ? liveLabel : _fmtDay(shown),
                style: Txt.small.copyWith(
                    color: day == null ? RC.text : _accent,
                    fontWeight: FontWeight.w600)),
          ),
        ),
        arrow(
            Icons.chevron_right_rounded,
            day == null
                ? null
                : () {
                    final next = _dateOnly(shown.add(const Duration(days: 1)));
                    onChanged(next.isBefore(today) ? next : null);
                  },
            'Next day'),
      ]),
    );
  }
}

/// Heart-rate or blood-oxygen history: last 12 hours by default, or any
/// earlier day via its own stepper.
class _VitalHistory extends StatefulWidget {
  const _VitalHistory({required this.heart});
  final bool heart;
  @override
  State<_VitalHistory> createState() => _VitalHistoryState();
}

class _VitalHistoryState extends State<_VitalHistory> {
  DateTime? _day;

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SR116Store>();
    final all = widget.heart ? store.heartRate : store.spo2;
    if (all.isEmpty) {
      return widget.heart
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 40),
              child: Center(
                  child: Text(
                      'Wear the ring — HR logs every 5 min and syncs here.',
                      style: Txt.small)),
            )
          : const SizedBox.shrink();
    }
    final now = DateTime.now();
    final day = _day;
    final from = day ?? now.subtract(const Duration(hours: 12));
    final to = day == null
        ? now.add(const Duration(minutes: 1))
        : day.add(const Duration(days: 1));
    final data = [
      for (final r in all)
        if (!r.at.isBefore(from) && r.at.isBefore(to)) r
    ]..sort((a, b) => a.at.compareTo(b.at));
    var oldest = _dateOnly(now);
    for (final r in all) {
      if (r.at.isBefore(oldest)) oldest = _dateOnly(r.at);
    }
    final color = widget.heart ? RC.heart : RC.oxygen;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _DayTitle(
        title: widget.heart ? 'Heart rate' : 'Blood oxygen',
        day: day,
        oldest: oldest,
        liveLabel: 'Last 12 h',
        onChanged: (d) => setState(() => _day = d),
      ),
      if (data.length > 1) ...[
        _StatsRow(
            values: data.map((e) => e.value).toList(),
            unit: widget.heart ? 'bpm' : '%',
            color: color,
            resting: widget.heart),
        const SizedBox(height: 12),
        RCard(
            padding: const EdgeInsets.fromLTRB(8, 16, 12, 8),
            child: widget.heart
                ? _TrendChart(data: data, color: color)
                : _TrendChart(data: data, color: color, floor: 85, ceil: 100)),
      ] else
        RCard(
          child: SizedBox(
              height: 70,
              child: Center(
                  child: Text(
                      day == null
                          ? 'No readings in the last 12 hours.'
                          : 'No readings for this day.',
                      style: Txt.small))),
        ),
    ]);
  }
}

class _StatsRow extends StatelessWidget {
  const _StatsRow(
      {required this.values,
      required this.unit,
      required this.color,
      this.resting = false});
  final List<int> values;
  final String unit;
  final Color color;
  final bool resting;

  @override
  Widget build(BuildContext context) {
    if (values.isEmpty) return const SizedBox.shrink();
    final mn = values.reduce(min);
    final mx = values.reduce(max);
    final avg = (values.reduce((a, b) => a + b) / values.length).round();
    final sorted = [...values]..sort();
    final rest = sorted[(sorted.length * 0.08).floor().clamp(0, sorted.length - 1)];
    final tiles = <Widget>[
      _StatTile('MIN', '$mn', unit, RC.oxygen),
      _StatTile('AVG', '$avg', unit, color),
      _StatTile('MAX', '$mx', unit, RC.stress),
      if (resting) _StatTile('RESTING', '$rest', unit, RC.readiness),
    ];
    return Row(children: [for (final t in tiles) Expanded(child: t)]);
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile(this.label, this.value, this.unit, this.color);
  final String label, value, unit;
  final Color color;
  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.all(4),
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
        decoration: BoxDecoration(
          color: RC.card,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: RC.line.withValues(alpha: 0.6)),
        ),
        child: Column(children: [
          Text(label, style: Txt.eyebrow.copyWith(fontSize: 10)),
          const SizedBox(height: 6),
          Row(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(value, style: Txt.big(color, 24)),
                const SizedBox(width: 2),
                Text(unit, style: Txt.small.copyWith(fontSize: 10)),
              ]),
        ]),
      );
}

/// Line chart with min/avg/max gridlines + time axis (custom-painted).
class _TrendChart extends StatelessWidget {
  const _TrendChart(
      {required this.data, required this.color, this.floor, this.ceil});
  final List<SR116Reading> data;
  final Color color;
  final double? floor, ceil;
  @override
  Widget build(BuildContext context) => SizedBox(
        height: 170,
        child: CustomPaint(
            size: Size.infinite,
            painter: _TrendPainter(data, color, floor, ceil)),
      );
}

class _TrendPainter extends CustomPainter {
  _TrendPainter(this.data, this.color, this.floor, this.ceil);
  final List<SR116Reading> data;
  final Color color;
  final double? floor, ceil;

  void _label(Canvas c, String s, Offset o, Color col, [double size = 10]) {
    final tp = TextPainter(
        text: TextSpan(text: s, style: TextStyle(color: col, fontSize: size)),
        textDirection: TextDirection.ltr)
      ..layout();
    tp.paint(c, o);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (data.length < 2) return;
    final vals = data.map((e) => e.value.toDouble()).toList();
    final t0 = data.first.at.millisecondsSinceEpoch.toDouble();
    final t1 = data.last.at.millisecondsSinceEpoch.toDouble();
    final span = (t1 - t0) == 0 ? 1.0 : (t1 - t0);
    var lo = floor ?? vals.reduce(min) - 3;
    var hi = ceil ?? vals.reduce(max) + 3;
    if (hi - lo < 1) hi = lo + 1;
    final avg = vals.reduce((a, b) => a + b) / vals.length;
    const padL = 30.0, padR = 6.0, padT = 6.0, padB = 20.0;
    final cw = size.width - padL - padR, ch = size.height - padT - padB;
    double x(double ms) => padL + (ms - t0) / span * cw;
    double y(double v) => padT + (1 - (v - lo) / (hi - lo)) * ch;

    final grid = Paint()
      ..color = RC.line.withValues(alpha: 0.4)
      ..strokeWidth = 1;
    for (final gv in {lo, avg, hi}) {
      final yy = y(gv);
      canvas.drawLine(Offset(padL, yy), Offset(size.width - padR, yy), grid);
      _label(canvas, gv.round().toString(), Offset(0, yy - 6), RC.faint);
    }

    final linePath = Path();
    final fillPath = Path();
    for (var i = 0; i < data.length; i++) {
      final px = x(data[i].at.millisecondsSinceEpoch.toDouble());
      final py = y(vals[i]);
      if (i == 0) {
        linePath.moveTo(px, py);
        fillPath.moveTo(px, size.height - padB);
        fillPath.lineTo(px, py);
      } else {
        linePath.lineTo(px, py);
        fillPath.lineTo(px, py);
      }
    }
    fillPath.lineTo(x(t1), size.height - padB);
    fillPath.close();
    canvas.drawPath(
        fillPath,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withValues(alpha: 0.22), Colors.transparent],
          ).createShader(Rect.fromLTWH(padL, padT, cw, ch)));
    canvas.drawPath(
        linePath,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = color);

    void timeLabel(double ms) {
      final d = DateTime.fromMillisecondsSinceEpoch(ms.toInt());
      final s = '${d.hour.toString().padLeft(2, '0')}:'
          '${d.minute.toString().padLeft(2, '0')}';
      final px = x(ms).clamp(padL, size.width - padR - 28);
      _label(canvas, s, Offset(px, size.height - 14), RC.faint);
    }

    timeLabel(t0);
    timeLabel((t0 + t1) / 2);
    timeLabel(t1);
  }

  @override
  bool shouldRepaint(_TrendPainter o) => o.data != data;
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({
    required this.label,
    required this.value,
    required this.unit,
    required this.color,
    required this.icon,
    required this.sub,
    required this.onMeasure,
  });
  final String label, value, unit, sub;
  final Color color;
  final IconData icon;
  final VoidCallback? onMeasure;
  @override
  Widget build(BuildContext context) {
    return RCard(
      onTap: onMeasure,
      padding: const EdgeInsets.all(18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 8),
          Expanded(
              child: Text(label.toUpperCase(),
                  style: Txt.eyebrow.copyWith(fontSize: 10))),
        ]),
        const SizedBox(height: 14),
        Row(crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic, children: [
          Text(value, style: Txt.big(color, 40)),
          const SizedBox(width: 4),
          Text(unit, style: Txt.small),
        ]),
        const SizedBox(height: 6),
        Text(onMeasure == null ? 'measuring…' : sub, style: Txt.small),
      ]),
    );
  }
}

// ---------------------------------------------------------------- Activity tab
// Body profile card — age/height/weight/gender the ring uses for calorie &
// distance math (setUserInfo 0x02). Tap to edit in a bottom sheet.
// Pairing picker: scan for nearby SR116 rings and pair the one you tap.
Future<void> _showPairSheet(BuildContext context) async {
  final svc = context.read<SR116Service>();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) {
      var scanning = true;
      var pairing = false;
      var results = [];
      var started = false;
      return StatefulBuilder(builder: (ctx, setSt) {
        Future<void> scan() async {
          setSt(() => scanning = true);
          final r = await svc.scanRings();
          if (ctx.mounted) {
            setSt(() {
              results = r;
              scanning = false;
            });
          }
        }

        if (!started) {
          started = true;
          scan();
        }
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 28),
          child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Pair a ring', style: Txt.h2),
                const SizedBox(height: 4),
                Text('Wake the ring (tap it) and keep it close to the phone.',
                    style: Txt.small),
                const SizedBox(height: 16),
                if (scanning || pairing)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Row(children: [
                      const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2)),
                      const SizedBox(width: 12),
                      Text(pairing ? 'Pairing…' : 'Scanning…', style: Txt.body),
                    ]),
                  )
                else if (results.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Text('No rings found. Tap the ring to wake it, '
                        'then scan again.', style: Txt.body),
                  )
                else
                  ...results.map((r) {
                    final id = r.device.remoteId.str as String;
                    final name = (r.advertisementData.advName as String).isEmpty
                        ? 'SR116'
                        : r.advertisementData.advName as String;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.radio_button_checked_rounded,
                          color: RC.hrv),
                      title: Text(name, style: Txt.body),
                      subtitle: Text(
                          '…${id.length > 5 ? id.substring(id.length - 5) : id}'
                          '  ·  signal ${r.rssi} dBm',
                          style: Txt.small),
                      trailing: const Icon(Icons.chevron_right_rounded,
                          color: RC.faint),
                      onTap: () async {
                        setSt(() => pairing = true);
                        final ok = await svc.pairWith(r);
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                              content: Text(ok
                                  ? 'Paired with $name'
                                  : 'Pairing failed — wake the ring and retry')));
                        }
                      },
                    );
                  }),
                const SizedBox(height: 12),
                if (!scanning && !pairing)
                  OutlinedButton.icon(
                    onPressed: scan,
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('Scan again'),
                  ),
              ]),
        );
      });
    },
  );
}

Future<void> _confirmFactoryReset(BuildContext context) async {
  final svc = context.read<SR116Service>();
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: RC.cardHi,
      title: const Text('Factory reset ring?', style: Txt.h2),
      content: Text(
          'The app first syncs everything on the ring (recordings, sleep and '
          'heart history), then wipes the ring and unpairs it. Pair it again '
          'once it restarts.',
          style: Txt.body),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel')),
        TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Reset', style: TextStyle(color: RC.heart))),
      ],
    ),
  );
  if (ok == true) {
    final done = await svc.factoryReset();
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(done
              ? 'Ring reset. Wait a few seconds, then pair it again.'
              : 'Couldn\'t reach the ring — connect and try again.')));
    }
  }
}

class _ProfileCard extends StatelessWidget {
  const _ProfileCard();
  @override
  Widget build(BuildContext context) {
    final store = context.watch<SR116Store>();
    final has = store.hasProfile;
    final line = has
        ? '${store.profileGender == 1 ? 'Male' : 'Female'} · '
            '${store.profileAge} yrs · ${store.profileHeightCm} cm · '
            '${store.profileWeightKg} kg'
        : 'Set age, height & weight for accurate calories';
    return RCard(
      onTap: () => _editProfile(context),
      child: Row(children: [
        const Icon(Icons.person_outline_rounded, color: RC.hrv),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Body profile', style: Txt.body),
            const SizedBox(height: 2),
            Text(line, style: Txt.small),
          ]),
        ),
        Icon(has ? Icons.edit_outlined : Icons.chevron_right_rounded,
            size: 20, color: RC.faint),
      ]),
    );
  }
}

Widget _numField(TextEditingController c, String label, String suffix) =>
    TextField(
      controller: c,
      keyboardType: TextInputType.number,
      style: Txt.body,
      decoration: InputDecoration(
        labelText: label,
        suffixText: suffix,
        labelStyle: Txt.small,
        filled: true,
        fillColor: RC.cardHi,
        border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: BorderSide.none),
      ),
    );

Future<void> _editProfile(BuildContext context) async {
  final store = context.read<SR116Store>();
  final svc = context.read<SR116Service>();
  var gender = store.profileGender ?? 1;
  final ageC = TextEditingController(text: store.profileAge?.toString() ?? '');
  final hC = TextEditingController(text: store.profileHeightCm?.toString() ?? '');
  final wC = TextEditingController(text: store.profileWeightKg?.toString() ?? '');
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setSt) => Padding(
        padding: EdgeInsets.fromLTRB(
            20, 20, 20, MediaQuery.of(ctx).viewInsets.bottom + 24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Body profile', style: Txt.h2),
          const SizedBox(height: 4),
          Text('Used by the ring to compute calories & distance.',
              style: Txt.small),
          const SizedBox(height: 20),
          SegmentedButton<int>(
            segments: const [
              ButtonSegment(value: 0, label: Text('Female')),
              ButtonSegment(value: 1, label: Text('Male')),
            ],
            selected: {gender},
            onSelectionChanged: (s) => setSt(() => gender = s.first),
          ),
          const SizedBox(height: 16),
          _numField(ageC, 'Age', 'yrs'),
          const SizedBox(height: 12),
          _numField(hC, 'Height', 'cm'),
          const SizedBox(height: 12),
          _numField(wC, 'Weight', 'kg'),
          const SizedBox(height: 22),
          FilledButton(
            style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(50),
                backgroundColor: RC.hrv,
                foregroundColor: RC.bg),
            onPressed: () {
              final age = int.tryParse(ageC.text.trim());
              final h = int.tryParse(hC.text.trim());
              final w = int.tryParse(wC.text.trim());
              if (age == null || h == null || w == null) {
                ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(
                    content: Text('Enter age, height and weight.')));
                return;
              }
              store.setProfile(
                  gender: gender, age: age, heightCm: h, weightKg: w);
              svc.sendUserProfile();
              Navigator.pop(ctx);
            },
            child: const Text('Save & sync to ring'),
          ),
        ]),
      ),
    ),
  );
}

// Oura/R13-style daily insight card: readiness/sleep/heart scores + a sleep
// breakdown bar + narrative observations and actionable tips.
class _InsightsCard extends StatelessWidget {
  const _InsightsCard(this.ins);
  final HealthInsights ins;

  Widget _ring(ScoreCard c, Color color) => Expanded(
        child: Column(children: [
          ScoreRing(value: c.score, color: color, size: 78, stroke: 6),
          const SizedBox(height: 8),
          Text(c.label, style: Txt.small),
          Text(c.band,
              style: Txt.small.copyWith(
                  color: c.score == null ? RC.faint : color,
                  fontWeight: FontWeight.w600)),
        ]),
      );

  Widget _bullet(IconData icon, double size, Color color, String text) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: EdgeInsets.only(top: size < 10 ? 6 : 2, right: 10),
            child: Icon(icon, size: size, color: color),
          ),
          Expanded(child: Text(text, style: Txt.body)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return RCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            width: 8,
            height: 8,
            decoration: const BoxDecoration(
                color: RC.readiness, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Text('TODAY', style: Txt.eyebrow),
          const Spacer(),
          Builder(builder: (context) {
            final store = context.watch<SR116Store>();
            DateTime? latest;
            for (final t in [
              if (store.heartRate.isNotEmpty) store.heartRate.first.at,
              if (store.activity != null) store.activity!.at,
              if (store.sleep.isNotEmpty) store.sleep.last.end,
            ]) {
              if (latest == null || t.isAfter(latest)) latest = t;
            }
            if (latest == null) return const SizedBox.shrink();
            return Text('updated ${ago(latest)}',
                style: Txt.small.copyWith(color: RC.faint));
          }),
        ]),
        const SizedBox(height: 12),
        Text(ins.headline, style: Txt.h2),
        const SizedBox(height: 20),
        Row(children: [
          _ring(ins.readiness, RC.readiness),
          _ring(ins.sleep, RC.sleep),
          _ring(ins.heart, RC.heart),
        ]),
        if (ins.sleepBreakdown != null) ...[
          const SizedBox(height: 20),
          _SleepBar(ins.sleepBreakdown!),
        ],
        if (ins.insights.isNotEmpty) ...[
          const Divider(color: RC.line, height: 32),
          ...ins.insights.map((t) => _bullet(Icons.circle, 7, RC.muted, t)),
        ],
        if (ins.tips.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text('TIPS', style: Txt.eyebrow),
          const SizedBox(height: 12),
          ...ins.tips.map((t) =>
              _bullet(Icons.lightbulb_outline_rounded, 16, RC.stress, t)),
        ],
      ]),
    );
  }
}

class _SleepBar extends StatelessWidget {
  const _SleepBar(this.sb);
  final SleepBreakdown sb;

  static String _hm(Duration d) {
    final h = d.inHours, m = d.inMinutes % 60;
    return h > 0 ? '${h}h ${m}m' : '${m}m';
  }

  @override
  Widget build(BuildContext context) {
    final total = sb.inBed.inMinutes <= 0 ? 1 : sb.inBed.inMinutes;
    Widget seg(Duration d, Color c) => d.inMinutes <= 0
        ? const SizedBox.shrink()
        : Expanded(flex: (d.inMinutes / total * 1000).round(), child: ColoredBox(color: c));
    Widget legend(String n, Duration d, Color c) =>
        Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
          const SizedBox(width: 5),
          Text('$n ${_hm(d)}', style: Txt.small),
        ]);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(6),
        child: SizedBox(
          height: 12,
          child: Row(children: [
            seg(sb.deep, RC.deep),
            seg(sb.light, RC.light),
            seg(sb.rem, RC.rem),
            seg(sb.awake, RC.awake),
          ]),
        ),
      ),
      const SizedBox(height: 10),
      Wrap(spacing: 14, runSpacing: 6, children: [
        legend('Deep', sb.deep, RC.deep),
        legend('Light', sb.light, RC.light),
        if (sb.rem.inMinutes > 0) legend('REM', sb.rem, RC.rem),
        legend('Awake', sb.awake, RC.awake),
      ]),
    ]);
  }
}

// --- Last-night sleep: stats, summary row, legend, and drill-down page ---
class _NightStats {
  _NightStats(List<SleepSegment> night) {
    for (final s in night) {
      switch (s.stage) {
        case 1:
          deep += s.duration;
          break;
        case 4:
          rem += s.duration;
          break;
        case 3:
          awake += s.duration;
          break;
        default:
          light += s.duration;
      }
    }
    start = night.isEmpty ? null : night.first.start;
    end = night.isEmpty ? null : night.last.end;
  }
  Duration deep = Duration.zero,
      light = Duration.zero,
      rem = Duration.zero,
      awake = Duration.zero;
  DateTime? start, end;
  Duration get asleep => deep + light + rem;
  Duration get inBed => asleep + awake;
  int get efficiency => inBed.inMinutes == 0
      ? 0
      : (asleep.inMinutes / inBed.inMinutes * 100).round();
}

String _hm2(Duration d) {
  final h = d.inHours, m = d.inMinutes % 60;
  return h > 0 ? '${h}h ${m}m' : '${m}m';
}

String _clock(DateTime? t) => t == null
    ? '--'
    : '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

class _SleepSummaryLine extends StatelessWidget {
  const _SleepSummaryLine(this.night);
  final List<SleepSegment> night;
  @override
  Widget build(BuildContext context) {
    final st = _NightStats(night);
    return Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
      Text(_hm2(st.asleep), style: Txt.big(RC.sleep, 26)),
      const SizedBox(width: 10),
      Expanded(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text(
              'asleep · ${st.efficiency}% efficiency\n'
              '${_clock(st.start)}–${_clock(st.end)}',
              style: Txt.small),
        ),
      ),
    ]);
  }
}

class _StageLegend extends StatelessWidget {
  const _StageLegend(this.night);
  final List<SleepSegment> night;
  @override
  Widget build(BuildContext context) {
    final st = _NightStats(night);
    final items = [
      (1, st.deep),
      (2, st.light),
      if (st.rem.inMinutes > 0) (4, st.rem),
      (3, st.awake),
    ];
    return Wrap(spacing: 14, runSpacing: 6, children: [
      for (final it in items)
        Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                  color: RC.stage(it.$1),
                  borderRadius: BorderRadius.circular(3))),
          const SizedBox(width: 5),
          Text('${RC.stageName(it.$1)} ${_hm2(it.$2)}', style: Txt.small),
        ]),
    ]);
  }
}

// Interactive Zepp-style sleep graph: stage lanes + HR overlay, scrub to inspect.
class _SleepGraph extends StatefulWidget {
  const _SleepGraph(
      {required this.night, required this.hr, this.spo2 = const []});
  final List<SleepSegment> night;
  final List<SR116Reading> hr;
  final List<SR116Reading> spo2;
  @override
  State<_SleepGraph> createState() => _SleepGraphState();
}

class _SleepGraphState extends State<_SleepGraph> {
  double? _fx; // selected position as a fraction 0..1

  @override
  Widget build(BuildContext context) {
    final night = widget.night;
    if (night.isEmpty) return const SizedBox.shrink();
    final start = night.first.start;
    final end = night.last.end;
    final totalMs = end.difference(start).inMilliseconds;

    DateTime? selT;
    SleepSegment? selSeg;
    int? selHr;
    if (_fx != null && totalMs > 0) {
      final t = start.add(Duration(milliseconds: (_fx! * totalMs).round()));
      selT = t;
      selSeg = night.firstWhere(
          (s) => !t.isBefore(s.start) && t.isBefore(s.end),
          orElse: () => night.last);
      if (widget.hr.isNotEmpty) {
        SR116Reading? best;
        var bestD = 1 << 30;
        for (final r in widget.hr) {
          final d = r.at.difference(t).inSeconds.abs();
          if (d < bestD) {
            bestD = d;
            best = r;
          }
        }
        if (best != null && bestD < 1200) selHr = best.value;
      }
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      SizedBox(
        height: 22,
        child: selSeg == null
            ? Text('Tap or drag the graph to inspect any point',
                style: Txt.small.copyWith(color: RC.faint))
            : Row(children: [
                Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                        color: RC.stage(selSeg.stage), shape: BoxShape.circle)),
                const SizedBox(width: 6),
                Text(RC.stageName(selSeg.stage),
                    style: Txt.small.copyWith(
                        color: RC.text, fontWeight: FontWeight.w600)),
                const SizedBox(width: 12),
                Text(_clock(selT), style: Txt.small),
                if (selHr != null) ...[
                  const SizedBox(width: 12),
                  const Icon(Icons.favorite, size: 12, color: RC.heart),
                  const SizedBox(width: 3),
                  Text('$selHr bpm',
                      style: Txt.small.copyWith(color: RC.heart)),
                ],
              ]),
      ),
      const SizedBox(height: 10),
      LayoutBuilder(builder: (context, c) {
        final w = c.maxWidth;
        void upd(double dx) => setState(() => _fx = (dx / w).clamp(0.0, 1.0));
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => upd(d.localPosition.dx),
          onPanStart: (d) => upd(d.localPosition.dx),
          onPanUpdate: (d) => upd(d.localPosition.dx),
          child: SizedBox(
            height: 196,
            width: w,
            child: CustomPaint(
                painter: _SleepGraphPainter(
                    night, widget.hr, widget.spo2, start, end, _fx)),
          ),
        );
      }),
      const SizedBox(height: 6),
      Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Text(_clock(start), style: Txt.small),
        Text(_clock(end), style: Txt.small),
      ]),
    ]);
  }
}

class _SleepGraphPainter extends CustomPainter {
  _SleepGraphPainter(
      this.night, this.hr, this.spo2, this.start, this.end, this.fx);
  final List<SleepSegment> night;
  final List<SR116Reading> hr;
  final List<SR116Reading> spo2;
  final DateTime start, end;
  final double? fx;

  void _line(Canvas canvas, List<SR116Reading> rs, double Function(DateTime) x,
      double top, double h, Color color, double width) {
    if (rs.length < 2) return;
    var lo = 1 << 30, hi = -(1 << 30);
    for (final r in rs) {
      if (r.value < lo) lo = r.value;
      if (r.value > hi) hi = r.value;
    }
    if (hi <= lo) hi = lo + 1;
    double y(int v) => top + 6 + (1 - (v - lo) / (hi - lo)) * (h - 12);
    final path = Path();
    var first = true;
    for (final r in rs) {
      final px = x(r.at), py = y(r.value);
      first ? path.moveTo(px, py) : path.lineTo(px, py);
      first = false;
    }
    canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeJoin = StrokeJoin.round);
  }

  // Lane order top->bottom: Awake, REM, Light, Deep.
  static const _laneOf = {3: 0, 4: 1, 2: 2, 1: 3};

  @override
  void paint(Canvas canvas, Size size) {
    final totalMs = end.difference(start).inMilliseconds;
    if (totalMs <= 0) return;
    double x(DateTime t) =>
        (t.difference(start).inMilliseconds / totalMs) * size.width;

    const hrH = 58.0; // top strip for the HR line
    final laneTop = hrH + 8;
    final hasRem = night.any((s) => s.stage == 4);
    final lanes = hasRem ? 4 : 3;
    int laneFor(int stage) => hasRem
        ? (_laneOf[stage] ?? 2)
        : switch (stage) { 3 => 0, 1 => 2, _ => 1 };
    final laneH = (size.height - laneTop) / lanes;

    // lane guide lines + labels
    final guide = Paint()
      ..color = RC.line.withValues(alpha: 0.5)
      ..strokeWidth = 1;
    final labels = hasRem
        ? const ['Awake', 'REM', 'Light', 'Deep']
        : const ['Awake', 'Light', 'Deep'];
    final tp = TextPainter(textDirection: TextDirection.ltr);
    for (var i = 0; i < lanes; i++) {
      final y = laneTop + i * laneH;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), guide);
      tp.text = TextSpan(
          text: labels[i],
          style: const TextStyle(color: RC.faint, fontSize: 10));
      tp.layout();
      tp.paint(canvas, Offset(size.width - tp.width, y + 2));
    }

    // stage blocks
    for (final s in night) {
      final lane = laneFor(s.stage);
      final r = RRect.fromRectAndRadius(
          Rect.fromLTRB(x(s.start), laneTop + lane * laneH + laneH * 0.22,
              x(s.end), laneTop + lane * laneH + laneH * 0.78),
          const Radius.circular(3));
      canvas.drawRRect(r, Paint()..color = RC.stage(s.stage));
    }

    // SpO2 (dimmer, behind) + HR overlay in the top strip, each self-scaled.
    _line(canvas, spo2, x, 0, hrH, RC.oxygen.withValues(alpha: 0.55), 1.3);
    _line(canvas, hr, x, 0, hrH, RC.heart, 1.6);

    // scrubber
    if (fx != null) {
      final sx = fx!.clamp(0.0, 1.0) * size.width;
      canvas.drawLine(Offset(sx, 0), Offset(sx, size.height),
          Paint()
            ..color = RC.text.withValues(alpha: 0.55)
            ..strokeWidth = 1);
    }
  }

  @override
  bool shouldRepaint(_SleepGraphPainter old) =>
      old.fx != fx || old.night != night || old.spo2 != spo2;
}

class SleepDetailPage extends StatelessWidget {
  const SleepDetailPage(this.night, this.hr, this.spo2, {super.key});
  final List<SleepSegment> night;
  final List<SR116Reading> hr;
  final List<SR116Reading> spo2;

  Widget _stageRow(int stage, Duration d, Duration total) {
    final pct =
        total.inMinutes == 0 ? 0 : (d.inMinutes / total.inMinutes * 100).round();
    return Row(children: [
      Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
              color: RC.stage(stage), borderRadius: BorderRadius.circular(3))),
      const SizedBox(width: 12),
      Expanded(child: Text(RC.stageName(stage), style: Txt.body)),
      Text('${_hm2(d)}  ·  $pct%', style: Txt.small),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final st = _NightStats(night);
    return Scaffold(
      backgroundColor: RC.bg,
      appBar: AppBar(
        backgroundColor: RC.bg,
        foregroundColor: RC.text,
        elevation: 0,
        title: const Text('Last night', style: Txt.h2),
      ),
      body: GlowBackground(
        tint: RC.sleep,
        child: SafeArea(
          top: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              RCard(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text('Time asleep', style: Txt.small),
                                  Text(_hm2(st.asleep),
                                      style: Txt.big(RC.sleep, 32)),
                                ]),
                            Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  Text('${_clock(st.start)} – ${_clock(st.end)}',
                                      style: Txt.body),
                                  Text('${st.efficiency}% efficiency',
                                      style: Txt.small),
                                ]),
                          ]),
                      const SizedBox(height: 18),
                      _SleepGraph(night: night, hr: hr, spo2: spo2),
                      const SizedBox(height: 10),
                      _StageLegend(night),
                    ]),
              ),
              const SectionTitle('Stage breakdown'),
              RCard(
                child: Column(children: [
                  _stageRow(1, st.deep, st.inBed),
                  const Divider(color: RC.line, height: 22),
                  if (st.rem.inMinutes > 0) ...[
                    _stageRow(4, st.rem, st.inBed),
                    const Divider(color: RC.line, height: 22),
                  ],
                  _stageRow(2, st.light, st.inBed),
                  const Divider(color: RC.line, height: 22),
                  _stageRow(3, st.awake, st.inBed),
                ]),
              ),
              SectionTitle('Timeline', trailing: Text('${night.length} blocks', style: Txt.small)),
              RCard(
                child: Column(children: [
                  for (final s in night.reversed)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(children: [
                        SizedBox(
                            width: 52,
                            child: Text(_clock(s.start), style: Txt.small)),
                        Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                                color: RC.stage(s.stage),
                                shape: BoxShape.circle)),
                        const SizedBox(width: 10),
                        Text(RC.stageName(s.stage), style: Txt.body),
                        const Spacer(),
                        Text(_hm2(s.duration), style: Txt.small),
                      ]),
                    ),
                ]),
              ),
              Padding(
                padding: const EdgeInsets.only(top: 14, left: 4, right: 4),
                child: Text(
                    'Sleep and wake times come from the ring\'s own asleep '
                    'detection and match a reference watch within about 10 '
                    'minutes. Deep and Light are rough estimates (movement plus '
                    'heart rate); the ring can\'t detect REM, so it isn\'t '
                    'shown. Brief movements count as light sleep; the ring '
                    'reporting you awake for 10 minutes or more counts as awake.',
                    style: Txt.small.copyWith(color: RC.faint)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActivityTab extends StatelessWidget {
  const _ActivityTab();
  @override
  Widget build(BuildContext context) {
    final store = context.watch<SR116Store>();
    final a = store.activity;
    final goal = store.stepGoal;
    return GlowBackground(
      tint: RC.activity,
      child: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: () => context.read<SR116Service>().syncAll(),
          color: RC.hrv,
          backgroundColor: RC.card,
          child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
          children: [
            const _Header(eyebrow: 'Today', title: 'Activity'),
            const SizedBox(height: 24),
            RCard(
              child: Row(children: [
                ScoreRing(
                  value: a == null
                      ? 0
                      : ((store.todaySteps / goal) * 100).clamp(0, 100).round(),
                  color: RC.activity,
                  size: 104,
                  center: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('${store.todaySteps}', style: Txt.big(RC.text, 24)),
                      Text('steps', style: Txt.small),
                    ],
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _stat('Distance (est.)',
                          '${(store.todayDistanceM / 1000).toStringAsFixed(2)} km',
                          RC.oxygen),
                      const SizedBox(height: 14),
                      _stat('Calories', '${store.todayCalories} kcal', RC.heart),
                      const SizedBox(height: 14),
                      _stat('Goal', '$goal steps', RC.muted),
                    ],
                  ),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                  'Pull down to refresh. Distance is an estimate: the ring '
                  'multiplies steps by a stride length from your body profile, '
                  'and hand movement can count as steps.',
                  style: Txt.small.copyWith(color: RC.faint)),
            ),
          ],
        ),
        ),
      ),
    );
  }

  Widget _stat(String label, String value, Color color) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label.toUpperCase(), style: Txt.eyebrow.copyWith(fontSize: 10)),
          const SizedBox(height: 2),
          Text(value, style: Txt.big(color, 22)),
        ],
      );
}

// ---------------------------------------------------------------- Settings tab
class _SettingsTab extends StatelessWidget {
  const _SettingsTab();
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final store = context.watch<SR116Store>();
    return GlowBackground(
      tint: _accent,
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
          children: [
            const _Header(eyebrow: 'Device', title: 'Settings'),
            const SizedBox(height: 24),
            RCard(
              child: Column(children: [
                _row('Ring',
                    store.isPaired ? (store.pairedRingName ?? 'SR116') : 'Not paired'),
                const Divider(color: RC.line, height: 24),
                _row(
                    'Battery',
                    svc.batteryPercent == null
                        ? '–'
                        : store.batteryDrainPerHour() == null
                            ? '${svc.batteryPercent}%'
                            : '${svc.batteryPercent}% · '
                                '−${store.batteryDrainPerHour()!.toStringAsFixed(1)}%/h'),
                const Divider(color: RC.line, height: 24),
                _row(
                    'Status',
                    svc.isConnected
                        ? 'Connected'
                        : store.lastSyncAt != null
                            ? 'Idle · synced ${ago(store.lastSyncAt!)}'
                            : 'Idle'),
                if (svc.isRecording != null) ...[
                  const Divider(color: RC.line, height: 24),
                  _row('Recording', svc.isRecording! ? '● Live' : 'Idle'),
                ],
                if (svc.capRecordingStorage != null) ...[
                  const Divider(color: RC.line, height: 24),
                  _row('Offline storage',
                      svc.capRecordingStorage! ? 'Yes' : 'No'),
                ],
              ]),
            ),
            const SizedBox(height: 14),
            const _FindRingCard(),
            const SizedBox(height: 14),
            if (svc.isConnected)
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                    backgroundColor: RC.heart.withValues(alpha: 0.14),
                    foregroundColor: RC.heart,
                    minimumSize: const Size.fromHeight(48)),
                onPressed: () => svc.disconnect(),
                icon: const Icon(Icons.bluetooth_disabled_rounded),
                label: const Text('Disconnect'),
              )
            else if (store.isPaired)
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                    backgroundColor: _accent.withValues(alpha: 0.15),
                    foregroundColor: _accent,
                    minimumSize: const Size.fromHeight(48)),
                onPressed: () => svc.connect(),
                icon: const Icon(Icons.bluetooth_rounded),
                label: const Text('Connect'),
              )
            else
              FilledButton.icon(
                style: FilledButton.styleFrom(
                    backgroundColor: _accent,
                    foregroundColor: RC.bg,
                    minimumSize: const Size.fromHeight(50)),
                onPressed: () => _showPairSheet(context),
                icon: const Icon(Icons.add_link_rounded),
                label: const Text('Pair a ring'),
              ),
            const SectionTitle('Voice & assistant'),
            RCard(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: _accent,
                  title: const Text('Push-to-talk (ring mic)', style: Txt.body),
                  subtitle: Text(
                      'Hold the ring and talk; release to stop. Audio streams '
                      'live from the ring\'s mic and is saved as a clip.',
                      style: Txt.small),
                  value: svc.ringMicPtt,
                  onChanged: (v) => svc.setRingMicPtt(v),
                ),
                const Divider(color: RC.line, height: 1),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: _accent,
                  title: const Text('Send push-to-talk to Hermes',
                      style: Txt.body),
                  subtitle: Text(
                      'Short ring clips (≤30 s, last 15 min) go to your Hermes '
                      'server over the signed Kerv voice bridge; the reply is '
                      'shown and spoken.',
                      style: Txt.small),
                  value: context.watch<SR116Store>().hermesEnabled,
                  onChanged: (v) {
                    context.read<SR116Store>().setHermesEnabled(v);
                    svc.applyBackgroundSync();
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                      svc.hermesEnrolled == true
                          ? 'Paired with Hermes'
                          : 'Pair with Hermes',
                      style: Txt.body),
                  subtitle: Text(
                      svc.hermesEnrolled == true
                          ? 'Device: kevin-phone (key in Android Keystore)'
                          : 'One-time: enter the enrollment secret',
                      style: Txt.small),
                  trailing: svc.hermesEnrolled == true
                      ? TextButton(
                          onPressed: svc.hermesBusy
                              ? null
                              : () async {
                                  final ok = await showDialog<bool>(
                                    context: context,
                                    builder: (ctx) => AlertDialog(
                                      title: const Text('Unpair Hermes?'),
                                      content: const Text(
                                          'Deletes this phone\'s device key. You '
                                          'will need the enrollment secret to pair '
                                          'again.'),
                                      actions: [
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx, false),
                                            child: const Text('Cancel')),
                                        TextButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx, true),
                                            child: const Text('Unpair')),
                                      ],
                                    ),
                                  );
                                  if (ok == true) svc.unpairHermes();
                                },
                          child: const Text('Unpair'))
                      : const Icon(Icons.link_rounded, color: RC.faint),
                  onTap: svc.hermesEnrolled == true
                      ? null
                      : () => _pairHermesDialog(context, svc),
                ),
                const Divider(color: RC.line, height: 1),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: _accent,
                  title: const Text('Auto-transcribe on sync', style: Txt.body),
                  subtitle: Text('Transcribe each recording as it arrives',
                      style: Txt.small),
                  value: context.watch<SR116Store>().autoTranscribe,
                  onChanged: (v) =>
                      context.read<SR116Store>().setAutoTranscribe(v),
                ),
              ]),
            ),
            const SectionTitle('Gestures'),
            RCard(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: _accent,
                  title: const Text('Tap to scroll', style: Txt.body),
                  subtitle: Text(
                      '1 tap swipes to the next video or page, 2 taps go back. '
                      'Works in any app that scrolls.',
                      style: Txt.small),
                  value: context.watch<SR116Store>().tapRemote,
                  onChanged: (v) => svc.setTapRemote(v),
                ),
              ]),
            ),
            const SizedBox(height: 12),
            const _GestureCard(initiallyExpanded: true),
            const SectionTitle('Battery test'),
            const _BatteryLogCard(),
            const SectionTitle('Health & sync'),
            RCard(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: RC.heart,
                  title: const Text('Auto heart rate & oxygen', style: Txt.body),
                  subtitle: Text(
                      svc.isConnected
                          ? 'The ring measures on its own all day. Longer '
                              'intervals save battery.'
                          : 'Applies next time the ring connects',
                      style: Txt.small),
                  value: context.watch<SR116Store>().autoHr,
                  onChanged: (v) => svc.setAutoHeartRate(v),
                ),
                if (context.watch<SR116Store>().autoHr)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(children: [
                      const Expanded(
                          child: Text('Measure every', style: Txt.body)),
                      SegmentedButton<int>(
                        showSelectedIcon: false,
                        style: ButtonStyle(
                            visualDensity: VisualDensity.compact,
                            textStyle: WidgetStatePropertyAll(Txt.small)),
                        segments: const [
                          ButtonSegment(value: 5, label: Text('5m')),
                          ButtonSegment(value: 10, label: Text('10m')),
                          ButtonSegment(value: 15, label: Text('15m')),
                          ButtonSegment(value: 30, label: Text('30m')),
                        ],
                        selected: {
                          const [5, 10, 15, 30].contains(
                                  context.watch<SR116Store>().autoHrMinutes)
                              ? context.watch<SR116Store>().autoHrMinutes
                              : 5
                        },
                        onSelectionChanged: (s) =>
                            svc.setAutoHrMinutes(s.first),
                      ),
                    ]),
                  ),
                const Divider(color: RC.line, height: 1),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: _accent,
                  title: const Text('Background sync', style: Txt.body),
                  subtitle: Text(
                      'Keep syncing with the app closed (shows a notification; '
                      'uses more battery)',
                      style: Txt.small),
                  value: context.watch<SR116Store>().backgroundSync,
                  onChanged: (v) {
                    context.read<SR116Store>().setBackgroundSync(v);
                    svc.applyBackgroundSync();
                  },
                ),
              ]),
            ),
            const SizedBox(height: 12),
            RCard(
              child: Column(children: [
                // Daily step goal
                Row(children: [
                  const Expanded(
                      child: Text('Daily step goal', style: Txt.body)),
                  IconButton(
                    icon: const Icon(Icons.remove_circle_outline, color: RC.muted),
                    onPressed: () =>
                        svc.setStepGoal((store.stepGoal - 1000).clamp(1000, 100000)),
                  ),
                  SizedBox(
                      width: 56,
                      child: Text('${store.stepGoal}',
                          textAlign: TextAlign.center,
                          style: Txt.body.copyWith(fontWeight: FontWeight.w600))),
                  IconButton(
                    icon: const Icon(Icons.add_circle_outline, color: RC.muted),
                    onPressed: () =>
                        svc.setStepGoal((store.stepGoal + 1000).clamp(1000, 100000)),
                  ),
                ]),
                const Divider(color: RC.line, height: 20),
                // Wear hand
                Row(children: [
                  const Expanded(
                      child: Text('Wear hand', style: Txt.body)),
                  SegmentedButton<int>(
                    style: ButtonStyle(
                        visualDensity: VisualDensity.compact,
                        textStyle: WidgetStatePropertyAll(Txt.small)),
                    segments: const [
                      ButtonSegment(value: 0, label: Text('Left')),
                      ButtonSegment(value: 1, label: Text('Right')),
                    ],
                    selected: {store.wearHand},
                    onSelectionChanged: (s) => svc.setWearHand(s.first),
                  ),
                ]),
                const Divider(color: RC.line, height: 20),
                // Clock format
                Row(children: [
                  const Expanded(
                      child: Text('Clock format', style: Txt.body)),
                  SegmentedButton<bool>(
                    style: ButtonStyle(
                        visualDensity: VisualDensity.compact,
                        textStyle: WidgetStatePropertyAll(Txt.small)),
                    segments: const [
                      ButtonSegment(value: true, label: Text('24h')),
                      ButtonSegment(value: false, label: Text('12h')),
                    ],
                    selected: {store.is24h},
                    onSelectionChanged: (s) => svc.setTimeFormat24(s.first),
                  ),
                ]),
                if (!svc.isConnected)
                  Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Text('Changes apply next time the ring connects.',
                        style: Txt.small.copyWith(color: RC.faint)),
                  ),
              ]),
            ),
            const SectionTitle('Body profile'),
            const _ProfileCard(),
            if (store.isPaired) ...[
              const SectionTitle('Ring'),
              RCard(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Column(children: [
                  ListTile(
                    leading: const Icon(Icons.restart_alt_rounded, color: RC.muted),
                    title: const Text('Reboot ring', style: Txt.body),
                    enabled: svc.isConnected,
                    onTap: () => svc.rebootRing(),
                  ),
                  ListTile(
                    leading: const Icon(Icons.link_off_rounded, color: RC.muted),
                    title: const Text('Forget ring', style: Txt.body),
                    subtitle: Text('Unpair; you can pair again any time',
                        style: Txt.small),
                    onTap: () => svc.forgetRing(),
                  ),
                  ListTile(
                    leading: const Icon(Icons.delete_forever_rounded,
                        color: RC.heart),
                    title: Text('Factory reset',
                        style: Txt.body.copyWith(color: RC.heart)),
                    subtitle: Text('Saves everything first, then wipes the ring',
                        style: Txt.small),
                    onTap: () => _confirmFactoryReset(context),
                  ),
                ]),
              ),
            ],
            const SectionTitle('Advanced'),
            RCard(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Theme(
                data: Theme.of(context)
                    .copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  title: const Text('Firmware & diagnostics', style: Txt.body),
                  subtitle: Text('Firmware info, protocol probes, flashing',
                      style: Txt.small),
                  iconColor: RC.muted,
                  collapsedIconColor: RC.muted,
                  childrenPadding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                  expandedCrossAxisAlignment: CrossAxisAlignment.start,
                  children: [
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (store.devFw == null)
                  Text('Connect the ring once to read its firmware.',
                      style: Txt.small)
                else ...[
                  _row('Version', 'v${store.devFw}'),
                  const Divider(color: RC.line, height: 24),
                  _row('Model',
                      '0x${store.devModel!.toRadixString(16).toUpperCase()}'),
                  const Divider(color: RC.line, height: 24),
                  _row('Project code', store.devProjectCode ?? '–'),
                  const Divider(color: RC.line, height: 24),
                  _row('MAC', store.devMac ?? '–'),
                  if (store.devSuota != null) ...[
                    const Divider(color: RC.line, height: 24),
                    _row('SUOTA', 'v${store.devSuota}'),
                  ],
                ],
                const SizedBox(height: 16),
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                      backgroundColor: _accent.withValues(alpha: 0.14),
                      foregroundColor: _accent,
                      minimumSize: const Size.fromHeight(46)),
                  onPressed: svc.firmwareChecking
                      ? null
                      : () => svc.checkFirmware(),
                  icon: svc.firmwareChecking
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _accent))
                      : const Icon(Icons.system_update_alt_rounded),
                  label: Text(
                      svc.firmwareChecking ? 'Checking…' : 'Check for firmware'),
                ),
                if (svc.firmwareCheckResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(svc.firmwareCheckResult!,
                        style: Txt.small.copyWith(color: RC.text)),
                  ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: _accent,
                      minimumSize: const Size.fromHeight(46)),
                  onPressed: svc.gattComparing
                      ? null
                      : () => svc.compareGattWithV132(),
                  icon: svc.gattComparing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _accent))
                      : const Icon(Icons.fingerprint_rounded),
                  label: Text(svc.gattComparing
                      ? 'Reading GATT…'
                      : 'Compare GATT with V132'),
                ),
                if (svc.gattCompareResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: SelectableText(svc.gattCompareResult!,
                        style: Txt.small.copyWith(
                            color: RC.text, fontFamily: 'monospace')),
                  ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: _accent,
                      minimumSize: const Size.fromHeight(46)),
                  onPressed: svc.historyProbing
                      ? null
                      : () => svc.probeHistoryCommands(),
                  icon: svc.historyProbing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _accent))
                      : const Icon(Icons.manage_search_rounded),
                  label: Text(svc.historyProbing
                      ? 'Probing history…'
                      : 'Probe history commands'),
                ),
                if (svc.historyProbeResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: SelectableText(svc.historyProbeResult!,
                        style: Txt.small.copyWith(
                            color: RC.text, fontFamily: 'monospace')),
                  ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: _accent,
                      minimumSize: const Size.fromHeight(46)),
                  onPressed: svc.sensorProbing || svc.historyProbing
                      ? null
                      : () => svc.probeSensors(),
                  icon: svc.sensorProbing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: _accent))
                      : const Icon(Icons.thermostat_rounded),
                  label: Text(svc.sensorProbing
                      ? 'Probing sensors (~2 min)…'
                      : 'Probe temperature & HRV (wear the ring)'),
                ),
                if (svc.sensorProbeResult != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: SelectableText(svc.sensorProbeResult!,
                        style: Txt.small.copyWith(
                            color: RC.text, fontFamily: 'monospace')),
                  ),
              ]),
                if (svc.hermesEnrolled == true)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: svc.hermesBusy
                          ? null
                          : () async {
                              final r = await svc.hermesSelfTest();
                              if (!context.mounted) return;
                              showDialog<void>(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                  title: const Text('Security self-test'),
                                  content: Text(r),
                                  actions: [
                                    TextButton(
                                        onPressed: () => Navigator.pop(ctx),
                                        child: const Text('OK')),
                                  ],
                                ),
                              );
                            },
                      icon: const Icon(Icons.verified_user_outlined, size: 18),
                      label: const Text('Run security self-test'),
                    ),
                  ),
                    const SizedBox(height: 18),
                    Text('FIRMWARE FLASH (DANGER ZONE)',
                        style: Txt.eyebrow.copyWith(color: RC.heart)),
                    const SizedBox(height: 10),
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                    'Flashes sr116_fw.bin from the app\'s files folder over SUOTA '
                    '(LoraFit procedure). There is NO way back to the current '
                    'firmware. Keep the ring on your finger, close to the phone.',
                    style: Txt.small),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      foregroundColor: _accent,
                      minimumSize: const Size.fromHeight(46)),
                  onPressed: svc.flashing ? null : () => svc.inspectFirmwareFile(),
                  icon: const Icon(Icons.fact_check_outlined),
                  label: const Text('Check firmware file'),
                ),
                const SizedBox(height: 10),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                      backgroundColor: RC.heart.withValues(alpha: 0.18),
                      foregroundColor: RC.heart,
                      minimumSize: const Size.fromHeight(46)),
                  onPressed: svc.flashing || !svc.isConnected
                      ? null
                      : () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('Flash firmware?'),
                              content: Text(
                                  '${svc.flashStatus ?? 'File not checked yet.'}\n\n'
                                  'This replaces the ring\'s firmware and cannot be '
                                  'undone. If the new firmware does not boot, the '
                                  'ring may stop working. Do not close the app '
                                  'until it finishes (several minutes).'),
                              actions: [
                                TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text('Cancel')),
                                TextButton(
                                    onPressed: () => Navigator.pop(ctx, true),
                                    child: const Text('Flash',
                                        style: TextStyle(color: RC.heart))),
                              ],
                            ),
                          );
                          if (ok == true) svc.flashFirmware();
                        },
                  icon: const Icon(Icons.warning_amber_rounded),
                  label: Text(svc.flashing ? 'Flashing…' : 'Flash firmware…'),
                ),
                if (svc.flashing) ...[
                  const SizedBox(height: 12),
                  LinearProgressIndicator(
                      value: svc.flashProgress, color: RC.heart),
                ],
                if (svc.flashStatus != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: SelectableText(svc.flashStatus!,
                        style: Txt.small.copyWith(color: RC.text)),
                  ),
              ]),
                  ],
                ),
              ),
            ),
            const SectionTitle('Privacy'),
            RCard(
              child: Row(children: [
                const Icon(Icons.lock_outline_rounded,
                    color: RC.readiness, size: 20),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                      'Recordings, transcription and health data stay on this '
                      'phone. The only audio that leaves it is short '
                      'push-to-talk clips sent to your own Hermes server, and '
                      'only while that switch is on.',
                      style: Txt.body),
                ),
              ]),
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(String k, String v) => Row(children: [
        Expanded(child: Text(k, style: Txt.body)),
        Text(v, style: Txt.small.copyWith(color: RC.text)),
      ]);
}

String _2(int n) => n.toString().padLeft(2, '0');


/// One-time Hermes pairing: the enrollment secret is typed in and sent once.
/// The dialog owns its controller (disposed only after the route is gone, so
/// the closing animation never touches a disposed controller) and clears the
/// field as soon as the secret is read.
Future<void> _pairHermesDialog(BuildContext context, SR116Service svc) async {
  final secret = await showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const _HermesPairDialog(),
  );
  if (secret == null || secret.isEmpty) return;
  final msg = await svc.pairHermes(secret);
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
}

class _HermesPairDialog extends StatefulWidget {
  const _HermesPairDialog();
  @override
  State<_HermesPairDialog> createState() => _HermesPairDialogState();
}

class _HermesPairDialogState extends State<_HermesPairDialog> {
  final _c = TextEditingController();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  void _submit() {
    final v = _c.text;
    _c.clear(); // don't keep the secret in UI state
    Navigator.pop(context, v);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Pair with Hermes'),
        content: TextField(
          controller: _c,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.visiblePassword,
          decoration: const InputDecoration(labelText: 'Enrollment secret'),
          onSubmitted: (_) => _submit(),
        ),
        actions: [
          TextButton(
              onPressed: () {
                _c.clear();
                Navigator.pop(context);
              },
              child: const Text('Cancel')),
          TextButton(onPressed: _submit, child: const Text('Pair')),
        ],
      );
}


// ------------------------------------------------------------ shared helpers
const double _shortClipSec = 6;

String _fmtClock(DateTime d, bool is24h) {
  if (is24h) return '${_2(d.hour)}:${_2(d.minute)}';
  final h = d.hour % 12 == 0 ? 12 : d.hour % 12;
  return '$h:${_2(d.minute)} ${d.hour < 12 ? 'AM' : 'PM'}';
}

String _fmtDuration(double sec) {
  if (sec < 10) return '${sec.toStringAsFixed(1)} s';
  if (sec < 60) return '${sec.round()} s';
  final s = sec.round();
  return '${s ~/ 60}:${_2(s % 60)}';
}

String _fmtDay(DateTime d) {
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(d.year, d.month, d.day);
  final diff = today.difference(day).inDays;
  if (diff == 0) return 'Today';
  if (diff == 1) return 'Yesterday';
  const wd = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const mo = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
  ];
  return '${wd[d.weekday - 1]}, ${mo[d.month - 1]} ${d.day}'
      '${d.year == now.year ? '' : ', ${d.year}'}';
}

/// Recordings newest first, with a small header whenever the day changes.
List<Widget> _groupedRecordings(SR116Store store) {
  final recs = [...store.recordings]
    ..sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
  final out = <Widget>[];
  String? lastDay;
  for (final r in recs) {
    final day = _fmtDay(r.recordedAt);
    if (day != lastDay) {
      out.add(Padding(
        padding: EdgeInsets.fromLTRB(4, lastDay == null ? 0 : 10, 0, 10),
        child: Text(day.toUpperCase(), style: Txt.eyebrow),
      ));
      lastDay = day;
    }
    out.add(_RecordingCard(key: ValueKey('card-${r.id}'), rec: r));
  }
  return out;
}

Future<void> _confirmCleanUp(BuildContext context, int count) async {
  final store = context.read<SR116Store>();
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Clean up short clips?'),
      content: Text(
          'Deletes $count recording${count == 1 ? '' : 's'} of '
          '${_shortClipSec.round()} seconds or less (test taps, accidental '
          'holds). This can\'t be undone.'),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel')),
        TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete', style: TextStyle(color: RC.heart))),
      ],
    ),
  );
  if (ok == true) await store.deleteShortClips(_shortClipSec);
}

// ------------------------------------------------------------ Hermes card
/// Hermes on the Voice tab: what the ring/assistant is doing right now, the
/// latest exchange, and a short history.
class _AssistantCard extends StatelessWidget {
  const _AssistantCard();

  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final store = context.watch<SR116Store>();
    if (!store.hermesEnabled && svc.hermesEnrolled != true) {
      return const SizedBox.shrink();
    }
    final ready = store.hermesEnabled && svc.hermesEnrolled == true;
    final listening = svc.pttListening;
    final failed = svc.hermesStage == HermesStage.failed;
    final String state;
    if (!ready) {
      state = svc.hermesEnrolled == true
          ? 'Off — turn on "Send push-to-talk to Hermes" in Settings'
          : 'Not paired — pair in Settings → Voice & assistant';
    } else if (listening) {
      state = 'Listening… keep holding';
    } else if (svc.hermesBusy) {
      state = hermesStageLabel(svc.hermesStage);
    } else if (failed) {
      state = svc.hermesError ?? 'Failed';
    } else {
      state = svc.ringMicPtt
          ? 'Hold the ring and talk'
          : 'Turn on Push-to-talk in Settings to talk from the ring';
    }
    final history = svc.hermesHistory;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: RCard(
        padding: const EdgeInsets.all(20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                  color: (listening ? RC.readiness : _accent)
                      .withValues(alpha: 0.16),
                  shape: BoxShape.circle),
              child: svc.hermesBusy
                  ? const Padding(
                      padding: EdgeInsets.all(12),
                      child: CircularProgressIndicator(
                          strokeWidth: 2.5, color: _accent))
                  : Icon(
                      listening
                          ? Icons.graphic_eq_rounded
                          : Icons.auto_awesome_rounded,
                      color: listening ? RC.readiness : _accent),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Hermes', style: Txt.h2),
                  const SizedBox(height: 2),
                  Text(state,
                      style: Txt.small.copyWith(
                          color: failed && !listening && !svc.hermesBusy
                              ? RC.heart
                              : null)),
                ],
              ),
            ),
          ]),
          if (history.isNotEmpty) ...[
            const SizedBox(height: 16),
            _exchange(history.first),
            if (history.length > 1)
              Theme(
                data: Theme.of(context)
                    .copyWith(dividerColor: Colors.transparent),
                child: ExpansionTile(
                  tilePadding: EdgeInsets.zero,
                  childrenPadding: EdgeInsets.zero,
                  iconColor: RC.muted,
                  collapsedIconColor: RC.muted,
                  title: Text('Earlier (${history.length - 1})',
                      style: Txt.small),
                  children: [
                    for (final e in history.skip(1).take(8))
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: _exchange(e, faded: true),
                      ),
                  ],
                ),
              ),
          ],
        ]),
      ),
    );
  }

  Widget _exchange(HermesExchange e, {bool faded = false}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (e.transcript.isNotEmpty)
            Align(
              alignment: Alignment.centerRight,
              child: Container(
                margin: const EdgeInsets.only(left: 40, bottom: 8),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                    color: _accent.withValues(alpha: faded ? 0.08 : 0.16),
                    borderRadius: BorderRadius.circular(16)),
                child: Text(e.transcript, style: Txt.body),
              ),
            ),
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(right: 24),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
                color: RC.cardHi, borderRadius: BorderRadius.circular(16)),
            child: SelectableText(
                e.response.isEmpty ? '(no reply)' : e.response,
                style: Txt.body),
          ),
        ],
      );
}

// ------------------------------------------------------------ gesture guide
/// What each ring gesture does and what the LED colours mean.
class _GestureCard extends StatelessWidget {
  const _GestureCard({this.initiallyExpanded = false});
  final bool initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SR116Store>();
    final svc = context.watch<SR116Service>();
    Widget row(IconData icon, String gesture, String what, {Color? color}) =>
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, size: 18, color: color ?? RC.muted),
            const SizedBox(width: 12),
            SizedBox(
                width: 78,
                child: Text(gesture,
                    style: Txt.body.copyWith(fontWeight: FontWeight.w600))),
            Expanded(child: Text(what, style: Txt.small)),
          ]),
        );
    final scroll = store.tapRemote;
    return RCard(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          initiallyExpanded: initiallyExpanded,
          iconColor: RC.muted,
          collapsedIconColor: RC.muted,
          title: const Text('Ring gestures & lights', style: Txt.body),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          children: [
            row(
                Icons.touch_app_outlined,
                'Hold',
                svc.ringMicPtt
                    ? 'Phone connected: talk to the app / Hermes while '
                        'holding. Phone away: records on the ring until you '
                        'let go.'
                    : 'Phone away: records on the ring until you let go. '
                        '(Turn on Push-to-talk to talk to the app.)'),
            row(Icons.looks_one_outlined, '1 tap',
                scroll ? 'Next video / scroll down' : 'Off (Tap to scroll)'),
            row(Icons.looks_two_outlined, '2 taps',
                scroll ? 'Previous video / scroll up' : 'Off (Tap to scroll)'),
            row(Icons.looks_4_outlined, '4 taps',
                'Start or stop a recording on the ring'),
            const Divider(color: RC.line, height: 12),
            const SizedBox(height: 8),
            row(Icons.circle, 'Green', 'Recording on the ring',
                color: RC.readiness),
            row(
                Icons.circle,
                'Red',
                'Hold went to the phone; nothing is being recorded on the '
                    'ring',
                color: RC.heart),
          ],
        ),
      ),
    );
  }
}

// ------------------------------------------------------------ last night
class _LastNightCard extends StatefulWidget {
  const _LastNightCard();
  @override
  State<_LastNightCard> createState() => _LastNightCardState();
}

class _LastNightCardState extends State<_LastNightCard> {
  /// Null = most recent night; otherwise the night that ended on this day.
  DateTime? _day;

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SR116Store>();
    final day = _day;
    final night = day == null
        ? lastNightSegments(store.sleep, store.heartRate)
        : nightSegmentsFor(store.sleep, store.heartRate, day);
    List<SR116Reading> inNight(List<SR116Reading> all) {
      if (night.isEmpty) return const [];
      final s = night.first.start, e = night.last.end;
      final out = [
        for (final r in all)
          if (!r.at.isBefore(s) && !r.at.isAfter(e)) r
      ];
      out.sort((a, b) => a.at.compareTo(b.at));
      return out;
    }

    var oldest = _dateOnly(DateTime.now());
    for (final s in store.sleep) {
      if (s.stage & 0x100 != 0 && s.start.isBefore(oldest)) {
        oldest = _dateOnly(s.start);
      }
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _DayTitle(
        title: 'Sleep',
        day: day,
        oldest: oldest,
        liveLabel: 'Last night',
        onChanged: (d) => setState(() => _day = d),
      ),
      RCard(
        onTap: night.isEmpty
            ? null
            : () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => SleepDetailPage(
                    night, inNight(store.heartRate), inNight(store.spo2)))),
        child: night.isEmpty
            ? SizedBox(
                height: 90,
                child: Center(
                    child: Text(
                        day == null
                            ? 'Wear the ring overnight to see sleep.'
                            : 'No sleep recorded for the night ending this day.',
                        style: Txt.small)))
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _SleepSummaryLine(night),
                  const SizedBox(height: 14),
                  Hypnogram(night, height: 120),
                  const SizedBox(height: 8),
                  _StageLegend(night),
                ],
              ),
      ),
      const SizedBox(height: 16),
    ]);
  }
}

// ------------------------------------------------------------ battery log
/// Battery % over time (read every 5 min while connected) with the drain
/// rate, for measuring idle vs recording consumption.
class _BatteryLogCard extends StatelessWidget {
  const _BatteryLogCard();

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SR116Store>();
    final svc = context.watch<SR116Service>();
    final log = store.batteryLog;
    final cutoff = DateTime.now().subtract(const Duration(hours: 12));
    final recent = [for (final r in log) if (r.at.isAfter(cutoff)) r];
    final d3 = store.batteryDrainPerHour();
    final d1 = store.batteryDrainPerHour(window: const Duration(hours: 1));
    String fmt(double? v) => v == null ? '–' : '${v.toStringAsFixed(1)}%/h';
    final hoursLeft = (d3 != null && d3 > 0 && svc.batteryPercent != null)
        ? svc.batteryPercent! / d3
        : null;
    return RCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: _kv('Now', svc.batteryPercent == null ? '–' : '${svc.batteryPercent}%')),
          Expanded(child: _kv('Last 1 h', fmt(d1))),
          Expanded(child: _kv('Last 3 h', fmt(d3))),
        ]),
        if (hoursLeft != null) ...[
          const SizedBox(height: 10),
          Text('At the 3-hour rate: about ${hoursLeft.toStringAsFixed(1)} h left.',
              style: Txt.small),
        ],
        const SizedBox(height: 14),
        if (recent.length >= 2)
          SizedBox(height: 70, width: double.infinity,
              child: CustomPaint(painter: _BatteryPainter(recent)))
        else
          Text('Readings appear every 5 minutes while the ring is connected.',
              style: Txt.small),
        const SizedBox(height: 10),
        Text(
            'To measure recording drain: note the rate idle for an hour, then '
            'record for an hour (4 taps on, 4 taps off) and compare.',
            style: Txt.small.copyWith(color: RC.faint)),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: svc.isConnected ? () => svc.readBattery() : null,
            child: const Text('Read now'),
          ),
        ),
      ]),
    );
  }

  Widget _kv(String k, String v) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(k.toUpperCase(), style: Txt.eyebrow.copyWith(fontSize: 10)),
          const SizedBox(height: 2),
          Text(v, style: Txt.big(RC.text, 18)),
        ],
      );
}

class _BatteryPainter extends CustomPainter {
  _BatteryPainter(this.pts);
  final List<SR116Reading> pts;

  @override
  void paint(Canvas canvas, Size size) {
    final t0 = pts.first.at.millisecondsSinceEpoch.toDouble();
    final t1 = pts.last.at.millisecondsSinceEpoch.toDouble();
    final span = (t1 - t0).clamp(1, double.infinity);
    var lo = pts.map((p) => p.value).reduce((a, b) => a < b ? a : b).toDouble();
    var hi = pts.map((p) => p.value).reduce((a, b) => a > b ? a : b).toDouble();
    if (hi - lo < 10) {
      final mid = (hi + lo) / 2;
      lo = mid - 5;
      hi = mid + 5;
    }
    Offset at(SR116Reading p) => Offset(
        (p.at.millisecondsSinceEpoch - t0) / span * size.width,
        size.height - (p.value - lo) / (hi - lo) * size.height);
    final path = Path()..moveTo(at(pts.first).dx, at(pts.first).dy);
    for (final p in pts.skip(1)) {
      final o = at(p);
      path.lineTo(o.dx, o.dy);
    }
    canvas.drawPath(
        path,
        Paint()
          ..color = RC.readiness
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(covariant _BatteryPainter old) => old.pts != pts;
}


// ------------------------------------------------------------ find my ring
class _FindRingCard extends StatelessWidget {
  const _FindRingCard();

  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final on = svc.findMode;
    final rssi = svc.findRssi;
    final seen = svc.findSeenAt;
    final age = seen == null ? null : DateTime.now().difference(seen).inSeconds;
    final fresh = age != null && age <= 6;
    String hint;
    if (rssi == null || !fresh) {
      hint = 'No signal — keep moving around';
    } else if (rssi >= -55) {
      hint = 'Very close — within arm\'s reach';
    } else if (rssi >= -68) {
      hint = 'Close — a metre or two';
    } else if (rssi >= -80) {
      hint = 'Same room';
    } else {
      hint = 'Far, or behind something';
    }
    // -100 dBm (nothing) .. -40 dBm (touching)
    final level =
        (rssi == null || !fresh) ? 0.0 : ((rssi + 100) / 60).clamp(0.0, 1.0);
    return RCard(
      padding: const EdgeInsets.all(16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.travel_explore_rounded, color: _accent),
          const SizedBox(width: 12),
          const Expanded(child: Text('Find my ring', style: Txt.h2)),
          Switch(
              value: on,
              activeThumbColor: _accent,
              onChanged: (v) => svc.setFindMode(v)),
        ]),
        if (on) ...[
          const SizedBox(height: 8),
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(rssi == null || !fresh ? '—' : '$rssi',
                style: Txt.h2.copyWith(fontSize: 44)),
            const SizedBox(width: 6),
            Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text('dBm', style: Txt.small)),
            const Spacer(),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                  svc.findFlashing
                      ? 'Flashing the LED…'
                      : (fresh ? 'Live' : 'Listening…'),
                  style: Txt.small.copyWith(
                      color: fresh || svc.findFlashing
                          ? RC.readiness
                          : RC.muted)),
            ),
          ]),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
                value: level,
                minHeight: 12,
                color: _accent,
                backgroundColor: RC.line),
          ),
          const SizedBox(height: 10),
          Text(hint, style: Txt.body),
          const SizedBox(height: 4),
          Text('A number closer to zero means closer. The ring is '
              'disconnected while this is on.',
              style: Txt.small),
          if (!fresh) ...[
            const SizedBox(height: 10),
            Text(
                'No signal? The ring only broadcasts when nothing is connected '
                'to it, and Android keeps it connected as an input device. '
                'Open Bluetooth settings, tap the ring and turn "Input '
                'device" off, then come back. Turn it on again afterwards '
                'for tap gestures.',
                style: Txt.small.copyWith(color: RC.text)),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                  foregroundColor: _accent,
                  minimumSize: const Size.fromHeight(44)),
              onPressed: () => const MethodChannel('ringularity/system')
                  .invokeMethod('bluetoothSettings'),
              icon: const Icon(Icons.bluetooth_searching_rounded),
              label: const Text('Open Bluetooth settings'),
            ),
          ],
          const SizedBox(height: 10),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
                foregroundColor: _accent,
                minimumSize: const Size.fromHeight(44)),
            onPressed: svc.findFlashing ? null : () => svc.findFlash(),
            icon: const Icon(Icons.lightbulb_outline_rounded),
            label: Text(svc.findFlashing
                ? 'Connecting and flashing…'
                : 'Flash the LED now'),
          ),
          const SizedBox(height: 4),
          Text(
              'Readings: ${svc.findReadings}'
              '${age == null ? '' : ' · last ${age}s ago'}',
              style: Txt.small.copyWith(color: RC.faint)),
        ] else
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
                'Shows how strong the ring\'s signal is and flashes its LED '
                'whenever it connects.',
                style: Txt.small),
          ),
      ]),
    );
  }
}
