import 'dart:math';
import 'package:flutter/material.dart';

import 'sr116_store.dart';

class RC {
  static const bg = Color(0xFF07080B); // deep near-black (OLED)
  static const bgTop = Color(0xFF0E1116);
  static const card = Color(0xFF13161D); // lifted card base
  static const cardHi = Color(0xFF1B1F28); // card top highlight / inputs
  static const line = Color(0xFF232834);
  static const text = Color(0xFFF2F4F8);
  static const muted = Color(0xFF8A92A4);
  static const faint = Color(0xFF565E6E);

  static const readiness = Color(0xFF8FD8C4);
  static const sleep = Color(0xFFA3AEFF);
  static const activity = Color(0xFFF6BE7B);
  static const heart = Color(0xFFFF8F87);
  static const oxygen = Color(0xFF80D4FF);
  static const hrv = Color(0xFFC9AEFF);
  static const stress = Color(0xFFFFD27F);

  static const deep = Color(0xFF5B5FE0);
  static const light = Color(0xFF9AA6FF);
  static const rem = Color(0xFF6FC8FF);
  static const awake = Color(0xFFF2C38B);

  static Color stage(int s) => switch (s) {
        1 => deep,
        2 => light,
        4 => rem,
        _ => awake,
      };
  static String stageName(int s) => switch (s) {
        1 => 'Deep',
        2 => 'Light',
        4 => 'REM',
        _ => 'Awake',
      };
}

ThemeData sr116Theme() {
  final base = ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    colorScheme: ColorScheme.fromSeed(
      seedColor: RC.hrv,
      brightness: Brightness.dark,
      surface: RC.bg,
    ),
    scaffoldBackgroundColor: RC.bg,
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(bodyColor: RC.text, displayColor: RC.text),
    dividerColor: RC.line,
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: RC.bg,
      indicatorColor: RC.hrv.withValues(alpha: 0.16),
      surfaceTintColor: Colors.transparent,
      height: 68,
      labelTextStyle: WidgetStateProperty.resolveWith((s) => TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: s.contains(WidgetState.selected) ? RC.text : RC.faint)),
      iconTheme: WidgetStateProperty.resolveWith((s) => IconThemeData(
          color: s.contains(WidgetState.selected) ? RC.hrv : RC.faint)),
    ),
    snackBarTheme: const SnackBarThemeData(
        backgroundColor: RC.cardHi,
        contentTextStyle: TextStyle(color: RC.text),
        behavior: SnackBarBehavior.floating),
    bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: RC.bgTop, surfaceTintColor: Colors.transparent),
  );
}

class Txt {
  static const eyebrow = TextStyle(
      fontSize: 12,
      letterSpacing: 1.6,
      fontWeight: FontWeight.w600,
      color: RC.muted);
  static const title = TextStyle(
      fontSize: 28,
      fontWeight: FontWeight.w300,
      letterSpacing: -0.5,
      color: RC.text);
  static const h2 =
      TextStyle(fontSize: 18, fontWeight: FontWeight.w500, color: RC.text);
  static const body = TextStyle(fontSize: 15, height: 1.45, color: RC.text);
  static const small = TextStyle(fontSize: 13, color: RC.muted);
  static TextStyle big(Color c, [double size = 34]) => TextStyle(
      fontSize: size,
      fontWeight: FontWeight.w300,
      letterSpacing: -1,
      color: c,
      fontFeatures: const [FontFeature.tabularFigures()]);
}

class GlowBackground extends StatelessWidget {
  const GlowBackground({super.key, required this.child, this.tint = RC.hrv});
  final Widget child;
  final Color tint;
  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: const Alignment(0, -1.35),
            radius: 1.05,
            colors: [tint.withValues(alpha: 0.055), RC.bg],
            stops: const [0.0, 0.6],
          ),
        ),
        child: child,
      );
}

class RCard extends StatelessWidget {
  const RCard(
      {super.key,
      required this.child,
      this.onTap,
      this.padding = const EdgeInsets.all(20)});
  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsets padding;
  @override
  Widget build(BuildContext context) => Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [RC.cardHi, RC.card],
              ),
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: RC.line.withValues(alpha: 0.7)),
            ),
            padding: padding,
            child: child,
          ),
        ),
      );
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key, this.trailing});
  final String text;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 28, 4, 12),
        child: Row(children: [
          Expanded(child: Text(text.toUpperCase(), style: Txt.eyebrow)),
          if (trailing != null) trailing!,
        ]),
      );
}

class ScoreRing extends StatelessWidget {
  const ScoreRing(
      {super.key,
      required this.value,
      required this.color,
      this.size = 96,
      this.stroke = 7,
      this.label,
      this.center});
  final int? value;
  final Color color;
  final double size;
  final double stroke;
  final String? label;
  final Widget? center;
  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: (value ?? 0) / 100),
            duration: const Duration(milliseconds: 1100),
            curve: Curves.easeOutCubic,
            builder: (_, t, __) => CustomPaint(
              size: Size.square(size),
              painter: _RingPainter(t, color, stroke),
              child: SizedBox.square(
                dimension: size,
                child: Center(
                  child: center ??
                      Text(value?.toString() ?? '–',
                          style: Txt.big(RC.text, size * 0.32)),
                ),
              ),
            ),
          ),
          if (label != null) ...[
            const SizedBox(height: 10),
            Text(label!.toUpperCase(),
                style: Txt.eyebrow.copyWith(fontSize: 11, color: color)),
          ],
        ],
      );
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.t, this.color, this.stroke);
  final double t;
  final Color color;
  final double stroke;
  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTWH(
        stroke / 2, stroke / 2, size.width - stroke, size.height - stroke);
    canvas.drawArc(
        r,
        0,
        2 * pi,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..color = color.withValues(alpha: 0.13));
    if (t <= 0) return;
    canvas.drawArc(
        r,
        -pi / 2,
        2 * pi * t,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = stroke
          ..shader = SweepGradient(
            startAngle: -pi / 2,
            endAngle: 3 * pi / 2,
            colors: [color.withValues(alpha: 0.55), color],
            transform: const GradientRotation(-pi / 2),
          ).createShader(r));
  }

  @override
  bool shouldRepaint(_RingPainter o) => o.t != t || o.color != color;
}

/// Minimal line for small trend previews.
class Sparkline extends StatelessWidget {
  const Sparkline(this.values,
      {super.key, required this.color, this.height = 32});
  final List<double> values;
  final Color color;
  final double height;
  @override
  Widget build(BuildContext context) => SizedBox(
        height: height,
        width: double.infinity,
        child: CustomPaint(painter: _SparkPainter(values, color)),
      );
}

class _SparkPainter extends CustomPainter {
  _SparkPainter(this.v, this.color);
  final List<double> v;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    if (v.length < 2) return;
    final lo = v.reduce(min), hi = v.reduce(max);
    final span = (hi - lo).abs() < 1e-6 ? 1 : hi - lo;
    final path = Path();
    for (var i = 0; i < v.length; i++) {
      final x = i / (v.length - 1) * size.width;
      final y = size.height - (v[i] - lo) / span * (size.height - 4) - 2;
      i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    final fill = Path.from(path)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
        fill,
        Paint()
          ..shader = LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [color.withValues(alpha: 0.25), Colors.transparent])
              .createShader(Offset.zero & size));
    canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = color);
  }

  @override
  bool shouldRepaint(_SparkPainter o) => o.v != v;
}

/// Sleep stages laid out over time, deep at the bottom.
class Hypnogram extends StatelessWidget {
  const Hypnogram(this.segments, {super.key, this.height = 120});
  final List<SleepSegment> segments;
  final double height;
  @override
  Widget build(BuildContext context) => SizedBox(
        height: height,
        width: double.infinity,
        child: CustomPaint(painter: _HypnoPainter(segments)),
      );
}

class _HypnoPainter extends CustomPainter {
  _HypnoPainter(this.s);
  final List<SleepSegment> s;
  static int _row(int stage) => switch (stage) {
        3 => 0,
        4 => 1,
        2 => 2,
        _ => 3,
      };
  @override
  void paint(Canvas canvas, Size size) {
    if (s.isEmpty) return;
    final t0 = s.first.start.millisecondsSinceEpoch;
    final span = s.last.end.millisecondsSinceEpoch - t0;
    if (span <= 0) return;
    final hasRem = s.any((x) => x.stage == 4);
    final rows = hasRem ? 4 : 3;
    int rowOf(int stage) => hasRem
        ? _row(stage)
        : switch (stage) { 3 => 0, 2 => 1, 4 => 1, _ => 2 };
    final rowH = size.height / rows;
    final grid = Paint()
      ..color = RC.line.withValues(alpha: 0.5)
      ..strokeWidth = 1;
    for (var r = 0; r <= rows; r++) {
      canvas.drawLine(Offset(0, r * rowH), Offset(size.width, r * rowH), grid);
    }
    for (final seg in s) {
      final x0 = (seg.start.millisecondsSinceEpoch - t0) / span * size.width;
      final x1 = (seg.end.millisecondsSinceEpoch - t0) / span * size.width;
      final row = rowOf(seg.stage);
      final rect = RRect.fromRectAndRadius(
          Rect.fromLTRB(
              x0, row * rowH + 3, max(x0 + 2, x1), (row + 1) * rowH - 3),
          const Radius.circular(4));
      canvas.drawRRect(rect, Paint()..color = RC.stage(seg.stage));
    }
  }

  @override
  bool shouldRepaint(_HypnoPainter o) => o.s != s;
}

String greeting(DateTime now) {
  final h = now.hour;
  if (h < 5) return 'Good night';
  if (h < 12) return 'Good morning';
  if (h < 18) return 'Good afternoon';
  return 'Good evening';
}

String hm(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

String ago(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  return '${d.inDays} d ago';
}

bool sameDay(DateTime a, DateTime b) => dayKey(a) == dayKey(b);
