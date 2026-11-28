// SR116 recorder-ring experience, styled to match the R13 (shared RC design
// system). Tabs: Record · Health · Activity · Settings. Fully on-device.
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../r13/ui/r13_theme.dart';
import 'sr116_service.dart';
import 'sr116_store.dart';
import 'sr116_transcriber.dart';

const Color _accent = RC.hrv; // purple — the recorder's signature colour

class SR116Shell extends StatefulWidget {
  const SR116Shell({super.key});
  @override
  State<SR116Shell> createState() => _SR116ShellState();
}

class _SR116ShellState extends State<SR116Shell> {
  int index = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      context.read<SR116Service>().startAutoConnect();
    });
  }

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light.copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: RC.bg),
        child: Theme(
          data: r13Theme(),
          child: Scaffold(
            backgroundColor: RC.bg,
            body: IndexedStack(index: index, children: const [
              _RecordTab(),
              _HealthTab(),
              _ActivityTab(),
              _SettingsTab(),
            ]),
            bottomNavigationBar: DecoratedBox(
              decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: RC.line, width: 0.5))),
              child: NavigationBar(
                selectedIndex: index,
                onDestinationSelected: (i) => setState(() => index = i),
                labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                destinations: const [
                  NavigationDestination(
                      icon: Icon(Icons.mic_none_rounded),
                      selectedIcon: Icon(Icons.mic_rounded),
                      label: 'Record'),
                  NavigationDestination(
                      icon: Icon(Icons.favorite_border_rounded),
                      selectedIcon: Icon(Icons.favorite_rounded),
                      label: 'Health'),
                  NavigationDestination(
                      icon: Icon(Icons.directions_walk_rounded),
                      label: 'Activity'),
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
  const _Header({required this.eyebrow, required this.title, this.back = false});
  final String eyebrow;
  final String title;
  final bool back;
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final busy = svc.status != SR116Status.idle &&
        svc.status != SR116Status.connected;
    final connected = svc.isConnected;
    final dot = connected ? RC.readiness : (busy ? _accent : RC.faint);
    final label = connected
        ? (svc.batteryPercent != null ? 'Connected · ${svc.batteryPercent}%'
            : 'Connected')
        : (busy ? 'Working…' : 'Not connected');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Row(children: [
            if (back)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: InkWell(
                  borderRadius: BorderRadius.circular(20),
                  onTap: () => Navigator.of(context).maybePop(),
                  child: const Padding(
                    padding: EdgeInsets.all(6),
                    child: Icon(Icons.arrow_back_ios_new_rounded,
                        size: 18, color: RC.muted),
                  ),
                ),
              ),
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
  const _StatusLine();
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    if (svc.lastMessage.isEmpty) return const SizedBox.shrink();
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
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
          children: [
            const _Header(eyebrow: 'SR116 Recorder', title: 'Recordings', back: true),
            const SizedBox(height: 24),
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
                      Text(syncing ? 'Syncing…' : 'Sync from ring',
                          style: Txt.h2),
                      const SizedBox(height: 4),
                      Text('4-tap the ring to record (green LED), then sync.',
                          style: Txt.small),
                    ],
                  ),
                ),
              ]),
            ),
            const _StatusLine(),
            const SectionTitle('Recordings'),
            if (store.recordings.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 40),
                child: Center(
                    child: Text('No recordings yet.', style: Txt.small)),
              )
            else
              ...store.recordings.map((r) => _RecordingCard(rec: r)),
          ],
        ),
      ),
    );
  }
}

class _RecordingCard extends StatefulWidget {
  const _RecordingCard({required this.rec});
  final SR116Recording rec;
  @override
  State<_RecordingCard> createState() => _RecordingCardState();
}

class _RecordingCardState extends State<_RecordingCard> {
  static final AudioPlayer _player = AudioPlayer();
  bool _playing = false;
  bool _transcribing = false;

  Future<void> _toggle() async {
    if (_playing) {
      await _player.stop();
      setState(() => _playing = false);
      return;
    }
    await _player.play(DeviceFileSource(widget.rec.wavPath));
    setState(() => _playing = true);
    _player.onPlayerComplete.first.then((_) {
      if (mounted) setState(() => _playing = false);
    });
  }

  Future<void> _transcribe() async {
    final store = context.read<SR116Store>();
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _transcribing = true);
    try {
      final text = await SR116Transcriber.instance.transcribeWav(
        widget.rec.wavPath,
        onStatus: (s) => messenger
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(s))),
      );
      store.setTranscript(widget.rec.id, text, 'auto');
    } catch (e) {
      messenger.showSnackBar(
          SnackBar(content: Text('Transcription failed: $e')));
    } finally {
      if (mounted) setState(() => _transcribing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.rec;
    final d = r.recordedAt;
    final when = '${d.year}-${_2(d.month)}-${_2(d.day)}  ${_2(d.hour)}:${_2(d.minute)}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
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
                          ? Icons.stop_rounded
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
                    Text(when, style: Txt.h2.copyWith(fontSize: 16)),
                    const SizedBox(height: 2),
                    Text('${r.durationSec.toStringAsFixed(1)} s',
                        style: Txt.small),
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
              IconButton(
                icon: const Icon(Icons.delete_outline_rounded, color: RC.faint),
                onPressed: () =>
                    context.read<SR116Store>().deleteRecording(r),
              ),
            ]),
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
    final hrSpark =
        store.heartRate.take(20).map((e) => e.value.toDouble()).toList().reversed.toList();
    return GlowBackground(
      tint: RC.heart,
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
          children: [
            const _Header(eyebrow: 'Vitals', title: 'Health'),
            const SizedBox(height: 24),
            Row(children: [
              Expanded(
                child: _MetricCard(
                  label: 'Heart Rate',
                  value: store.lastHr?.value.toString() ?? '–',
                  unit: 'bpm',
                  color: RC.heart,
                  icon: Icons.favorite_rounded,
                  sub: store.lastHr != null ? ago(store.lastHr!.at) : 'tap measure',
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
            const _StatusLine(),
            if (hrSpark.length > 1) ...[
              const SectionTitle('Heart rate trend'),
              RCard(child: Sparkline(hrSpark, color: RC.heart, height: 60)),
            ],
            const SectionTitle('History'),
            ...store.heartRate.take(40).map((h) => _ReadingRow(
                icon: Icons.favorite_rounded,
                color: RC.heart,
                text: '${h.value} bpm',
                at: h.at)),
            ...store.spo2.take(40).map((h) => _ReadingRow(
                icon: Icons.bloodtype_rounded,
                color: RC.oxygen,
                text: '${h.value} %',
                at: h.at)),
            if (store.heartRate.isEmpty && store.spo2.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Center(
                    child: Text('Wear the ring, then measure.',
                        style: Txt.small)),
              ),
          ],
        ),
      ),
    );
  }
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

class _ReadingRow extends StatelessWidget {
  const _ReadingRow(
      {required this.icon,
      required this.color,
      required this.text,
      required this.at});
  final IconData icon;
  final Color color;
  final String text;
  final DateTime at;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 12),
          Expanded(child: Text(text, style: Txt.body)),
          Text(ago(at), style: Txt.small),
        ]),
      );
}

// ---------------------------------------------------------------- Activity tab
class _ActivityTab extends StatelessWidget {
  const _ActivityTab();
  @override
  Widget build(BuildContext context) {
    final svc = context.watch<SR116Service>();
    final store = context.watch<SR116Store>();
    final busy = svc.status == SR116Status.measuring;
    final a = store.activity;
    const goal = 8000;
    return GlowBackground(
      tint: RC.activity,
      child: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
          children: [
            const _Header(eyebrow: 'Today', title: 'Activity'),
            const SizedBox(height: 24),
            RCard(
              child: Row(children: [
                ScoreRing(
                  value: a == null
                      ? 0
                      : ((a.steps / goal) * 100).clamp(0, 100).round(),
                  color: RC.activity,
                  size: 104,
                  center: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('${a?.steps ?? 0}', style: Txt.big(RC.text, 24)),
                      Text('steps', style: Txt.small),
                    ],
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _stat('Distance',
                          '${((a?.distanceM ?? 0) / 1000).toStringAsFixed(2)} km',
                          RC.oxygen),
                      const SizedBox(height: 14),
                      _stat('Calories', '${a?.calories ?? 0} kcal', RC.heart),
                      const SizedBox(height: 14),
                      _stat('Goal', '$goal steps', RC.muted),
                    ],
                  ),
                ),
              ]),
            ),
            const SizedBox(height: 14),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(
                  backgroundColor: RC.activity.withValues(alpha: 0.15),
                  foregroundColor: RC.activity,
                  minimumSize: const Size.fromHeight(48)),
              onPressed: busy ? null : () => svc.refreshActivity(),
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Refresh activity'),
            ),
            const _StatusLine(),
            const SectionTitle('Last night'),
            RCard(
              child: store.sleep.isEmpty
                  ? SizedBox(
                      height: 90,
                      child: Center(
                          child: Text(
                              'Wear the ring overnight to see sleep.',
                              style: Txt.small)))
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Hypnogram(store.sleep, height: 120),
                        const SizedBox(height: 8),
                        Row(children: [
                          for (final s in const [1, 2, 4, 3])
                            Padding(
                              padding: const EdgeInsets.only(right: 14),
                              child: Row(children: [
                                Container(
                                    width: 10,
                                    height: 10,
                                    decoration: BoxDecoration(
                                        color: RC.stage(s),
                                        borderRadius:
                                            BorderRadius.circular(3))),
                                const SizedBox(width: 5),
                                Text(RC.stageName(s), style: Txt.small),
                              ]),
                            ),
                        ]),
                      ],
                    ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                  'Steps/distance/calories layout is being validated — walk a '
                  'bit and refresh to confirm the numbers.',
                  style: Txt.small.copyWith(color: RC.faint)),
            ),
          ],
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
                _row('Device', svc.deviceName ?? 'SR116'),
                const Divider(color: RC.line, height: 24),
                _row('Battery',
                    svc.batteryPercent != null ? '${svc.batteryPercent}%' : '–'),
                const Divider(color: RC.line, height: 24),
                _row('Status', svc.isConnected ? 'Connected' : 'Disconnected'),
              ]),
            ),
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
            else
              FilledButton.tonalIcon(
                style: FilledButton.styleFrom(
                    backgroundColor: _accent.withValues(alpha: 0.15),
                    foregroundColor: _accent,
                    minimumSize: const Size.fromHeight(48)),
                onPressed: () => svc.connect(),
                icon: const Icon(Icons.bluetooth_rounded),
                label: const Text('Connect'),
              ),
            const SectionTitle('Preferences'),
            RCard(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(children: [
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
                const Divider(color: RC.line, height: 1),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: RC.heart,
                  title: const Text('Auto heart rate (every 5 min)',
                      style: Txt.body),
                  subtitle: Text(
                      svc.isConnected
                          ? 'Ring measures HR all day on its own'
                          : 'Connect the ring to change this',
                      style: Txt.small),
                  value: context.watch<SR116Store>().autoHr,
                  onChanged: svc.isConnected
                      ? (v) => svc.setAutoHeartRate(v)
                      : null,
                ),
              ]),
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
                      'phone. Audio is never sent to any server.',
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
