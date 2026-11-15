import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import '../../services/ble/ble_service.dart';
import '../r13_firmware.dart';
import 'r13_theme.dart';

class FirmwareScreen extends StatefulWidget {
  const FirmwareScreen({super.key});

  @override
  State<FirmwareScreen> createState() => _FirmwareScreenState();
}

class _FirmwareScreenState extends State<FirmwareScreen> {
  @override
  Widget build(BuildContext context) {
    final ble = context.watch<BleService>();
    return ListenableBuilder(
      listenable: ble.firmware,
      builder: (context, _) => _body(context, ble),
    );
  }

  Widget _body(BuildContext context, BleService ble) {
    final c = ble.r13;
    final fw = ble.firmware;
    final connected = ble.usesR13 && c.attached;
    final current = c.firmwareVersion;
    final latest = fw.available;
    final busy = fw.state == FwState.downloading || fw.state == FwState.flashing;

    // The vendor tags releases "V1.4.0"; the ring reports "1.4.0".
    final upToDate = latest != null &&
        current != null &&
        latest.version.replaceAll(RegExp('[^0-9.]'), '') == current;

    return Theme(
      data: r13Theme(),
      child: Scaffold(
        backgroundColor: RC.bg,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          title: const Text('Firmware'),
          centerTitle: true,
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: [
            RCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Installed version', style: Txt.small),
                  const SizedBox(height: 4),
                  Text(current ?? (connected ? 'Reading…' : 'Ring not connected'),
                      style: Txt.big(RC.text, 26)),
                  if (c.firmwareId != null && c.firmwareId!.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text('Model ${c.firmwareId}', style: Txt.small),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            if (fw.message.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                child: Text(fw.message,
                    style: Txt.small.copyWith(
                        color: fw.state == FwState.failed
                            ? RC.heart
                            : RC.muted)),
              ),
            if (busy)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Column(children: [
                  LinearProgressIndicator(
                    value: fw.state == FwState.flashing ? fw.progress : null,
                    backgroundColor: RC.line,
                    color: RC.readiness,
                  ),
                  const SizedBox(height: 12),
                  const Text('Keep the app open and the ring close by.',
                      style: Txt.small),
                ]),
              )
            else if (fw.state == FwState.done)
              const RCard(
                child: Text(
                    'Update complete. The ring will restart and reconnect in a '
                    'moment.',
                    style: Txt.body),
              )
            else ...[
              FilledButton.tonal(
                onPressed: connected && c.firmwareId != null
                    ? () => fw.check(c.firmwareId!)
                    : null,
                child: Text(fw.state == FwState.checking
                    ? 'Checking…'
                    : 'Check for update'),
              ),
              if (latest != null) ...[
                const SizedBox(height: 16),
                if (upToDate)
                  const RCard(
                      child: Text('Your ring is on the latest firmware.',
                          style: Txt.body))
                else ...[
                  RCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Update available: ${latest.version}',
                            style: Txt.h2),
                        const SizedBox(height: 12),
                        const Text(
                            'This installs the official firmware from the ring '
                            'maker. Before you start:\n'
                            '•  Charge the ring and leave it on the charger.\n'
                            '•  Keep the phone next to it.\n'
                            '•  Don\'t close the app until it finishes.\n\n'
                            'If the update is interrupted, the ring stays in '
                            'update mode — just run it again. It does not brick '
                            'the ring.',
                            style: Txt.small),
                        const SizedBox(height: 16),
                        FilledButton(
                          style: FilledButton.styleFrom(
                              backgroundColor: RC.heart),
                          onPressed: connected
                              ? () => _confirmAndFlash(context, ble, latest)
                              : null,
                          child: Text('Install ${latest.version}'),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
              const SizedBox(height: 24),
              const Divider(),
              Text('Developer', style: Txt.small.copyWith(color: RC.faint)),
              const SizedBox(height: 8),
              const Text(
                  'Flashes r13_test.zip from the app files folder '
                  '(adb push to Android/data/<pkg>/files). For modified-firmware tests.',
                  style: Txt.small),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: connected ? () => _flashLocal(context, ble) : null,
                child: const Text('Flash local test build'),
              ),
              if (fw.state == FwState.failed) ...[
                const SizedBox(height: 12),
                TextButton(
                    onPressed: fw.reset, child: const Text('Dismiss')),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _confirmAndFlash(
      BuildContext context, BleService ble, FirmwareRelease rel) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: RC.card,
        title: Text('Install ${rel.version}?'),
        content: const Text(
            'The ring will be unavailable for a minute or two while it '
            'updates and restarts.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Install')),
        ],
      ),
    );
    if (ok != true) return;

    final mac = ble.currentDeviceId;
    if (mac == null) return;
    final fw = ble.firmware;
    // Hand the BLE link over to the DFU library.
    await ble.disconnect();
    await fw.flash(mac, rel);
    // Resume normal scanning / auto-reconnect whether it succeeded or not.
    await ble.startScan();
  }

  Future<void> _flashLocal(BuildContext context, BleService ble) async {
    final dir = await getExternalStorageDirectory();
    final path = '${dir?.path}/r13_test.zip';
    final exists = dir != null && File(path).existsSync();
    if (!context.mounted) return;
    if (!exists) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Not found: $path')));
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: RC.card,
        title: const Text('Flash local test build?'),
        content: const Text(
            'Flashes a hand-modified firmware image. Recoverable by reinstalling '
            'the official version afterwards. Keep the ring close and charged.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Flash')),
        ],
      ),
    );
    if (ok != true) return;
    final mac = ble.currentDeviceId;
    if (mac == null) return;
    await ble.disconnect();
    await ble.firmware.flashFile(mac, path, label: 'test');
    await ble.startScan();
  }
}
