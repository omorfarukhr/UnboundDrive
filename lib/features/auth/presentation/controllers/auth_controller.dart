import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/constants/telegram_constants.dart';
import '../../data/telegram_auth_service.dart';
import '../../domain/models/auth_state.dart';

final telegramAuthServiceProvider = Provider<TelegramAuthService>((ref) {
  return TelegramAuthService();
});

final authControllerProvider = StateNotifierProvider<AuthController, AuthState>((ref) {
  final service = ref.watch(telegramAuthServiceProvider);
  return AuthController(service);
});

class AuthController extends StateNotifier<AuthState> {
  final TelegramAuthService _authService;
  late final StreamSubscription<void> _expirySubscription;

  AuthController(this._authService) : super(const AuthState()) {
    _expirySubscription = _authService.sessionExpired.listen((_) => _onSessionExpired());
    checkActiveSession();
  }

  void _onSessionExpired() {
    // A late answer to an old request must not interrupt a login in progress
    if (!state.isAuthenticated && state.status != AuthStatus.initial) return;
    state = const AuthState(
      status: AuthStatus.loggedOut,
      errorMessage: "Your session has ended. Please log in again.",
    );
  }

  @override
  void dispose() {
    _expirySubscription.cancel();
    super.dispose();
  }

  Future<void> checkActiveSession() async {
    final restored = await _authService.restoreSession();
    if (restored != null) {
      state = restored;
    }
  }

  Future<void> sendCode({
    required String phoneNumber,
  }) async {
    state = state.copyWith(status: AuthStatus.codeSending, errorMessage: null);
    try {
      final result = await _authService.sendVerificationCode(
        phoneNumber: phoneNumber,
        apiId: TelegramConstants.apiId.toString(),
        apiHash: TelegramConstants.apiHash,
      );
      // If a new code is refused, the one sent before is still valid
      state = result.status == AuthStatus.error
          ? state.copyWith(status: AuthStatus.error, errorMessage: result.errorMessage)
          : result;
    } catch (e) {
      state = state.copyWith(
        status: AuthStatus.error,
        errorMessage: "Failed to send code: $e",
      );
    }
  }

  Future<void> verifyCode(String code) async {
    if (state.phoneNumber == null || state.phoneCodeHash == null) {
      state = state.copyWith(
        status: AuthStatus.error,
        errorMessage: "Session expired. Please re-enter your phone number.",
      );
      return;
    }

    state = state.copyWith(status: AuthStatus.verifyingCode, errorMessage: null);
    try {
      final result = await _authService.verifyCode(
        phoneNumber: state.phoneNumber!,
        phoneCodeHash: state.phoneCodeHash!,
        code: code,
      );
      state = result.copyWith(loginCode: state.loginCode, errorMessage: result.errorMessage);
    } catch (e) {
      state = state.copyWith(
        status: AuthStatus.error,
        errorMessage: "OTP verification failed: $e",
      );
    }
  }

  Future<void> verify2FA(String password) async {
    if (state.phoneNumber == null) return;

    state = state.copyWith(status: AuthStatus.verifying2FA, errorMessage: null);
    try {
      final result = await _authService.verify2FA(
        phoneNumber: state.phoneNumber!,
        password: password,
      );
      state = result;
    } catch (e) {
      state = state.copyWith(
        status: AuthStatus.error,
        errorMessage: "2FA verification failed: $e",
      );
    }
  }

  Future<void> logout() async {
    await _authService.logout();
    state = const AuthState(status: AuthStatus.loggedOut);
  }

  void resetError() {
    state = state.copyWith(errorMessage: null);
  }
}
