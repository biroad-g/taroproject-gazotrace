import 'package:flutter/material.dart';

import '../app_theme.dart';
import '../services/auth_service.dart';
import 'compare_screen.dart';

/// 起動時の指紋認証ロック画面。
class LockScreen extends StatefulWidget {
  const LockScreen({super.key});

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> {
  bool _checking = true;
  bool _available = false;
  int _fingerprintCount = 0;
  String? _message;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final available = await AuthService.instance.isBiometricAvailable();
    List<String> names = const [];
    if (available) {
      final types = await AuthService.instance.availableBiometrics();
      names = types.map((t) {
        switch (t.name) {
          case 'fingerprint':
            return '指紋';
          case 'face':
            return '顔';
          case 'iris':
            return '虹彩';
          default:
            return '生体認証';
        }
      }).toList();
    }

    if (!mounted) return;
    setState(() {
      _checking = false;
      _available = available;
      _fingerprintCount = names.length;
      _message = available
          ? '指紋認証でロックを解除します'
          : 'この端末では指紋認証を利用できません。'
              '端末のロック解除（PIN/パターン）で続行できます。';
    });

    // 利用可能なら自動で認証ダイアログを呼び出す
    if (available) {
      await _unlock();
    }
  }

  Future<void> _unlock() async {
    if (_checking) return;
    setState(() {
      _message = '指紋を読み取っています…';
    });

    final ok = await AuthService.instance.authenticate();

    if (!mounted) return;
    if (ok) {
      _enterApp();
    } else {
      setState(() {
        _message = '認証できませんでした。もう一度お試しください。';
      });
    }
  }

  void _enterApp() {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => const CompareScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [AppColors.washi, AppColors.washiDark],
          ),
        ),
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: _checking
                  ? const CircularProgressIndicator(color: AppColors.crimson)
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _SealBadge(
                          available: _available,
                          fingerprintCount: _fingerprintCount,
                        ),
                        const SizedBox(height: 32),
                        const Text(
                          '重ね合わせ比較',
                          style: TextStyle(
                            fontSize: 26,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 3,
                            color: AppColors.ink,
                          ),
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          '古い絵と新しい絵を重ねて見比べます',
                          style: TextStyle(
                            fontSize: 13,
                            color: AppColors.inkSoft,
                            letterSpacing: 1.0,
                          ),
                        ),
                        const SizedBox(height: 36),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            onPressed: _unlock,
                            icon: Icon(
                              _available
                                  ? Icons.fingerprint
                                  : Icons.lock_open_rounded,
                            ),
                            label: Text(
                              _available ? '指紋認証で開く' : 'ロックを解除して開く',
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 1.2,
                              ),
                            ),
                            style: FilledButton.styleFrom(
                              backgroundColor: AppColors.crimson,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 18),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(18),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 18),
                        Text(
                          _message ?? '',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 12.5,
                            color: AppColors.inkSoft,
                            height: 1.6,
                          ),
                        ),
                        const SizedBox(height: 24),
                        TextButton(
                          onPressed: _enterApp,
                          child: const Text(
                            '指紋認証をスキップして続ける',
                            style: TextStyle(
                              color: AppColors.teal,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 朱の落款印風のバッジ。指紋認証が使えるかどうかを表示。
class _SealBadge extends StatelessWidget {
  const _SealBadge({required this.available, required this.fingerprintCount});

  final bool available;
  final int fingerprintCount;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 128,
      height: 128,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [AppColors.vermilion, AppColors.crimson],
        ),
        boxShadow: [
          BoxShadow(
            color: AppColors.crimson.withValues(alpha: 0.30),
            blurRadius: 26,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: 110,
            height: 110,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: AppColors.gold.withValues(alpha: 0.9),
                width: 1.6,
              ),
            ),
          ),
          Icon(
            available ? Icons.fingerprint : Icons.lock_outline_rounded,
            size: 62,
            color: Colors.white,
          ),
          if (available && fingerprintCount == 0)
            const Positioned(
              bottom: 20,
              child: Text(
                '生体認証',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 10,
                  letterSpacing: 1,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
