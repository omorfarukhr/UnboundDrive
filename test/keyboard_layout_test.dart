import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/app/theme/app_theme.dart';
import 'package:unbounddrive/features/auth/data/telegram_auth_service.dart';
import 'package:unbounddrive/features/auth/presentation/controllers/auth_controller.dart';
import 'package:unbounddrive/features/auth/presentation/screens/otp_screen.dart';
import 'package:unbounddrive/features/auth/presentation/screens/two_factor_screen.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/vault_passphrase_dialog.dart';
import 'fake_vault.dart';

/// Text fields have to stay usable while the keyboard covers half of the phone.
void main() {
  Future<void> openWithKeyboard(WidgetTester tester, {bool isSetup = true}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.darkTheme,
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => VaultPassphraseDialog.prompt(context, isSetup: isSetup),
            child: const Text("open"),
          ),
        ),
      ),
    ));
    await tester.tap(find.text("open"));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 340);
    await tester.pumpAndSettle();
  }

  testWidgets('the passphrase fields and buttons do not overlap above the keyboard', (tester) async {
    await openWithKeyboard(tester);
    expect(tester.takeException(), isNull, reason: "nothing overflows");

    final fields = find.byType(TextField);
    final first = tester.getRect(fields.at(0));
    final second = tester.getRect(fields.at(1));
    expect(first.overlaps(second), isFalse);

    // Typing goes to the second field, which then has to be fully visible
    await tester.enterText(fields.at(0), "five random words");
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    await tester.enterText(fields.at(1), "five random words");
    await tester.pumpAndSettle();
    final save = tester.getRect(find.byType(ElevatedButton));
    final confirm = tester.getRect(fields.at(1));
    expect(confirm.overlaps(save), isFalse);
    expect(confirm.bottom, lessThanOrEqualTo(save.top));
    expect(save.bottom, lessThanOrEqualTo(800 - 340));
    expect(fields.at(1).hitTestable(), findsOneWidget);

    await tester.tap(find.byType(ElevatedButton));
    await tester.pumpAndSettle();
    expect(find.byType(VaultPassphraseDialog), findsNothing, reason: "the passphrase was accepted");
  });

  for (final (name, screen) in [
    ('login code', const OtpScreen(phoneNumber: '+100')),
    ('two-step password', const TwoFactorScreen(phoneNumber: '+100')),
  ]) {
    testWidgets('the $name screen fits above the keyboard of a small phone', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ProviderScope(
        overrides: [telegramAuthServiceProvider.overrideWithValue(TelegramAuthService(backend: FakeVault()))],
        child: MaterialApp(theme: AppTheme.darkTheme, home: screen),
      ));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull, reason: 'nothing overflows');
      await tester.ensureVisible(find.byType(ElevatedButton));
      await tester.pump(const Duration(seconds: 1));
      expect(tester.getRect(find.byType(ElevatedButton)).bottom, lessThanOrEqualTo(568 - 260));
    });
  }
}
