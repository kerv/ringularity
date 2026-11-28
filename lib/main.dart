import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_application_1/sr116/sr116_service.dart';
import 'package:flutter_application_1/sr116/sr116_store.dart';
import 'package:flutter_application_1/sr116/sr116_shell.dart';
import 'package:flutter_application_1/sr116/sr116_theme.dart';

void main() {
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => SR116Store()..load()),
        ChangeNotifierProvider(
            create: (c) => SR116Service(c.read<SR116Store>())),
      ],
      child: const MyApp(),
    ),
  );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Ringularity',
      debugShowCheckedModeBanner: false,
      theme: sr116Theme(),
      home: const SR116Shell(),
    );
  }
}
