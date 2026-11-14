import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/ble/ble_service.dart';
import '../r13_controller.dart';
import '../r13_protocol.dart';
import 'r13_theme.dart';

class _Kind {
  const _Kind(
      this.type, this.name, this.unit, this.color, this.icon, this.hint);
  final R13Measure type;
  final String name;
  final String unit;
  final Color color;
  final IconData icon;
  final String hint;
}

const _kinds = [
  _Kind(R13Measure.heartRate, 'Heart rate', 'bpm', RC.heart,
      Icons.favorite_rounded, 'Rest your hand and stay still.'),
  _Kind(R13Measure.spo2, 'Blood oxygen', '%', RC.oxygen,
      Icons.water_drop_rounded, 'Keep your hand relaxed at heart level.'),
  _Kind(R13Measure.hrv, 'HRV', 'ms', RC.hrv, Icons.graphic_eq_rounded,
      'Breathe slowly and stay still.'),
];

class MeasureScreen extends StatefulWidget {
  const MeasureScreen({super.key});
  @override
  State<MeasureScreen> createState() => _MeasureScreenState();
}

class _MeasureScreenState extends State<MeasureScreen>
    with SingleTickerProviderStateMixin {
  _Kind kind = _kinds.first;
  late final AnimationController pulse = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1100));
  Timer? _tick;

  @override
  void dispose() {
    pulse.dispose();
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ble = context.watch<BleService>();
    final c = ble.r13;
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        final active = c.measuring != null;
        if (active && !pulse.isAnimating) {
          pulse.repeat(reverse: true);
          _tick ??= Timer.periodic(const Duration(seconds: 1),
              (_) => mounted ? setState(() {}) : null);
        } else if (!active && pulse.isAnimating) {
          pulse.stop();
          pulse.animateTo(0, duration: const Duration(milliseconds: 400));
          _tick?.cancel();
          _tick = null;
        }
        final elapsed =
            active ? DateTime.now().difference(c.measureStart!).inSeconds : 0;
        final remaining =
            max(0, R13Controller.measureDuration.inSeconds - elapsed);
        final result = c.lastMeasure == kind.type ? c.measureValue : null;
        final connected = ble.isR13 && ble.isConnected;

        return GlowBackground(
          tint: kind.color,
          child: SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('MEASURE', style: Txt.eyebrow),
                  const SizedBox(height: 6),
                  const Text('Take a reading', style: Txt.title),
                  const SizedBox(height: 20),
                  Row(children: [
                    for (final k in _kinds)
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: _KindButton(
                            k: k,
                            selected: k == kind,
                            onTap:
                                active ? null : () => setState(() => kind = k),
                          ),
                        ),
                      ),
                  ]),
                  Expanded(
                    child: Center(
                      child: AnimatedBuilder(
                        animation: pulse,
                        builder: (_, __) => _Orb(
                          t: pulse.value,
                          color: kind.color,
                          active: active,
                          progress: active
                              ? elapsed /
                                  R13Controller.measureDuration.inSeconds
                              : 0,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(kind.icon, color: kind.color, size: 28),
                              const SizedBox(height: 8),
                              Text(
                                  result == null
                                      ? (active ? '···' : '–')
                                      : kind.type == R13Measure.spo2
                                          ? result.toStringAsFixed(1)
                                          : '${result.round()}',
                                  style: Txt.big(RC.text, 60)),
                              Text(kind.unit.isEmpty ? kind.name : kind.unit,
                                  style: Txt.small),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  Center(
                    child: Text(
                      !connected
                          ? 'Connect your ring to take a reading.'
                          : active
                              ? '${kind.hint}  ·  ${remaining}s'
                              : result != null
                                  ? 'Saved to your history.'
                                  : kind.hint,
                      textAlign: TextAlign.center,
                      style: Txt.small,
                    ),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: active ? RC.cardHi : kind.color,
                        foregroundColor: active ? RC.text : RC.bg,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18)),
                        textStyle: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600),
                      ),
                      onPressed: !connected
                          ? null
                          : () => active
                              ? c.stopMeasure()
                              : c.startMeasure(kind.type),
                      child: Text(active ? 'Stop' : 'Start'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _KindButton extends StatelessWidget {
  const _KindButton({required this.k, required this.selected, this.onTap});
  final _Kind k;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(vertical: 12),
          decoration: BoxDecoration(
            color: selected ? k.color.withValues(alpha: 0.15) : RC.card,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: selected ? k.color : RC.line),
          ),
          child: Column(children: [
            Icon(k.icon, size: 20, color: selected ? k.color : RC.muted),
            const SizedBox(height: 6),
            Text(k.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: selected ? RC.text : RC.muted)),
          ]),
        ),
      );
}

class _Orb extends StatelessWidget {
  const _Orb(
      {required this.t,
      required this.color,
      required this.active,
      required this.progress,
      required this.child});
  final double t;
  final Color color;
  final bool active;
  final double progress;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    const size = 250.0;
    return SizedBox.square(
      dimension: size + 40,
      child: Stack(alignment: Alignment.center, children: [
        for (var i = 0; i < 3; i++)
          Container(
            width: size * (0.78 + 0.1 * i + (active ? 0.06 * t : 0)),
            height: size * (0.78 + 0.1 * i + (active ? 0.06 * t : 0)),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withValues(
                  alpha: (active ? 0.06 + 0.05 * t : 0.04) / (i + 1)),
            ),
          ),
        SizedBox.square(
          dimension: size,
          child: CircularProgressIndicator(
            value: progress,
            strokeWidth: 3,
            strokeCap: StrokeCap.round,
            backgroundColor: color.withValues(alpha: 0.1),
            valueColor: AlwaysStoppedAnimation(color),
          ),
        ),
        Container(
          width: size * 0.74,
          height: size * 0.74,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(colors: [RC.cardHi, RC.card]),
            border: Border.all(color: RC.line),
          ),
          child: Center(child: child),
        ),
      ]),
    );
  }
}
