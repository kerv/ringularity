import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../services/ble/ble_service.dart';
import '../ring_scroll.dart';
import 'r13_theme.dart';

/// Toggle for Scroll mode: a ring tap swipes to the next video or page.
class ScrollModeCard extends StatefulWidget {
  const ScrollModeCard({super.key});

  @override
  State<ScrollModeCard> createState() => _ScrollModeCardState();
}

class _ScrollModeCardState extends State<ScrollModeCard>
    with WidgetsBindingObserver {
  bool? _allowed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Re-check after returning from Android's accessibility settings.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final ok = await RingScroll.isEnabled();
    if (mounted) setState(() => _allowed = ok);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.read<BleService>().r13;
    return ListenableBuilder(
        listenable: c,
        builder: (context, _) {
          final allowed = _allowed ?? false;
          return RCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  const Icon(Icons.swipe_up_rounded, color: RC.activity),
                  const SizedBox(width: 12),
                  const Expanded(child: Text('Scroll mode', style: Txt.h2)),
                  Switch(
                    value: c.scrollMode,
                    onChanged: allowed && c.attached ? c.setScrollMode : null,
                  ),
                ]),
                const SizedBox(height: 8),
                Text(
                  c.scrollMode
                      ? 'Tap your ring to swipe to the next video. '
                          '${c.scrollTaps} tap${c.scrollTaps == 1 ? '' : 's'} so far.'
                      : 'Tap your ring to swipe up: next Short, Reel, TikTok or page.',
                  style: Txt.small,
                ),
                if (_allowed == false) ...[
                  const SizedBox(height: 12),
                  const Text(
                      'Needs permission to perform swipes. In the list that opens, '
                      'tap "Ringularity ring scroll" and turn it on.',
                      style: Txt.small),
                  const SizedBox(height: 8),
                  FilledButton.tonal(
                      onPressed: RingScroll.openSettings,
                      child: const Text('Allow swipes')),
                ] else if (!c.attached) ...[
                  const SizedBox(height: 8),
                  const Text('Connect your ring to use it.', style: Txt.small),
                ],
              ],
            ),
          );
        });
  }
}
