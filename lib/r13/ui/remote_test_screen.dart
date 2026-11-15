import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../services/ble/ble_service.dart';
import '../r13_protocol.dart';
import 'r13_theme.dart';

/// Shows packets the ring sends on its own, to find tap/gesture events that
/// could drive phone actions (camera shutter, music keys, find phone).
class RemoteTestScreen extends StatefulWidget {
  const RemoteTestScreen({super.key});

  @override
  State<RemoteTestScreen> createState() => _RemoteTestScreenState();
}

class _RemoteTestScreenState extends State<RemoteTestScreen> {
  final List<(DateTime, List<int>)> _log = [];
  StreamSubscription<List<int>>? _sub;
  bool _camera = false;
  String _bond = '…';

  Future<void> _refreshBond() async {
    final b = await context.read<BleService>().ringBondState();
    if (mounted) setState(() => _bond = b);
  }


  static const _interesting = {
    0x19: 'camera',
    0x99: 'camera (error)',
    0x3c: 'music key',
    0x10: 'find phone',
  };

  late final _c = context.read<BleService>().r13;
  void _onController() => setState(() {});

  @override
  void initState() {
    super.initState();
    // Rebuild when the ring connects or disconnects.
    _c.addListener(_onController);
    _refreshBond();
    _sub = context.read<BleService>().r13.rawPackets.stream.listen((d) {
      // Skip the periodic battery/clock status.
      if (d.isNotEmpty && d[0] == 0x0f && d.length > 1 && d[1] == 0x06) return;
      setState(() => _log.insert(0, (DateTime.now(), d)));
    });
  }

  @override
  void dispose() {
    _c.removeListener(_onController);
    _sub?.cancel();
    if (_camera) context.read<BleService>().r13.cameraMode(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<BleService>().r13;
    return Theme(
      data: r13Theme(),
      child: Scaffold(
        backgroundColor: RC.bg,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          title: const Text('Ring remote test'),
          actions: [
            IconButton(
                onPressed: () => setState(_log.clear),
                icon: const Icon(Icons.delete_sweep_rounded)),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: [
            const Text(
                'Turn on camera mode, then tap, double-tap and swipe the ring. '
                'Anything the ring sends shows up below.',
                style: Txt.small),
            const SizedBox(height: 16),
            RCard(
              child: SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Camera remote mode', style: Txt.body),
                subtitle: Text(c.attached ? 'FC 19' : 'Ring not connected',
                    style: Txt.small),
                value: _camera,
                onChanged: c.attached
                    ? (v) {
                        setState(() => _camera = v);
                        c.cameraMode(v);
                      }
                    : null,
              ),
            ),
            const SizedBox(height: 12),
            RCard(
              child: Row(children: [
                const Expanded(child: Text('Light up ring', style: Txt.body)),
                TextButton(
                    onPressed: c.attached
                        ? () => c.send(R13Commands.findRing(true))
                        : null,
                    child: const Text('Start')),
                TextButton(
                    onPressed: c.attached
                        ? () => c.send(R13Commands.findRing(false))
                        : null,
                    child: const Text('Stop')),
              ]),
            ),
            const SectionTitle('Gesture control (HID)'),
            RCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Bluetooth pairing: $_bond', style: Txt.small),
                  const SizedBox(height: 8),
                  Row(children: [
                    FilledButton.tonal(
                        onPressed: c.attached
                            ? () async {
                                await context.read<BleService>().bondRing();
                                await _refreshBond();
                              }
                            : null,
                        child: const Text('Pair as remote')),
                    const SizedBox(width: 8),
                    TextButton(
                        onPressed: _refreshBond, child: const Text('Refresh')),
                  ]),
                  const SizedBox(height: 12),
                  Wrap(spacing: 8, runSpacing: 8, children: [
                    ChoiceChip(
                        label: const Text('Off'),
                        selected: c.gestureMode == null,
                        onSelected:
                            c.attached ? (_) => c.setGestureMode(null) : null),
                    for (final g in R13Gesture.values)
                      ChoiceChip(
                          label: Text(g.label),
                          selected: c.gestureMode == g,
                          onSelected:
                              c.attached ? (_) => c.setGestureMode(g) : null),
                  ]),
                ],
              ),
            ),
            const SectionTitle('Packets from ring'),
            if (_log.isEmpty)
              const RCard(child: Text('Nothing yet.', style: Txt.small)),
            for (final (t, d) in _log)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: RCard(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                          '${DateFormat.Hms().format(t)}'
                          '${_interesting[d.first] != null ? '  ·  ${_interesting[d.first]}' : ''}',
                          style: Txt.small.copyWith(
                              color: _interesting.containsKey(d.first)
                                  ? RC.readiness
                                  : RC.muted)),
                      const SizedBox(height: 4),
                      Text(
                          d
                              .map((b) =>
                                  b.toRadixString(16).padLeft(2, '0'))
                              .join(' '),
                          style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                              color: RC.text)),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
