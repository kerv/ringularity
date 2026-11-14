import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../services/ble/ble_service.dart';
import '../r13_insights.dart';
import '../r13_protocol.dart';
import 'r13_theme.dart';

class SleepScreen extends StatefulWidget {
  const SleepScreen({super.key, required this.day});
  final DateTime day;

  @override
  State<SleepScreen> createState() => _SleepScreenState();
}

class _SleepScreenState extends State<SleepScreen> {
  late DateTime day = widget.day;

  @override
  Widget build(BuildContext context) {
    final store = context.watch<BleService>().r13Store;
    final ins = R13Insights(store);
    final night = ins.nightEnding(day);
    final score = ins.sleepScore(day);
    final isToday = sameDay(day, DateTime.now());

    return Theme(
      data: r13Theme(),
      child: Scaffold(
        backgroundColor: RC.bg,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          title: const Text('Sleep'),
          centerTitle: true,
        ),
        body: GlowBackground(
          tint: RC.sleep,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              Row(children: [
                IconButton(
                    onPressed: () => setState(
                        () => day = day.subtract(const Duration(days: 1))),
                    icon: const Icon(Icons.chevron_left)),
                Expanded(
                  child: Text(
                      isToday
                          ? 'Last night'
                          : DateFormat('EEE, MMM d').format(day),
                      textAlign: TextAlign.center,
                      style: Txt.h2),
                ),
                IconButton(
                    onPressed: isToday
                        ? null
                        : () => setState(
                            () => day = day.add(const Duration(days: 1))),
                    icon: const Icon(Icons.chevron_right)),
              ]),
              const SizedBox(height: 16),
              if (night == null)
                const RCard(
                    child: Text('No sleep recorded for this night.',
                        style: Txt.small))
              else ...[
                Center(
                  child: ScoreRing(
                    value: score.value,
                    color: RC.sleep,
                    size: 150,
                    stroke: 10,
                    center: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text('${score.value ?? '–'}',
                          style: Txt.big(RC.text, 48)),
                      Text(score.label, style: Txt.small),
                    ]),
                  ),
                ),
                const SizedBox(height: 24),
                Row(children: [
                  _stat('Asleep', fmtDuration(night.asleep)),
                  _stat('In bed', fmtDuration(night.inBed)),
                  _stat('Efficiency', '${(night.efficiency * 100).round()}%'),
                ]),
                const SectionTitle('Stages'),
                RCard(
                  child: Column(children: [
                    Row(children: [
                      SizedBox(
                        width: 44,
                        height: 140,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceAround,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final s in [3, 4, 2, 1])
                              Text(RC.stageName(s),
                                  style: Txt.small.copyWith(
                                      fontSize: 11, color: RC.stage(s))),
                          ],
                        ),
                      ),
                      Expanded(child: Hypnogram(night.segments, height: 140)),
                    ]),
                    const SizedBox(height: 8),
                    Row(children: [
                      const SizedBox(width: 44),
                      Text(hm(night.start), style: Txt.small),
                      const Spacer(),
                      Text(hm(night.end), style: Txt.small),
                    ]),
                    const SizedBox(height: 16),
                    for (final s in [1, 4, 2, 3]) _stageRow(s, night),
                  ]),
                ),
                const SectionTitle('Heart rate overnight'),
                _NightHr(night: night),
                const SectionTitle('Contributors'),
                RCard(
                  child: Column(children: [
                    for (final c in score.contributors)
                      ContributorBar(
                          label: c.label,
                          detail: c.detail,
                          score: c.score,
                          color: RC.sleep),
                  ]),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _stat(String label, String value) => Expanded(
        child: Column(children: [
          Text(value, style: Txt.big(RC.text, 22)),
          const SizedBox(height: 2),
          Text(label, style: Txt.small),
        ]),
      );

  Widget _stageRow(int s, Night n) {
    final d = switch (s) {
      1 => n.deep,
      2 => n.light,
      4 => n.rem,
      _ => n.awake,
    };
    final total = n.inBed.inMinutes == 0 ? 1 : n.inBed.inMinutes;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(children: [
        SizedBox(
            width: 60,
            child: Text(RC.stageName(s),
                style: Txt.small.copyWith(color: RC.text))),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: d.inMinutes / total,
              minHeight: 6,
              backgroundColor: RC.stage(s).withValues(alpha: 0.12),
              valueColor: AlwaysStoppedAnimation(RC.stage(s)),
            ),
          ),
        ),
        SizedBox(
            width: 70,
            child: Text(fmtDuration(d),
                textAlign: TextAlign.right, style: Txt.small)),
      ]),
    );
  }
}

class _NightHr extends StatelessWidget {
  const _NightHr({required this.night});
  final Night night;

  @override
  Widget build(BuildContext context) {
    final store = context.watch<BleService>().r13Store;
    final pts =
        store.series(R13Metric.heartRate, from: night.start, to: night.end);
    if (pts.length < 2) {
      return const RCard(
          child: Text('Not enough heart-rate readings during this night.',
              style: Txt.small));
    }
    final t0 = night.start.millisecondsSinceEpoch;
    final lo = pts.map((e) => e.value).reduce((a, b) => a < b ? a : b);
    return RCard(
      padding: const EdgeInsets.fromLTRB(12, 20, 20, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 8, bottom: 12),
            child: Text('Lowest ${lo.round()} bpm',
                style: Txt.small.copyWith(color: RC.heart)),
          ),
          SizedBox(
            height: 140,
            child: LineChart(LineChartData(
              gridData: FlGridData(
                  drawVerticalLine: false,
                  getDrawingHorizontalLine: (_) =>
                      const FlLine(color: RC.line, strokeWidth: 1)),
              borderData: FlBorderData(show: false),
              titlesData: FlTitlesData(
                topTitles: const AxisTitles(),
                rightTitles: const AxisTitles(),
                bottomTitles: const AxisTitles(),
                leftTitles: AxisTitles(
                    sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 32,
                        getTitlesWidget: (v, _) => Text('${v.round()}',
                            style: Txt.small.copyWith(fontSize: 11)))),
              ),
              lineTouchData: const LineTouchData(enabled: false),
              lineBarsData: [
                LineChartBarData(
                  spots: [
                    for (final p in pts)
                      FlSpot(
                          (p.key.millisecondsSinceEpoch - t0) / 60000, p.value)
                  ],
                  isCurved: true,
                  color: RC.heart,
                  barWidth: 2,
                  dotData: const FlDotData(show: false),
                  belowBarData: BarAreaData(
                      show: true,
                      gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            RC.heart.withValues(alpha: 0.25),
                            Colors.transparent
                          ])),
                ),
              ],
            )),
          ),
        ],
      ),
    );
  }
}
