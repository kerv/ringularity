import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../services/ble/ble_service.dart';
import '../r13_controller.dart';
import '../r13_insights.dart';
import '../r13_protocol.dart';
import '../r13_store.dart';
import 'r13_theme.dart';
import 'sleep_screen.dart';

class TodayScreen extends StatelessWidget {
  const TodayScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final ble = context.watch<BleService>();
    final c = ble.r13;
    return ListenableBuilder(
      listenable: Listenable.merge([c, c.store]),
      builder: (context, _) {
        final ins = R13Insights(c.store);
        final now = DateTime.now();
        final readiness = ins.readinessScore();
        final sleep = ins.sleepScore();
        final activity = ins.activityScore();
        return GlowBackground(
          child: SafeArea(
            bottom: false,
            child: RefreshIndicator(
              color: RC.readiness,
              backgroundColor: RC.card,
              onRefresh: () async {
                await c.refresh();
                await c.syncHistory();
              },
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 32),
                children: [
                  _Header(ble: ble, c: c),
                  const SizedBox(height: 8),
                  Text(DateFormat('EEEE, MMMM d').format(now).toUpperCase(),
                      style: Txt.eyebrow),
                  const SizedBox(height: 6),
                  Text(greeting(now), style: Txt.title),
                  const SizedBox(height: 28),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _ScoreButton('Readiness', readiness, RC.readiness),
                      _ScoreButton('Sleep', sleep, RC.sleep),
                      _ScoreButton('Activity', activity, RC.activity),
                    ],
                  ),
                  const SizedBox(height: 28),
                  RCard(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.auto_awesome,
                            color: RC.readiness, size: 20),
                        const SizedBox(width: 14),
                        Expanded(child: Text(ins.headline(), style: Txt.body)),
                      ],
                    ),
                  ),
                  const SectionTitle('Body'),
                  _VitalsGrid(c: c, ins: ins),
                  const SectionTitle('Activity'),
                  _ActivityCard(c: c, ins: ins),
                  const SectionTitle('Last night'),
                  _SleepCard(ins: ins),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.ble, required this.c});
  final BleService ble;
  final R13Controller c;

  @override
  Widget build(BuildContext context) {
    final connected = ble.isR13 && ble.isConnected;
    final syncing = c.syncState == R13SyncState.syncing;
    final String text;
    final Color dot;
    if (syncing) {
      text = 'Syncing ${c.syncLabel.toLowerCase()}…';
      dot = RC.readiness;
    } else if (connected) {
      text = c.store.lastSync == null
          ? 'Connected'
          : 'Synced ${ago(c.store.lastSync!)}';
      dot = RC.readiness;
    } else {
      text = 'Looking for ring…';
      dot = RC.faint;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
              color: RC.card.withValues(alpha: 0.8),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: RC.line)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (syncing)
              const SizedBox.square(
                  dimension: 10,
                  child: CircularProgressIndicator(
                      strokeWidth: 1.5, color: RC.readiness))
            else
              Container(
                  width: 8,
                  height: 8,
                  decoration:
                      BoxDecoration(color: dot, shape: BoxShape.circle)),
            const SizedBox(width: 8),
            Text(text, style: Txt.small.copyWith(color: RC.text)),
          ]),
        ),
        const Spacer(),
        if (c.battery != null)
          Row(children: [
            Icon(
                c.charging
                    ? Icons.battery_charging_full
                    : c.battery! > 60
                        ? Icons.battery_full
                        : c.battery! > 25
                            ? Icons.battery_4_bar
                            : Icons.battery_1_bar,
                size: 18,
                color: c.battery! > 20 ? RC.muted : RC.heart),
            const SizedBox(width: 4),
            Text('${c.battery}%', style: Txt.small),
          ]),
      ]),
    );
  }
}

class _ScoreButton extends StatelessWidget {
  const _ScoreButton(this.name, this.score, this.color);
  final String name;
  final Score score;
  final Color color;

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: () => showScoreSheet(context, name, score, color),
        child:
            ScoreRing(value: score.value, color: color, size: 94, label: name),
      );
}

void showScoreSheet(
    BuildContext context, String name, Score score, Color color) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.62,
      maxChildSize: 0.9,
      builder: (_, controller) => ListView(
        controller: controller,
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
        children: [
          Row(children: [
            ScoreRing(value: score.value, color: color, size: 76, stroke: 6),
            const SizedBox(width: 20),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name.toUpperCase(), style: Txt.eyebrow),
                    const SizedBox(height: 4),
                    Text(score.label, style: Txt.title.copyWith(fontSize: 24)),
                    if (score.calibrating)
                      const Padding(
                        padding: EdgeInsets.only(top: 4),
                        child: Text('Calibrating · a few more nights needed',
                            style: Txt.small),
                      ),
                  ]),
            ),
          ]),
          const SizedBox(height: 20),
          const Divider(),
          const SizedBox(height: 8),
          const Text('CONTRIBUTORS', style: Txt.eyebrow),
          const SizedBox(height: 4),
          if (score.contributors.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Text(
                  'Not enough data yet. Keep wearing your ring and it will fill in.',
                  style: Txt.small),
            ),
          for (final c in score.contributors)
            ContributorBar(
                label: c.label, detail: c.detail, score: c.score, color: color),
          const SizedBox(height: 16),
          const Text(
            'Scores are estimates from your ring\'s sensors, for general wellness only — not medical advice.',
            style: TextStyle(fontSize: 12, color: RC.faint, height: 1.4),
          ),
        ],
      ),
    ),
  );
}

class _VitalsGrid extends StatelessWidget {
  const _VitalsGrid({required this.c, required this.ins});
  final R13Controller c;
  final R13Insights ins;

  List<double> _recent(R13Metric m) => c.store
      .series(m, from: DateTime.now().subtract(const Duration(hours: 24)))
      .map((e) => e.value)
      .toList();

  @override
  Widget build(BuildContext context) {
    final rhr = ins.restingHr(ins.today);
    final hr = c.store.latest(R13Metric.heartRate);
    final hrv = c.store.latest(R13Metric.hrv);
    final spo2 = c.store.latest(R13Metric.spo2);
    final stress = ins.stressEstimate();
    final temp = c.store.latest(R13Metric.temperature);
    final tiles = <Widget>[
      _Vital('Heart rate', hr?.value.round().toString(), 'bpm', RC.heart,
          Icons.favorite_rounded, _recent(R13Metric.heartRate),
          sub: hr == null ? null : ago(hr.key)),
      _Vital('Resting HR', rhr?.round().toString(), 'bpm', RC.heart,
          Icons.bedtime_rounded, const [],
          sub: rhr == null ? 'After a night' : 'Lowest 30 min'),
      _Vital('HRV', hrv?.value.round().toString(), 'ms', RC.hrv,
          Icons.graphic_eq_rounded, _recent(R13Metric.hrv),
          sub: hrv == null ? null : ago(hrv.key)),
      _Vital('Blood oxygen', spo2?.value.toStringAsFixed(0), '%', RC.oxygen,
          Icons.water_drop_rounded, _recent(R13Metric.spo2),
          sub: spo2 == null ? null : ago(spo2.key)),
      _Vital('Stress', stress?.$2, '', RC.stress, Icons.spa_rounded, const [],
          sub: stress == null
              ? 'Needs recent HR & HRV'
              : 'Estimate · ${stress.$1}/100'),
      if (temp != null)
        _Vital('Skin temp', temp.value.toStringAsFixed(1), '°C', RC.activity,
            Icons.thermostat_rounded, _recent(R13Metric.temperature),
            sub: ago(temp.key)),
    ];
    return GridView.count(
      padding: EdgeInsets.zero,
      crossAxisCount: 2,
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      mainAxisSpacing: 12,
      crossAxisSpacing: 12,
      childAspectRatio: 1.25,
      children: tiles,
    );
  }
}

class _Vital extends StatelessWidget {
  const _Vital(
      this.label, this.value, this.unit, this.color, this.icon, this.trend,
      {this.sub});
  final String label;
  final String? value;
  final String unit;
  final Color color;
  final IconData icon;
  final List<double> trend;
  final String? sub;

  @override
  Widget build(BuildContext context) => RCard(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 6),
              Expanded(
                  child: Text(label,
                      style: Txt.small, overflow: TextOverflow.ellipsis)),
            ]),
            const Spacer(),
            Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(value ?? '–', style: Txt.big(RC.text, 30)),
                const SizedBox(width: 4),
                Text(unit, style: Txt.small),
              ],
            ),
            if (trend.length >= 2)
              Sparkline(trend, color: color, height: 22)
            else
              Text(sub ?? 'No reading yet',
                  style: Txt.small.copyWith(fontSize: 12, color: RC.faint)),
          ],
        ),
      );
}

class _ActivityCard extends StatelessWidget {
  const _ActivityCard({required this.c, required this.ins});
  final R13Controller c;
  final R13Insights ins;

  @override
  Widget build(BuildContext context) {
    final goal = c.store.profile.stepGoal;
    final steps = c.steps ?? ins.stepsOn(ins.today);
    final day = c.store.daily[dayKey(ins.today)];
    final km = (c.distanceM ?? day?.distanceM ?? 0) / 1000;
    final kcal = c.calories ?? day?.calories ?? 0;
    final streak = ins.streak();
    final pct = (steps / goal).clamp(0.0, 1.0);
    return RCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(NumberFormat.decimalPattern().format(steps),
                  style: Txt.big(RC.text, 40)),
              const SizedBox(width: 8),
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                    '/ ${NumberFormat.decimalPattern().format(goal)} steps',
                    style: Txt.small),
              ),
            ],
          ),
          const SizedBox(height: 14),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: pct),
              duration: const Duration(milliseconds: 900),
              curve: Curves.easeOutCubic,
              builder: (_, v, __) => LinearProgressIndicator(
                value: v,
                minHeight: 8,
                backgroundColor: RC.activity.withValues(alpha: 0.12),
                valueColor: const AlwaysStoppedAnimation(RC.activity),
              ),
            ),
          ),
          const SizedBox(height: 18),
          Row(children: [
            _mini(Icons.route_rounded, '${km.toStringAsFixed(2)} km'),
            _mini(Icons.local_fire_department_rounded, '$kcal kcal'),
            _mini(Icons.bolt_rounded,
                streak == 0 ? 'No streak' : '$streak-day streak'),
          ]),
        ],
      ),
    );
  }

  Widget _mini(IconData i, String t) => Expanded(
        child: Row(children: [
          Icon(i, size: 16, color: RC.activity),
          const SizedBox(width: 6),
          Flexible(
              child:
                  Text(t, style: Txt.small, overflow: TextOverflow.ellipsis)),
        ]),
      );
}

class _SleepCard extends StatelessWidget {
  const _SleepCard({required this.ins});
  final R13Insights ins;

  @override
  Widget build(BuildContext context) {
    final night = ins.nightEnding(ins.today);
    if (night == null) {
      return const RCard(
        child: Row(children: [
          Icon(Icons.nightlight_round, color: RC.sleep),
          SizedBox(width: 14),
          Expanded(
            child: Text(
                'No sleep recorded yet. Wear your ring to bed tonight and your sleep stages will show up here.',
                style: Txt.small),
          ),
        ]),
      );
    }
    return RCard(
      onTap: () => Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => SleepScreen(day: ins.today))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Text(fmtDuration(night.asleep), style: Txt.big(RC.text, 32)),
            const Spacer(),
            Text('${hm(night.start)} – ${hm(night.end)}', style: Txt.small),
            const Icon(Icons.chevron_right, color: RC.faint),
          ]),
          const SizedBox(height: 14),
          Hypnogram(night.segments, height: 72),
          const SizedBox(height: 14),
          Row(children: [
            for (final s in [1, 4, 2, 3])
              Expanded(
                child: Row(children: [
                  Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                          color: RC.stage(s), shape: BoxShape.circle)),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                        '${RC.stageName(s)} ${fmtDuration(switch (s) {
                          1 => night.deep,
                          2 => night.light,
                          4 => night.rem,
                          _ => night.awake,
                        })}',
                        style: Txt.small.copyWith(fontSize: 12),
                        overflow: TextOverflow.ellipsis),
                  ),
                ]),
              ),
          ]),
        ],
      ),
    );
  }
}
