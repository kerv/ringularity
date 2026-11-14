import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'measure_screen.dart';
import 'r13_theme.dart';
import 'settings_screen.dart';
import 'today_screen.dart';
import 'trends_screen.dart';

/// The R13 experience: Today, Trends, Measure, Settings.
class R13Shell extends StatefulWidget {
  const R13Shell({super.key});
  @override
  State<R13Shell> createState() => _R13ShellState();
}

class _R13ShellState extends State<R13Shell> {
  int index = 0;

  @override
  Widget build(BuildContext context) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light.copyWith(
            statusBarColor: Colors.transparent,
            systemNavigationBarColor: RC.bg),
        child: Theme(
          data: r13Theme(),
          child: Scaffold(
            backgroundColor: RC.bg,
            body: IndexedStack(index: index, children: const [
              TodayScreen(),
              TrendsScreen(),
              MeasureScreen(),
              R13SettingsScreen(),
            ]),
            bottomNavigationBar: DecoratedBox(
              decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: RC.line, width: 0.5))),
              child: NavigationBar(
                selectedIndex: index,
                onDestinationSelected: (i) => setState(() => index = i),
                labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
                destinations: const [
                  NavigationDestination(
                      icon: Icon(Icons.wb_twilight_rounded), label: 'Today'),
                  NavigationDestination(
                      icon: Icon(Icons.insights_rounded), label: 'Trends'),
                  NavigationDestination(
                      icon: Icon(Icons.favorite_border_rounded),
                      selectedIcon: Icon(Icons.favorite_rounded),
                      label: 'Measure'),
                  NavigationDestination(
                      icon: Icon(Icons.tune_rounded), label: 'Settings'),
                ],
              ),
            ),
          ),
        ),
      );
}
