import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tdlib/td_runtime.dart' as td;
import 'package:unbounddrive/core/telegram/http_bridge_backend.dart';
import 'package:unbounddrive/core/telegram/tdlib_native_backend.dart';
import 'package:unbounddrive/features/auth/data/telegram_auth_service.dart';
import 'package:unbounddrive/features/auth/domain/models/auth_state.dart';
import 'package:unbounddrive/features/auth/presentation/controllers/auth_controller.dart';
import 'package:unbounddrive/features/auth/presentation/screens/login_screen.dart';
import 'package:unbounddrive/features/auth/presentation/screens/otp_screen.dart';

const phone = '+100';

class FakeLogin extends HttpBridgeBackend {
  AuthState answer = const AuthState(status: AuthStatus.codeSent, phoneNumber: phone, phoneCodeHash: 'x');
  final entered = <String>[];

  @override
  Future<AuthState?> restoreSession() async => null;

  @override
  Future<AuthState> sendVerificationCode({
    required String phoneNumber,
    required String apiId,
    required String apiHash,
  }) async =>
      answer;

  @override
  Future<AuthState> verifyCode({
    required String phoneNumber,
    required String phoneCodeHash,
    required String code,
  }) async {
    entered.add(code);
    return const AuthState(
        status: AuthStatus.error, phoneNumber: phone, phoneCodeHash: 'x', errorMessage: 'Invalid verification code.');
  }
}

void main() {
  late FakeLogin telegram;

  setUp(() => telegram = FakeLogin());

  Future<void> askForCode(WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 1100);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [telegramAuthServiceProvider.overrideWithValue(TelegramAuthService(backend: telegram))],
      child: const MaterialApp(home: LoginScreen()),
    ));
    await tester.enterText(find.byType(TextField).first, '123456789');
    await tester.tap(find.text('Continue with Telegram'));
    await tester.pumpAndSettle();
    expect(find.byType(OtpScreen), findsOneWidget);
  }

  Finder field() => find.descendant(of: find.byType(OtpScreen), matching: find.byType(TextField));

  testWidgets('a code with six digits can be entered', (tester) async {
    await askForCode(tester);
    await tester.enterText(field(), '123456');
    await tester.pumpAndSettle();
    if (telegram.entered.isEmpty) {
      await tester.tap(find.text('Verify & Enter Vault'));
      await tester.pumpAndSettle();
    }
    expect(telegram.entered, ['123456']);
  });

  for (final length in [5, 6]) {
    testWidgets('a code with $length digits is sent as soon as it is complete', (tester) async {
      telegram.answer = AuthState(
          status: AuthStatus.codeSent,
          phoneNumber: phone,
          phoneCodeHash: 'x',
          loginCode: LoginCode(length: length, sentTo: 'by SMS'));
      await askForCode(tester);
      expect(find.textContaining('$length-digit code for $phone by SMS'), findsOneWidget);
      final code = '123456'.substring(0, length);
      await tester.enterText(field(), code.substring(0, length - 1));
      await tester.pumpAndSettle();
      expect(telegram.entered, isEmpty);
      await tester.enterText(field(), code);
      await tester.pumpAndSettle();
      expect(telegram.entered, [code]);

      // A wrong code can be corrected and is sent again
      expect(find.text('Invalid verification code.'), findsWidgets);
      await tester.enterText(field(), code.substring(1));
      await tester.enterText(field(), '9${code.substring(1)}');
      await tester.pumpAndSettle();
      expect(telegram.entered, [code, '9${code.substring(1)}']);
    });
  }

  test('the length and destination come from Telegram', () {
    LoginCode? sent(Map<String, dynamic> type) => loginCodeOf(td.AuthorizationStateWaitCode.fromJson({
          'code_info': {'phone_number': '100', 'type': type, 'timeout': 60},
        }));
    expect(sent({'@type': 'authenticationCodeTypeTelegramMessage', 'length': 5})!.length, 5);
    final sms = sent({'@type': 'authenticationCodeTypeSms', 'length': 6})!;
    expect((sms.length, sms.sentTo), (6, 'by SMS'));
    expect(sent({'@type': 'authenticationCodeTypeSmsWord', 'first_letter': 'a'})!.isText, isTrue);
    expect(sent({'@type': 'authenticationCodeTypeSomethingNew'})!.length, isNull);

    final email = loginCodeOf(td.AuthorizationStateWaitEmailCode.fromJson({
      'code_info': {'email_address_pattern': 'a***@b.c', 'length': 6},
    }))!;
    expect((email.length, email.sentTo), (6, 'by email to a***@b.c'));
    expect(loginCodeOf(const td.AuthorizationStateReady()), isNull);
  });

  testWidgets('without a known length nothing is sent before the button is pressed', (tester) async {
    await askForCode(tester);
    await tester.enterText(field(), '12345');
    await tester.pumpAndSettle();
    expect(telegram.entered, isEmpty);
  });

  testWidgets('asking for a new code does not open a second screen', (tester) async {
    await askForCode(tester);
    await tester.tap(find.text('Resend code'));
    await tester.pumpAndSettle();
    expect(find.byType(OtpScreen, skipOffstage: false), findsOneWidget);
    expect(find.text('New code sent!'), findsOneWidget);
  });

  testWidgets('a refused new code is not reported as sent, and the old one still works', (tester) async {
    await askForCode(tester);
    telegram.answer = const AuthState(status: AuthStatus.error, errorMessage: 'Wait 60 seconds.');
    await tester.tap(find.text('Resend code'));
    await tester.pumpAndSettle();
    expect(find.text('New code sent!'), findsNothing);
    expect(find.text('Wait 60 seconds.'), findsWidgets);
    await tester.enterText(field(), '654321');
    await tester.tap(find.text('Verify & Enter Vault'));
    await tester.pumpAndSettle();
    expect(telegram.entered.last, '654321');
  });
}
