import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_theme.dart';
import 'screens/compare_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations(const [
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
  runApp(const OverlayCompareApp());
}

class OverlayCompareApp extends StatelessWidget {
  const OverlayCompareApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '画像トレース',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: const CompareScreen(),
    );
  }
}
