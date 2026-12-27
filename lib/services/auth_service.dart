import 'package:flutter/foundation.dart';
import 'package:local_auth/local_auth.dart';

/// 指紋認証（生体認証）を扱うサービス。
/// Web プラットフォームでは生体認証が利用できないため、常に「利用不可」を返す。
class AuthService {
  AuthService._();

  static final AuthService instance = AuthService._();

  final LocalAuthentication _auth = LocalAuthentication();

  /// 端末で生体認証が使えるかどうか。
  Future<bool> isBiometricAvailable() async {
    if (kIsWeb) return false;
    try {
      final supported = await _auth.isDeviceSupported();
      final canCheck = await _auth.canCheckBiometrics;
      return supported && canCheck;
    } catch (_) {
      return false;
    }
  }

  /// 登録されている生体認証の種類（指紋・顔など）。
  Future<List<BiometricType>> availableBiometrics() async {
    if (kIsWeb) return const <BiometricType>[];
    try {
      return await _auth.getAvailableBiometrics();
    } catch (_) {
      return const <BiometricType>[];
    }
  }

  /// 認証を実行する。成功したら true。
  Future<bool> authenticate() async {
    if (kIsWeb) return false;
    try {
      return await _auth.authenticate(
        localizedReason: '作品を表示するために指紋認証を行ってください',
        options: const AuthenticationOptions(
          biometricOnly: false,
          stickyAuth: true,
          useErrorDialogs: true,
        ),
      );
    } catch (_) {
      return false;
    }
  }
}
