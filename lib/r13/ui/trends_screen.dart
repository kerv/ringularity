import 'dart:math';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../services/ble/ble_service.dart';
import '../r13_insights.dart';
import '../r13_protocol.dart';
import '../r13_store.dart';
import 'r13_theme.dart';

enum _Range { day, week, month }

class _Metric {
  const _Metric(this.name, this.unit, this.color, this.icon,
      {this.raw, this.daily, this.bars = false, this.decimals = 0});
  final String name;
  final String unit;
  final Color color;
  final IconData icon;

  /// Raw time series (used for the Day view).
  final R13Metric? raw;

  /// Per-day value for Week / Month.
  final double? Function(R13Insights ins, R13Store s, DateTime day)? daily;
  final bool bars;
  final int decimals;
}

double? _dayAvg(R13Store s, R13Metric m, DateTime d) {
  final v = s.series(m, from: d, to: d.add(const Duration(days: 1)));
  if (v.isEmpty) return null;
  return v.map((e) => e.value).reduce((a, b) => a + b) / v.length;
}

final _metrics = <_Metric>[
  _Metric('Steps', 'steps', RC.activity, Icons.directions_walk_rounded,
      raw: R13Metric.steps, bars: true, daily: (ins, s, d) {
    final v = s.stepsOn(d);
    return v == 0 ? null : v.toDouble();
  }),
  _Metric('Readiness', '', RC.readiness, Icons.eco_rounded,
      bars: true,
      daily: (ins, s, d) => ins.readinessScore(d).value?.toDouble()),
  _Metric('Sleep', 'h', RC.sleep, Icons.nightlight_round,
      bars: true, decimals: 1, daily: (ins, s, d) {
    final n = ins.nightEnding(d);
    return n == null ? null : n.asleep.inMinutes / 60;
  }),
  _Metric('Heart rate', 'bpm', RC.heart, Icons.favorite_rounded,
      raw: R13Metric.heartRate,
      daily: (ins, s, d) => _dayAvg(s, R13Metric.heartRate, d)),
  _Metric('Resting HR', 'bpm', RC.heart, Icons.bedtime_rounded,
      daily: (ins, s, d) => ins.restingHr(d)),
  _Metric('HRV', 'ms', RC.hrv, Icons.graphic_eq_rounded,
      raw: R13Metric.hrv, daily: (ins, s, d) => ins.avgHrv(d)),
  _Metric('Blood oxygen', '%', RC.oxygen, Icons.water_drop_rounded,
      raw: R13Metric.spo2, decimals: 1, daily: (ins, s, d) => ins.avgSpo2(d)),
  _Metric('Stress', '', RC.stress, Icons.spa_rounded,
      raw: R13Metric.stress,
      daily: (ins, s, d) => _dayAvg(s, R13Metric.stress, d)),
  _Metric('Skin temp', '°C', RC.activity, Icons.thermostat_rounded,
      raw: R13Metric.temperature,
      decimals: 1,
      daily: (ins, s, d) => _dayAvg(s, R13Metric.temperature, d)),
];

class TrendsScreen extends StatefulWidget {
  const TrendsScreen({super.key});
  @override
  State<TrendsScreen> createState() => _TrendsScreenState();
}

class _TrendsScreenState extends State<TrendsScreen> {
  _Metric metric = _metrics.first;
  _Range range = _Range.week;

  @override
  Widget build(BuildContext context) {
    final store = context.watch<BleService>().r13Store;
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final ins = R13Insights(store);
        final available = _metrics
            .where((m) =>
                m.raw == null ||
                store.count(m.raw!) > 0 ||
                m.raw == R13Metric.steps)
            .toList();
        final r =
            metric.raw == null && range == _Range.day ? _Range.week : range;
        final points = _points(ins, store, r);
        final vals = points.map((e) => e.$2).whereType<double>().toList();

        return GlowBackground(
          tint: metric.color,
          child: SafeArea(
            bottom: false,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 32),
              children: [
                const Text('TRENDS', style: Txt.eyebrow),
                const SizedBox(height: 6),
                const Text('Your patterns', style: Txt.title),
                const SizedBox(height: 20),
                SizedBox(
                  height: 40,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      for (final m in available)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: _Chip(
                            label: m.name,
                            icon: m.icon,
                            color: m.color,
                            selected: m == metric,
                            onTap: () => setState(() => metric = m),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                _RangePicker(
                  value: r,
                  dayEnabled: metric.raw != null,
                  onChanged: (v) => setState(() => range = v),
                ),
                const SizedBox(height: 20),
                RCard(
                  padding: const EdgeInsets.fromLTRB(12, 20, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.baseline,
                          textBaseline: TextBaseline.alphabetic,
                          children: [
                            Text(
                                vals.isEmpty
                                    ? '–'
                                    : _fmt(metric.bars &&
                                            metric.raw == R13Metric.steps
                                        ? vals.reduce((a, b) => a + b) /
                                            (r == _Range.day ? 1 : vals.length)
                                        : vals.reduce((a, b) => a + b) /
                                            vals.length),
                                style: Txt.big(RC.text, 36)),
                            const SizedBox(width: 6),
                            Text(
                                '${metric.unit} ${r == _Range.day && metric.raw == R13Metric.steps ? 'today' : 'avg'}',
                                style: Txt.small),
                          ],
                        ),
                      ),
                      const SizedBox(height: 20),
                      SizedBox(
                        height: 200,
                        child: vals.isEmpty
                            ? const Center(
                                child: Text('No data for this period yet',
                                    style: Txt.small))
                            : (metric.bars || r != _Range.day) &&
                                    !(r == _Range.day &&
                                        metric.raw != R13Metric.steps)
                                ? _bar(points, r)
                                : _line(points),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                if (vals.isNotEmpty)
                  Row(children: [
                    _stat('Lowest', _fmt(vals.reduce(min))),
                    const SizedBox(width: 12),
                    _stat('Highest', _fmt(vals.reduce(max))),
                    const SizedBox(width: 12),
                    _stat(r == _Range.day ? 'Readings' : 'Days',
                        '${vals.length}'),
                  ]),
              ],
            ),
          ),
        );
      },
    );
  }

  String _fmt(double v) => metric.decimals == 0
      ? NumberFormat.decimalPattern().format(v.round())
      : v.toStringAsFixed(metric.decimals);

  /// (x label time, value) pairs for the chart.
  List<(DateTime, double?)> _points(R13Insights ins, R13Store s, _Range r) {
    final today = ins.today;
    if (r == _Range.day) {
      final from = today;
      final raw = s.series(metric.raw!,
          from: from, to: from.add(const Duration(days: 1)));
      if (metric.raw == R13Metric.steps) {
        return [
          for (var h = 0; h < 24; h++)
            (
              from.add(Duration(hours: h)),
              raw
                  .where((e) => e.key.hour == h)
                  .fold<double>(0, (a, e) => a + e.value)
            )
        ];
      }
      return [for (final e in raw) (e.key, e.value)];
    }
    final days = r == _Range.week ? 7 : 30;
    return [
      for (var i = days - 1; i >= 0; i--)
        () {
          final d = today.subtract(Duration(days: i));
          return (d, metric.daily!(ins, s, d));
        }()
    ];
  }

  Widget _bar(List<(DateTime, double?)> pts, _Range r) {
    final maxV = pts.map((e) => e.$2 ?? 0).fold<double>(0, max);
    return BarChart(BarChartData(
      maxY: maxV == 0 ? 1 : maxV * 1.15,
      borderData: FlBorderData(show: false),
      gridData: FlGridData(
          drawVerticalLine: false,
          getDrawingHorizontalLine: (_) =>
              const FlLine(color: RC.line, strokeWidth: 1)),
      titlesData: FlTitlesData(
        topTitles: const AxisTitles(),
        rightTitles: const AxisTitles(),
        leftTitles: AxisTitles(
            sideTitles: SideTitles(
                showTitles: true,
                reservedSize: 40,
                getTitlesWidget: (v, m) => v == m.max
                    ? const SizedBox()
                    : Text(_compact(v),
                        style: Txt.small.copyWith(fontSize: 11)))),
        bottomTitles: AxisTitles(
            sideTitles: SideTitles(
          showTitles: true,
          getTitlesWidget: (v, _) {
            final i = v.toInt();
            if (i < 0 || i >= pts.length) return const SizedBox();
            final t = pts[i].$1;
            final every = r == _Range.day
                ? 6
                : r == _Range.week
                    ? 1
                    : 7;
            if (i % every != 0) return const SizedBox();
            return Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                  r == _Range.day
                      ? '${t.hour}h'
                      : r == _Range.week
                          ? DateFormat('E').format(t)[0]
                          : DateFormat('d').format(t),
                  style: Txt.small.copyWith(fontSize: 11)),
            );
          },
        )),
      ),
      barTouchData: BarTouchData(
        touchTooltipData: BarTouchTooltipData(
          getTooltipColor: (_) => RC.cardHi,
          getTooltipItem: (g, _, rod, __) => BarTooltipItem(
              '${_fmt(rod.toY)} ${metric.unit}',
              const TextStyle(color: RC.text, fontSize: 12)),
        ),
      ),
      barGroups: [
        for (var i = 0; i < pts.length; i++)
          BarChartGroupData(x: i, barRods: [
            BarChartRodData(
              toY: pts[i].$2 ?? 0,
              width: r == _Range.month
                  ? 6
                  : r == _Range.day
                      ? 7
                      : 18,
              borderRadius: BorderRadius.circular(4),
              gradient: LinearGradient(
                  begin: Alignment.bottomCenter,
                  end: Alignment.topCenter,
                  colors: [metric.color.withValues(alpha: 0.5), metric.color]),
            )
          ])
      ],
    ));
  }

  Widget _line(List<(DateTime, double?)> pts) {
    final p = pts.where((e) => e.$2 != null).toList();
    final t0 = DateTime(p.first.$1.year, p.first.$1.month, p.first.$1.day)
        .millisecondsSinceEpoch;
    final vals = p.map((e) => e.$2!).toList();
    final lo = vals.reduce(min), hi = vals.reduce(max);
    final pad = max(2.0, (hi - lo) * 0.2);
    return LineChart(LineChartData(
      minX: 0,
      maxX: 24,
      minY: (lo - pad).floorToDouble(),
      maxY: (hi + pad).ceilToDouble(),
      borderData: FlBorderData(show: false),
      gridData: FlGridData(
          drawVerticalLine: false,
          getDrawingHorizontalLine: (_) =>
              const FlLine(color: RC.line, strokeWidth: 1)),
      titlesData: FlTitlesData(
        topTitles: const AxisTitles(),
        rightTitles: const AxisTitles(),
        leftTitles: AxisTitles(
            sideTitles: SideTitles(
                showTitles: true,
                reservedSize: 36,
                getTitlesWidget: (v, m) => v == m.max || v == m.min
                    ? const SizedBox()
                    : Text(_compact(v),
                        style: Txt.small.copyWith(fontSize: 11)))),
        bottomTitles: AxisTitles(
            sideTitles: SideTitles(
                showTitles: true,
                interval: 6,
                getTitlesWidget: (v, _) => Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text('${v.toInt()}h',
                          style: Txt.small.copyWith(fontSize: 11)),
                    ))),
      ),
      lineTouchData: LineTouchData(
        touchTooltipData: LineTouchTooltipData(
          getTooltipColor: (_) => RC.cardHi,
          getTooltipItems: (spots) => [
            for (final s in spots)
              LineTooltipItem('${_fmt(s.y)} ${metric.unit}',
                  const TextStyle(color: RC.text, fontSize: 12))
          ],
        ),
      ),
      lineBarsData: [
        LineChartBarData(
          spots: [
            for (final e in p)
              FlSpot((e.$1.millisecondsSinceEpoch - t0) / 3600000, e.$2!)
          ],
          isCurved: true,
          preventCurveOverShooting: true,
          color: metric.color,
          barWidth: 2.5,
          dotData: FlDotData(show: p.length < 12),
          belowBarData: BarAreaData(
              show: true,
              gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    metric.color.withValues(alpha: 0.25),
                    Colors.transparent
                  ])),
        ),
      ],
    ));
  }

  String _compact(double v) => v >= 1000
      ? '${(v / 1000).toStringAsFixed(v >= 10000 ? 0 : 1)}k'
      : '${v.round()}';

  Widget _stat(String label, String value) => Expanded(
        child: RCard(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: Txt.small.copyWith(fontSize: 12)),
              const SizedBox(height: 4),
              Text(value, style: Txt.big(RC.text, 20)),
            ],
          ),
        ),
      );
}

class _Chip extends StatelessWidget {
  const _Chip(
      {required this.label,
      required this.icon,
      required this.color,
      required this.selected,
      required this.onTap});
  final String label;
  final IconData icon;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: selected ? color.withValues(alpha: 0.16) : RC.card,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: selected ? color : RC.line),
          ),
          child: Row(children: [
            Icon(icon, size: 16, color: selected ? color : RC.muted),
            const SizedBox(width: 6),
            Text(label,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: selected ? RC.text : RC.muted)),
          ]),
        ),
      );
}

class _RangePicker extends StatelessWidget {
  const _RangePicker(
      {required this.value, required this.onChanged, required this.dayEnabled});
  final _Range value;
  final ValueChanged<_Range> onChanged;
  final bool dayEnabled;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
            color: RC.card, borderRadius: BorderRadius.circular(14)),
        child: Row(children: [
          for (final r in _Range.values)
            Expanded(
              child: GestureDetector(
                onTap:
                    r == _Range.day && !dayEnabled ? null : () => onChanged(r),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  decoration: BoxDecoration(
                    color: r == value ? RC.cardHi : Colors.transparent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    switch (r) {
                      _Range.day => 'Day',
                      _Range.week => 'Week',
                      _Range.month => 'Month',
                    },
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: r == _Range.day && !dayEnabled
                            ? RC.faint.withValues(alpha: 0.5)
                            : r == value
                                ? RC.text
                                : RC.muted),
                  ),
                ),
              ),
            ),
        ]),
      );
}
