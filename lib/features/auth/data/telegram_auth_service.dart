import 'package:shared_preferences/shared_preferences.dart';
import '../../../../core/telegram/telegram_backend.dart';
import '../domain/models/auth_state.dart';

class TelegramAuthService {
  final TelegramVaultBackend _backend;

  static const String _keySessionActive = "ubd_session_active";
  static const String _keyPhone = "ubd_phone";

  TelegramAuthService({TelegramVaultBackend? backend})
      : _backend = backend ?? getTelegramBackend();

  bool get isNativeTdlib => _backend.isNativeTdlib;

  Stream<void> get sessionExpired => _backend.sessionExpired;

  /// Fast local check on app startup
  Future<bool> hasActiveSession() async {
    final prefs = await SharedPreferences.getInstance();
    final isActive = prefs.getBool(_keySessionActive) ?? false;
    final phone = prefs.getString(_keyPhone);
    return isActive && phone != null && phone.isNotEmpty;
  }

  /// Restores saved authentication state upon app launch (and starts Native TDLib if on Android)
  Future<AuthState?> restoreSession() {
    return _backend.restoreSession();
  }

  /// Sends a real Telegram verification code (via Native TDLib on Android, HTTP bridge on Web)
  Future<AuthState> sendVerificationCode({
    required String phoneNumber,
    required String apiId,
    required String apiHash,
  }) {
    return _backend.sendVerificationCode(
      phoneNumber: phoneNumber,
      apiId: apiId,
      apiHash: apiHash,
    );
  }

  /// Verifies the REAL OTP code received via Telegram
  Future<AuthState> verifyCode({
    required String phoneNumber,
    required String phoneCodeHash,
    required String code,
  }) {
    return _backend.verifyCode(
      phoneNumber: phoneNumber,
      phoneCodeHash: phoneCodeHash,
      code: code,
    );
  }

  /// Verifies 2FA Cloud Password if enabled
  Future<AuthState> verify2FA({
    required String phoneNumber,
    required String password,
  }) {
    return _backend.verify2FA(
      phoneNumber: phoneNumber,
      password: password,
    );
  }

  /// Logs out and purges local session and credentials
  Future<void> logout() {
    return _backend.logout();
  }
}
