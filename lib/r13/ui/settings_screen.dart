import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../screens/debug/debug_screen.dart';
import '../../services/ble/ble_service.dart';
import '../r13_controller.dart';
import '../r13_protocol.dart';
import '../r13_store.dart';
import 'r13_theme.dart';
import 'remote_test_screen.dart';
import 'scroll_mode_card.dart';
import 'firmware_screen.dart';

class R13SettingsScreen extends StatefulWidget {
  const R13SettingsScreen({super.key});
  @override
  State<R13SettingsScreen> createState() => _R13SettingsScreenState();
}

class _R13SettingsScreenState extends State<R13SettingsScreen> {
  double? _goalDrag;

  @override
  Widget build(BuildContext context) {
    final ble = context.watch<BleService>();
    final c = ble.r13;
    final p = c.store.profile;
    final connected = ble.isR13 && ble.isConnected;

    return ListenableBuilder(
      listenable: Listenable.merge([c, c.store]),
      builder: (context, _) => GlowBackground(
        child: SafeArea(
          bottom: false,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
            children: [
              const Text('SETTINGS', style: Txt.eyebrow),
              const SizedBox(height: 6),
              const Text('You & your ring', style: Txt.title),
              const SizedBox(height: 20),
              _ringCard(context, ble, c, connected),
              const SectionTitle('Daily goal'),
              RCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      const Icon(Icons.flag_rounded,
                          color: RC.activity, size: 20),
                      const SizedBox(width: 10),
                      const Text('Steps', style: Txt.body),
                      const Spacer(),
                      Text(
                          NumberFormat.decimalPattern()
                              .format((_goalDrag ?? p.stepGoal).round()),
                          style: Txt.big(RC.text, 22)),
                    ]),
                    Slider(
                      value: _goalDrag ?? p.stepGoal.toDouble(),
                      min: 2000,
                      max: 20000,
                      divisions: 36,
                      activeColor: RC.activity,
                      thumbColor: RC.activity,
                      onChanged: (v) => setState(() => _goalDrag = v),
                      onChangeEnd: (v) {
                        setState(() => _goalDrag = null);
                        c.updateProfile((p) => p.stepGoal = v.round());
                      },
                    ),
                  ],
                ),
              ),
              const SectionTitle('About you'),
              RCard(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(children: [
                  _row(
                      Icons.height_rounded,
                      'Height',
                      '${p.heightCm} cm',
                      () => _number(context, 'Height (cm)', p.heightCm, 120,
                          220, (v) => c.updateProfile((p) => p.heightCm = v))),
                  _row(
                      Icons.monitor_weight_outlined,
                      'Weight',
                      '${p.weightKg} kg',
                      () => _number(context, 'Weight (kg)', p.weightKg, 30, 200,
                          (v) => c.updateProfile((p) => p.weightKg = v))),
                  _row(
                      Icons.cake_outlined,
                      'Age',
                      '${p.age}',
                      () => _number(context, 'Age', p.age, 10, 100,
                          (v) => c.updateProfile((p) => p.age = v))),
                  _row(
                      Icons.person_outline,
                      'Sex',
                      p.sex == 0 ? 'Male' : 'Female',
                      () => c.updateProfile((p) => p.sex = 1 - p.sex)),
                ]),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(4, 10, 4, 0),
                child: Text(
                    'Used by the ring to estimate distance and calories.',
                    style: TextStyle(fontSize: 12, color: RC.faint)),
              ),
              const SectionTitle('Automatic monitoring'),
              RCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Only rings that answer the sleep-switch query get a toggle;
                    // the R13 rejects it and always tracks sleep.
                    if (c.sleepTracking != null) ...[
                      _toggle(
                          Icons.nightlight_round,
                          RC.sleep,
                          'Sleep tracking',
                          c.sleepTracking!,
                          connected ? (v) => c.setSleepTracking(v) : null),
                      const Divider(height: 28),
                    ],
                    _toggle(
                        Icons.favorite_rounded,
                        RC.heart,
                        'Heart rate & HRV',
                        p.autoHr,
                        (v) => c.updateProfile((p) => p.autoHr = v)),
                    if (p.autoHr)
                      _intervals([5, 10, 15, 30, 60], p.autoHrMinutes, RC.heart,
                          (v) => c.updateProfile((p) => p.autoHrMinutes = v)),
                    const Divider(height: 28),
                    _toggle(
                        Icons.water_drop_rounded,
                        RC.oxygen,
                        'Blood oxygen',
                        p.autoSpo2,
                        (v) => c.updateProfile((p) => p.autoSpo2 = v)),
                    if (p.autoSpo2)
                      _intervals([30, 60, 120], p.autoSpo2Minutes, RC.oxygen,
                          (v) => c.updateProfile((p) => p.autoSpo2Minutes = v)),
                    const SizedBox(height: 10),
                    const Text(
                        'More frequent readings give richer trends but use more ring battery.',
                        style: TextStyle(fontSize: 12, color: RC.faint)),
                  ],
                ),
              ),
              const SectionTitle('Your data'),
              RCard(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(children: [
                  _row(
                      Icons.storage_rounded,
                      'Stored on this phone',
                      '${[
                        for (final m in R13Metric.values) c.store.count(m)
                      ].reduce((a, b) => a + b)} records',
                      null),
                  _row(Icons.ios_share_rounded, 'Export as CSV', '',
                      () => _export(context, c.store)),
                ]),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(4, 10, 4, 0),
                child: Text(
                    'Everything stays on your phone. Nothing is uploaded anywhere.',
                    style: TextStyle(fontSize: 12, color: RC.faint)),
              ),
              const SectionTitle('Ring display'),
              RCard(
                child: _toggle(
                    Icons.schedule_rounded,
                    RC.muted,
                    '24-hour clock',
                    p.clock24,
                    connected
                        ? (v) => c.updateProfile((p) => p.clock24 = v)
                        : null),
              ),
              const SectionTitle('Ring controls'),
              const ScrollModeCard(),
              const SectionTitle('Advanced'),
              RCard(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Column(children: [
                  _row(
                      Icons.touch_app_rounded,
                      'Ring remote test',
                      '',
                      () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => const RemoteTestScreen()))),
                  _row(
                      Icons.system_update_alt_rounded,
                      'Firmware',
                      c.firmwareVersion ?? '',
                      () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => const FirmwareScreen()))),
                  _row(
                      Icons.code_rounded,
                      'Developer tools',
                      '',
                      () => Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) =>
                              const Scaffold(body: DebugScreen())))),
                  _row(
                      connected
                          ? Icons.link_off_rounded
                          : Icons.bluetooth_searching_rounded,
                      connected ? 'Disconnect ring' : 'Connect ring',
                      '',
                      () => connected ? ble.disconnect() : ble.startScan()),
                ]),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _ringCard(
      BuildContext context, BleService ble, R13Controller c, bool connected) {
    final syncing = c.syncState == R13SyncState.syncing;
    return RCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Container(
              width: 52,
              height: 52,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                    color: connected ? RC.readiness : RC.faint, width: 5),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('R13 Smart Ring', style: Txt.h2),
                  const SizedBox(height: 4),
                  Text(
                    connected
                        ? '${c.battery == null ? 'Connected' : 'Battery ${c.battery}%${c.charging ? ' · charging' : ''}'}'
                        : 'Not connected',
                    style: Txt.small,
                  ),
                  if (c.store.lastSync != null)
                    Text('Last sync ${ago(c.store.lastSync!)}',
                        style: Txt.small.copyWith(fontSize: 12)),
                ],
              ),
            ),
          ]),
          if (syncing) ...[
            const SizedBox(height: 16),
            LinearProgressIndicator(
              value: c.syncProgress,
              backgroundColor: RC.readiness.withValues(alpha: 0.12),
              valueColor: const AlwaysStoppedAnimation(RC.readiness),
              borderRadius: BorderRadius.circular(4),
            ),
            const SizedBox(height: 6),
            Text('Syncing ${c.syncLabel.toLowerCase()}…', style: Txt.small),
          ],
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: _pill(Icons.sync_rounded, 'Sync now',
                  connected && !syncing ? c.syncHistory : null),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _pill(
                  Icons.schedule_rounded,
                  'Set clock',
                  connected
                      ? () async {
                          await c.syncClock();
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                    content:
                                        Text('Ring clock set to phone time')));
                          }
                        }
                      : null),
            ),
          ]),
        ],
      ),
    );
  }

  Widget _pill(IconData icon, String label, VoidCallback? onTap) =>
      OutlinedButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 18),
        label: Text(label),
        style: OutlinedButton.styleFrom(
          foregroundColor: RC.text,
          side: const BorderSide(color: RC.line),
          padding: const EdgeInsets.symmetric(vertical: 14),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
      );

  Widget _row(IconData icon, String label, String value, VoidCallback? onTap) =>
      ListTile(
        onTap: onTap,
        leading: Icon(icon, color: RC.muted, size: 22),
        title: Text(label, style: Txt.body),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(value, style: Txt.small),
          if (onTap != null) ...[
            const SizedBox(width: 4),
            const Icon(Icons.chevron_right, color: RC.faint),
          ],
        ]),
      );

  Widget _toggle(IconData icon, Color color, String label, bool value,
          ValueChanged<bool>? onChanged) =>
      Row(children: [
        Icon(icon, color: color, size: 20),
        const SizedBox(width: 12),
        Expanded(child: Text(label, style: Txt.body)),
        Switch(value: value, onChanged: onChanged),
      ]);

  Widget _intervals(
          List<int> options, int value, Color color, ValueChanged<int> onTap) =>
      Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Wrap(spacing: 8, children: [
          for (final o in options)
            ChoiceChip(
              label: Text(o < 60 ? '$o min' : '${o ~/ 60} h'),
              selected: o == value,
              onSelected: (_) => onTap(o),
              selectedColor: color.withValues(alpha: 0.2),
              backgroundColor: RC.cardHi,
              side: BorderSide(color: o == value ? color : RC.line),
              labelStyle: TextStyle(
                  color: o == value ? RC.text : RC.muted,
                  fontWeight: FontWeight.w600),
              showCheckmark: false,
            ),
        ]),
      );

  Future<void> _number(BuildContext context, String title, int current, int min,
      int max, ValueChanged<int> onSave) async {
    final ctl = TextEditingController(text: '$current');
    final v = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: RC.bgTop,
        title: Text(title),
        content: TextField(
          controller: ctl,
          autofocus: true,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, int.tryParse(ctl.text)),
              child: const Text('Save')),
        ],
      ),
    );
    if (v != null && v >= min && v <= max) onSave(v);
  }

  Future<void> _export(BuildContext context, R13Store store) async {
    final dir = await getTemporaryDirectory();
    final f = File(
        '${dir.path}/ring-data-${DateFormat('yyyy-MM-dd').format(DateTime.now())}.csv');
    await f.writeAsString(store.toCsv());
    await SharePlus.instance.share(ShareParams(files: [XFile(f.path)]));
  }
}
