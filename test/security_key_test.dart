import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/security/hardware_security_manager.dart';
import 'package:unbounddrive/core/security/security_key.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/security_key_prompt.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/vault_passphrase_dialog.dart';

const phone = '+100';

/// Answers like a YubiKey: HMAC-SHA1 with a secret that stays inside.
void plugIn(List<int>? secret) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('app.unbounddrive/security_key'),
    (call) async {
      if (call.method != 'respond') return null;
      if (secret == null) throw PlatformException(code: 'CANCELLED');
      if (secret.isEmpty) throw PlatformException(code: 'KEY_FAILED', message: 'slot empty');
      final challenge = (call.arguments as Map)['challenge'] as Uint8List;
      return Uint8List.fromList(Hmac(sha1, secret).convert(challenge).bytes);
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await HardwareSecurityManager.storeVaultPassphrase(phone, 'open sesame');
    plugIn([1, 2, 3]);
  });

  test('locking removes the readable passphrase and only the same key brings it back', () async {
    expect(await HardwareSecurityManager.lockWithSecurityKey(phone, 'open sesame'), isTrue);
    expect(await HardwareSecurityManager.getVaultPassphrase(phone), isNull);
    final stored = await const FlutterSecureStorage().readAll();
    expect(stored.values.join(), isNot(contains('sesame')));
    expect(await HardwareSecurityManager.unlockWithSecurityKey(phone), 'open sesame');

    plugIn([9, 9, 9]);
    await expectLater(HardwareSecurityManager.unlockWithSecurityKey(phone), throwsA(isA<SecurityKeyException>()));
    plugIn([]);
    await expectLater(HardwareSecurityManager.unlockWithSecurityKey(phone), throwsA(isA<SecurityKeyException>()));
    plugIn(null);
    expect(await HardwareSecurityManager.unlockWithSecurityKey(phone), isNull);
  });

  test('typing the passphrase does not quietly undo the lock', () async {
    await HardwareSecurityManager.lockWithSecurityKey(phone, 'open sesame');
    await HardwareSecurityManager.storeVaultPassphrase(phone, 'open sesame');
    expect(await HardwareSecurityManager.getVaultPassphrase(phone), isNull);
    await HardwareSecurityManager.removeSecurityKeyLock(phone, 'open sesame');
    expect(await HardwareSecurityManager.getVaultPassphrase(phone), 'open sesame');
    expect(await HardwareSecurityManager.isLockedWithSecurityKey(phone), isFalse);
  });

  test('cancelling while turning it on keeps everything as it was', () async {
    plugIn(null);
    expect(await HardwareSecurityManager.lockWithSecurityKey(phone, 'open sesame'), isFalse);
    expect(await HardwareSecurityManager.getVaultPassphrase(phone), 'open sesame');
    expect(await HardwareSecurityManager.isLockedWithSecurityKey(phone), isFalse);
  });

  testWidgets('settings switch and unlock dialog', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    String? result;
    late BuildContext context;
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Builder(builder: (c) {
            context = c;
            return const SecurityKeyTile(phone: phone);
          }),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byType(Switch)).value, isTrue);
    expect(find.byType(SecurityKeyPrompt), findsNothing);

    VaultPassphraseDialog.prompt(context, phone: phone).then((r) => result = r);
    await tester.pumpAndSettle();
    plugIn([4]);
    await tester.tap(find.text('Use security key'));
    await tester.pumpAndSettle();
    expect(find.textContaining('different security key'), findsOneWidget);
    plugIn([1, 2, 3]);
    await tester.tap(find.text('Use security key'));
    await tester.pumpAndSettle();
    expect(result, 'open sesame');

    // Without a lock there is nothing the key could open
    await HardwareSecurityManager.removeSecurityKeyLock(phone, 'open sesame');
    VaultPassphraseDialog.prompt(context, phone: phone);
    await tester.pumpAndSettle();
    expect(find.text('Use security key'), findsNothing);
    debugDefaultTargetPlatformOverride = null;
  });
}
