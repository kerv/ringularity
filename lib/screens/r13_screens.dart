import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../services/ble/ble_service.dart';

const _ink = Color(0xff192d36);
const _sea = Color(0xff176c68);
const _pale = Color(0xffeef5f1);

class R13Home extends StatelessWidget {
  const R13Home({super.key});
  @override
  Widget build(BuildContext context) {
    final ring = context.watch<BleService>();
    return Scaffold(
        backgroundColor: const Color(0xfff7f9f6),
        body: SafeArea(
            child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        const Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              Text('YOUR DAILY PULSE',
                                  style: TextStyle(
                                      color: _sea,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      letterSpacing: 2)),
                              SizedBox(height: 6),
                              Text('Ring overview',
                                  style: TextStyle(
                                      color: _ink,
                                      fontSize: 30,
                                      fontWeight: FontWeight.w800))
                            ])),
                        IconButton(
                            onPressed: ring.disconnect,
                            icon: const Icon(Icons.link_off),
                            tooltip: 'Disconnect ring')
                      ]),
                      const SizedBox(height: 20),
                      Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(24),
                          decoration: BoxDecoration(
                              gradient: const LinearGradient(
                                  colors: [
                                    Color(0xff174d50),
                                    Color(0xff25867b)
                                  ],
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight),
                              borderRadius: BorderRadius.circular(28)),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(children: [
                                  const Icon(Icons.circle,
                                      color: Color(0xffa8eac7), size: 10),
                                  const SizedBox(width: 8),
                                  const Text('R13 CONNECTED',
                                      style: TextStyle(
                                          color: Colors.white70,
                                          fontWeight: FontWeight.bold,
                                          letterSpacing: 1.3,
                                          fontSize: 11)),
                                  const Spacer(),
                                  Text('${ring.r13Battery ?? '—'}%',
                                      style: const TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.w700))
                                ]),
                                const SizedBox(height: 28),
                                const Text('Every step counts.',
                                    style: TextStyle(
                                        color: Colors.white70, fontSize: 14)),
                                const SizedBox(height: 4),
                                Row(
                                    crossAxisAlignment: CrossAxisAlignment.end,
                                    children: [
                                      Text('${ring.r13Steps ?? '—'}',
                                          style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 58,
                                              height: 1,
                                              fontWeight: FontWeight.w800)),
                                      const Padding(
                                          padding: EdgeInsets.only(
                                              left: 9, bottom: 7),
                                          child: Text('steps',
                                              style: TextStyle(
                                                  color: Colors.white70,
                                                  fontSize: 17)))
                                    ]),
                                const SizedBox(height: 20),
                                const Text(
                                    'Current count reported by your ring',
                                    style: TextStyle(
                                        color: Colors.white70, fontSize: 12))
                              ])),
                      const SizedBox(height: 24),
                      const Text('At a glance',
                          style: TextStyle(
                              color: _ink,
                              fontSize: 20,
                              fontWeight: FontWeight.w800)),
                      const SizedBox(height: 12),
                      Row(children: [
                        Expanded(
                            child: _Metric(
                                icon: Icons.favorite_rounded,
                                label: 'LAST HEART RATE',
                                value: ring.r13HeartRate == null
                                    ? '—'
                                    : '${ring.r13HeartRate}',
                                unit: 'bpm',
                                color: const Color(0xffc76965))),
                        const SizedBox(width: 12),
                        Expanded(
                            child: _Metric(
                                icon: Icons.battery_charging_full_rounded,
                                label: 'BATTERY',
                                value: ring.r13Battery == null
                                    ? '—'
                                    : '${ring.r13Battery}',
                                unit: '%',
                                color: _sea))
                      ]),
                      const SizedBox(height: 14),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(22),
                            border: Border.all(color: const Color(0xffe5eeea))),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Row(children: [
                                Icon(Icons.spa_outlined, color: _sea),
                                SizedBox(width: 10),
                                Text('Stress & recovery',
                                    style: TextStyle(
                                        color: _ink,
                                        fontSize: 16,
                                        fontWeight: FontWeight.w800))
                              ]),
                              const SizedBox(height: 10),
                              Text(
                                  ring.r13Hrv == null
                                      ? 'No usable HRV reading from the ring yet.'
                                      : 'Ring HRV-related value: ${ring.r13Hrv} (experimental)',
                                  style: const TextStyle(color: _ink)),
                              const SizedBox(height: 6),
                              const Text(
                                  'A stress score is not available. Heart-rate variability is affected by activity, sleep and other factors, and cannot identify emotional stress on its own.',
                                  style: TextStyle(
                                      color: Color(0xff687b7a),
                                      fontSize: 12,
                                      height: 1.4))
                            ]),
                      ),
                      const SizedBox(height: 22),
                      SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                              style: FilledButton.styleFrom(
                                  backgroundColor: _ink,
                                  padding:
                                      const EdgeInsets.symmetric(vertical: 17),
                                  shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(16))),
                              onPressed: ring.refreshR13,
                              icon: const Icon(Icons.sync),
                              label: const Text('Refresh ring readings'))),
                      const SizedBox(height: 12),
                      const Text(
                          'Heart rate is the last value stored on the ring. Refresh saves a snapshot on this phone.',
                          style: TextStyle(
                              color: Color(0xff687b7a),
                              height: 1.4,
                              fontSize: 12))
                    ]))));
  }
}

class _Metric extends StatelessWidget {
  final IconData icon;
  final String label, value, unit;
  final Color color;
  const _Metric(
      {required this.icon,
      required this.label,
      required this.value,
      required this.unit,
      required this.color});
  @override
  Widget build(BuildContext context) => Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: const Color(0xffe5eeea))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: color),
        const SizedBox(height: 15),
        Text(label,
            style: const TextStyle(
                fontSize: 10,
                letterSpacing: .8,
                color: Color(0xff7e8f8a),
                fontWeight: FontWeight.w800)),
        const SizedBox(height: 6),
        FittedBox(
            child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Text(value,
              style: const TextStyle(
                  fontSize: 29, fontWeight: FontWeight.w800, color: _ink)),
          const SizedBox(width: 4),
          Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child:
                  Text(unit, style: const TextStyle(color: Color(0xff7e8f8a))))
        ]))
      ]));
}

class R13Measure extends StatelessWidget {
  const R13Measure({super.key});
  @override
  Widget build(BuildContext context) {
    final ring = context.watch<BleService>();
    return Scaffold(
        backgroundColor: _pale,
        appBar:
            AppBar(title: const Text('Measurements'), backgroundColor: _pale),
        body: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Icon(Icons.favorite_rounded,
                      size: 68, color: Color(0xffc76965)),
                  const SizedBox(height: 20),
                  Text(
                      ring.r13HeartRate == null
                          ? 'No reading yet'
                          : '${ring.r13HeartRate} bpm',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                          fontSize: 36,
                          fontWeight: FontWeight.w800,
                          color: _ink)),
                  const SizedBox(height: 10),
                  const Text('Last reading stored on your ring',
                      textAlign: TextAlign.center),
                  const SizedBox(height: 28),
                  FilledButton.icon(
                      onPressed: ring.refreshR13,
                      icon: const Icon(Icons.sync),
                      label: const Text('Refresh readings')),
                  const SizedBox(height: 18),
                  const Text(
                      'Live measurements are being developed. Refresh reads the last stored value; it does not start a new measurement.',
                      textAlign: TextAlign.center)
                ])));
  }
}

class R13History extends StatelessWidget {
  const R13History({super.key});
  @override
  Widget build(BuildContext context) {
    final entries = context.watch<BleService>().r13Snapshots;
    return Scaffold(
        backgroundColor: const Color(0xfff7f9f6),
        appBar: AppBar(
            title: const Text('Your snapshots'),
            backgroundColor: const Color(0xfff7f9f6)),
        body: entries.isEmpty
            ? const Center(
                child: Padding(
                    padding: EdgeInsets.all(32),
                    child: Text(
                        'No snapshots yet. Refresh your ring readings to save one on this phone.',
                        textAlign: TextAlign.center)))
            : ListView.builder(
                padding: const EdgeInsets.all(20),
                itemCount: entries.length + 1,
                itemBuilder: (context, i) {
                  if (i == 0)
                    return const Padding(
                        padding: EdgeInsets.only(bottom: 16),
                        child: Text(
                            'Saved when you refresh. Heart rate is the ring’s last stored reading, which may be older than the snapshot.',
                            style: TextStyle(color: Color(0xff687b7a))));
                  final entry = entries[i - 1];
                  final t = DateTime.tryParse(entry['time'] as String? ?? '');
                  final date = t == null
                      ? 'Unknown time'
                      : '${t.year}-${t.month.toString().padLeft(2, '0')}-${t.day.toString().padLeft(2, '0')}  ${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
                  return Card(
                      child: ListTile(
                          leading: const CircleAvatar(
                              backgroundColor: _pale,
                              child: Icon(Icons.timeline, color: _sea)),
                          title: Text(date),
                          subtitle: Text(
                              'Heart rate: ${entry['heartRate'] ?? '—'} bpm   •   Steps: ${entry['steps'] ?? '—'}')));
                }));
  }
}

class R13Settings extends StatelessWidget {
  const R13Settings({super.key});
  @override
  Widget build(BuildContext context) => Scaffold(
      appBar: AppBar(title: const Text('Ring settings')),
      body: Padding(
          padding: const EdgeInsets.all(24),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Ring clock',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            const Text('Set the ring to this phone’s local date and time.'),
            const SizedBox(height: 16),
            FilledButton.icon(
                onPressed: () async {
                  try {
                    await context.read<BleService>().syncR13Clock();
                    if (context.mounted)
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text('Time sent. Check the ring display.')));
                  } catch (_) {
                    if (context.mounted)
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text(
                              'Could not send the time. Check the ring connection.')));
                  }
                },
                icon: const Icon(Icons.schedule),
                label: const Text('Sync ring clock')),
            const SizedBox(height: 24),
            const Text(
                'Historical sync is being developed. Snapshots are stored locally on this phone.')
          ])));
}
