import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_theme.dart';
import 'screens/compare_screen.dart';
import 'screens/lock_screen.dart';
import 'services/auth_service.dart';
import 'services/settings_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setPreferredOrientations(const [
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);
  await SettingsService.instance.init();
  runApp(const OverlayCompareApp());
}

class OverlayCompareApp extends StatelessWidget {
  const OverlayCompareApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '重ね合わせ比較',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: const _EntryGate(),
    );
  }
}

/// 起動時に指紋認証が必要かどうかを判断して画面を振り分ける。
class _EntryGate extends StatefulWidget {
  const _EntryGate();

  @override
  State<_EntryGate> createState() => _EntryGateState();
}

class _EntryGateState extends State<_EntryGate> {
  bool _decided = false;
  Widget _child = const SizedBox.shrink();

  @override
  void initState() {
    super.initState();
    _decide();
  }

  Future<void> _decide() async {
    final lockEnabled = SettingsService.instance.biometricEnabled;
    final available = await AuthService.instance.isBiometricAvailable();

    if (!mounted) return;
    setState(() {
      _decided = true;
      // ロック設定がオフ、または生体認証が使えない端末（Web含む）では直接メインへ
      _child = (lockEnabled && available)
          ? const LockScreen()
          : const CompareScreen();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_decided) {
      return const Scaffold(
        backgroundColor: AppColors.washi,
        body: Center(
          child: CircularProgressIndicator(color: AppColors.crimson),
        ),
      );
    }
    return _child;
  }
}
