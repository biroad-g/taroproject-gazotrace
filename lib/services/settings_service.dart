import 'package:shared_preferences/shared_preferences.dart';

/// アプリ設定を端末内に保存するサービス（shared_preferences）。
class SettingsService {
  SettingsService._();

  static final SettingsService instance = SettingsService._();

  static const String _keyBiometric = 'biometric_lock_enabled';

  bool _biometricEnabled = true;

  /// 起動時の指紋認証ロックが有効か。
  bool get biometricEnabled => _biometricEnabled;

  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _biometricEnabled = prefs.getBool(_keyBiometric) ?? true;
    } catch (_) {
      _biometricEnabled = true;
    }
  }

  Future<void> setBiometricEnabled(bool value) async {
    _biometricEnabled = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_keyBiometric, value);
    } catch (_) {
      // 保存に失敗してもメモリ上の設定は反映済み
    }
  }
}
