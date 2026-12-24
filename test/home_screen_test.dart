import 'dart:async';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/transfers/upload_source.dart';
import 'package:unbounddrive/features/auth/data/telegram_auth_service.dart';
import 'package:unbounddrive/features/auth/domain/models/auth_state.dart';
import 'package:unbounddrive/features/auth/presentation/controllers/auth_controller.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/drive/presentation/controllers/drive_controller.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/require_passphrase.dart';
import 'package:unbounddrive/features/transfers/data/transfer_manager.dart';
import 'package:unbounddrive/main.dart';
import 'fake_vault.dart';

const phone = '+100';

class LoggedInVault extends FakeVault {
  @override
  Future<AuthState?> restoreSession() async =>
      const AuthState(status: AuthStatus.authenticated, phoneNumber: phone);
}

void main() {
  late LoggedInVault vault;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    vault = LoggedInVault();
  });

  /// Encryption runs in real isolates, which need real time.
  Future<void> settle(WidgetTester tester) async {
    for (int i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<ProviderContainer> openApp(WidgetTester tester) async {
    useTemporaryStorage();
    tester.view.physicalSize = const Size(500, 1100);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        telegramAuthServiceProvider.overrideWithValue(TelegramAuthService(backend: vault)),
        vaultStorageServiceProvider.overrideWith(
            (ref) => VaultStorageService(backend: vault, transferManager: ref.watch(transferManagerProvider.notifier))),
      ],
      child: const UnboundDriveApp(initialHasSession: true),
    ));
    await settle(tester);
    return ProviderScope.containerOf(tester.element(find.byType(Scaffold).first));
  }

  Future<void> addFile(WidgetTester tester, ProviderContainer container, String name, {String? folder}) =>
      tester.runAsync(() => container.read(driveControllerProvider.notifier).uploadSource(
          MemorySource(name: name, bytes: Uint8List(5)),
          masterKey: enc.Key(Uint8List(32)),
          folderId: folder,
          userPhone: phone));

  testWidgets('the passphrase is chosen once and checked from then on', (tester) async {
    final container = await openApp(tester);
    final drive = container.read(driveControllerProvider.notifier);
    late BuildContext context;
    late WidgetRef ref;
    showDialog<void>(
      context: tester.element(find.byType(Scaffold).first),
      builder: (_) => Consumer(builder: (c, r, _) {
        context = c;
        ref = r;
        return const SizedBox();
      }),
    );
    await tester.pump();

    Object? result = 'waiting';
    void ask() {
      result = 'waiting';
      requirePassphrase(context, ref).then((r) => result = r);
    }

    Future<void> enter(String button, List<String> answers) async {
      for (int i = 0; i < answers.length; i++) {
        await tester.enterText(find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)).at(i), answers[i]);
      }
      await tester.tap(find.text(button));
      await settle(tester);
    }

    ask();
    await settle(tester);
    expect(find.text('Create Vault Passphrase'), findsOneWidget);
    await enter('Save', ['short', 'short']);
    expect(find.textContaining('at least 10'), findsOneWidget);
    await enter('Save', ['five random words', 'five random word']);
    expect(find.textContaining('not the same'), findsOneWidget);
    await enter('Save', ['five random words', 'five random words']);
    expect(result, 'five random words');

    await tester.runAsync(() => drive.createFolder('Docs'));
    await settle(tester);
    await tester.runAsync(() => drive.forgetPassphrase(phone));

    ask();
    await settle(tester);
    expect(find.text('Unlock Your Vault'), findsOneWidget);
    await enter('Unlock', ['five randon words']);
    expect(find.textContaining('does not open your vault'), findsOneWidget);
    expect(result, 'waiting');
    vault.offline = true;
    await enter('Unlock', ['five random words']);
    expect(find.textContaining('could not be reached'), findsOneWidget);
    vault.offline = false;
    await enter('Unlock', ['five random words']);
    expect(result, 'five random words');
  });

  testWidgets('back leaves folders one by one, and searching finds files in them', (tester) async {
    final container = await openApp(tester);
    final drive = container.read(driveControllerProvider.notifier);
    await tester.runAsync(() async {
      await drive.createFolder('Outer');
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await drive.createFolder('Inner', parentFolderId: container.read(driveControllerProvider).first.id);
    });
    final inner = container.read(driveControllerProvider).firstWhere((i) => i.name == 'Inner');
    await addFile(tester, container, 'hidden treasure.pdf', folder: inner.id);
    await settle(tester);

    await tester.tap(find.text('Outer').first);
    await settle(tester);
    await tester.tap(find.text('Inner').first);
    await settle(tester);
    expect(find.text('hidden treasure.pdf'), findsOneWidget);

    Future<void> back() async {
      await tester.binding.handlePopRoute();
      await settle(tester);
    }

    await back();
    expect(find.text('Inner'), findsOneWidget);
    expect(find.text('hidden treasure.pdf'), findsNothing);
    await back();
    expect(find.text('Outer'), findsOneWidget);
    expect(find.text('Inner'), findsNothing);

    await tester.tap(find.text('Transfers'));
    await settle(tester);
    await back();
    expect(find.text('Outer'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'treasure');
    await settle(tester);
    expect(find.text('hidden treasure.pdf'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '');
    await tester.tap(find.text('Documents'));
    await settle(tester);
    expect(find.text('hidden treasure.pdf'), findsOneWidget);
  });

  testWidgets('a failed sync is reported and keeps the list', (tester) async {
    final container = await openApp(tester);
    await addFile(tester, container, 'a.zip');
    await settle(tester);
    vault.offline = true;
    await tester.tap(find.byTooltip('Sync Telegram Cloud'));
    await settle(tester);
    expect(find.textContaining('could not be reached'), findsOneWidget);
    expect(find.text('Up to date'), findsNothing);
    expect(find.text('a.zip'), findsOneWidget);
  });

  testWidgets('an upload covers nothing: the Transfers tab counts it and shows how it goes', (tester) async {
    final container = await openApp(tester);
    final release = Completer<void>();
    vault.whileSending = (_, __) => release.future;
    late Future<void> upload;
    await tester.runAsync(() async {
      upload = container.read(driveControllerProvider.notifier).uploadSource(
          MemorySource(name: 'holiday.zip', bytes: Uint8List(5)), masterKey: enc.Key(Uint8List(32)), userPhone: phone);
    });
    await settle(tester);
    expect(find.textContaining('holiday.zip'), findsNothing, reason: 'it is not on the file screen');
    expect(find.descendant(of: find.byType(NavigationBar), matching: find.text('1')), findsOneWidget);

    await tester.tap(find.text('Transfers'));
    await settle(tester);
    expect(find.text('holiday.zip'), findsOneWidget);
    expect(find.text('Uploading to Telegram'), findsOneWidget);

    release.complete();
    await tester.runAsync(() => upload);
    await settle(tester);
    expect(find.descendant(of: find.byType(NavigationBar), matching: find.text('1')), findsNothing);
    await tester.tap(find.text('Files'));
    await settle(tester);
    expect(find.text('holiday.zip'), findsOneWidget);
  });

  testWidgets('a failed upload says why in the Transfers tab', (tester) async {
    final container = await openApp(tester);
    vault.failAfter = 0;
    await tester.runAsync(() => container
        .read(driveControllerProvider.notifier)
        .uploadSource(MemorySource(name: 'a.zip', bytes: Uint8List(5)),
            masterKey: enc.Key(Uint8List(32)), userPhone: phone)
        .then((_) {}, onError: (_) {}));
    await tester.tap(find.text('Transfers'));
    await settle(tester);
    expect(find.text('offline'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);
  });
}
