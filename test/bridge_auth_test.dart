import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/constants/network_config.dart';
import 'package:unbounddrive/core/telegram/bridge_session.dart';
import 'package:unbounddrive/core/telegram/http_bridge_backend.dart';
import 'package:unbounddrive/core/telegram/vault_messages.dart';
import 'package:unbounddrive/core/transfers/resumable_transfer_manager.dart';
import 'package:unbounddrive/core/transfers/sealed_part.dart';
import 'package:unbounddrive/features/auth/data/telegram_auth_service.dart';
import 'package:unbounddrive/features/auth/domain/models/auth_state.dart';
import 'package:unbounddrive/features/auth/presentation/controllers/auth_controller.dart';
import 'package:unbounddrive/features/auth/presentation/screens/login_screen.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/drive/domain/models/drive_item.dart';
import 'package:unbounddrive/features/drive/presentation/controllers/drive_controller.dart';
import 'package:unbounddrive/features/drive/presentation/screens/home_drive_screen.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/relay_login_dialog.dart';
import 'package:unbounddrive/main.dart';

const phone = '+100';

/// Stands in for the bridge. Accepts code 12345, then password "pw" if [needsPassword].
class FakeBridge {
  bool needsPassword = false;
  Set<String> validTokens = {};
  final requests = <http.Request>[];

  Future<http.Response> handle(http.Request request) async {
    requests.add(request);
    http.Response json(Object body, [int status = 200]) => http.Response(jsonEncode(body), status);
    http.Response loggedIn() {
      validTokens.add('fresh-token');
      return json({
        'status': 'authenticated',
        'token': 'fresh-token',
        'user': {'id': 1, 'first_name': 'A', 'vault_channel_id': -1001},
      });
    }

    final path = request.url.path;
    if (path.startsWith('/api/auth/') && path != '/api/auth/logout') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      if (path.endsWith('send_code')) return json({'status': 'ok', 'phone_code_hash': 'attempt-1'});
      if (body['phone_code_hash'] != 'attempt-1') return json({'message': 'Login expired.'}, 400);
      if (path.endsWith('verify_2fa')) {
        return body['password'] == 'pw' ? loggedIn() : json({'message': 'Incorrect 2FA password.'}, 400);
      }
      if (body['code'] != '12345') return json({'message': 'Invalid verification code.'}, 400);
      return needsPassword ? json({'status': '2fa_required'}) : loggedIn();
    }
    final token = request.headers['Authorization']?.replaceFirst('Bearer ', '');
    if (!validTokens.contains(token)) return json({'message': 'Please log in.'}, 401);
    if (path.endsWith('/sync')) return json({'messages': []});
    if (path.endsWith('/get_manifest')) return json({}, 404);
    return json({'status': 'ok'});
  }

  Future<T> run<T>(Future<T> Function() body) => http.runWithClient(body, () => MockClient(handle));
}

class FakeAuthBackend extends HttpBridgeBackend {
  final expiry = StreamController<void>.broadcast();

  @override
  Stream<void> get sessionExpired => expiry.stream;

  @override
  Future<AuthState?> restoreSession() async =>
      const AuthState(status: AuthStatus.authenticated, phoneNumber: phone);

  @override
  Future<void> logout({String? phoneNumber}) async {}

  @override
  Future<AuthState> sendVerificationCode({
    required String phoneNumber,
    required String apiId,
    required String apiHash,
  }) async =>
      const AuthState(
          status: AuthStatus.codeSent, phoneNumber: phone, phoneCodeHash: 'x', loginCode: LoginCode(length: 5));

  @override
  Future<AuthState> verifyCode({
    required String phoneNumber,
    required String phoneCodeHash,
    required String code,
  }) async =>
      const AuthState(status: AuthStatus.authenticated, phoneNumber: phone);

  @override
  Future<VaultScan> scanVault({String? userPhone}) async => const VaultScan();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeBridge bridge;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'ubd_session_active': true, 'ubd_phone': phone});
    FlutterSecureStorage.setMockInitialValues({});
    await NetworkConfig.setCustomRelayOrigin('http://relay.example');
    bridge = FakeBridge();
  });

  group('Bridge login', () {
    test('code and password lead to a token that is sent with every request', () async {
      bridge.needsPassword = true;
      final backend = HttpBridgeBackend();
      await bridge.run(() async {
        final sent = await backend.sendVerificationCode(phoneNumber: phone, apiId: '1', apiHash: 'h');
        final wrong =
            await backend.verifyCode(phoneNumber: phone, phoneCodeHash: sent.phoneCodeHash!, code: '00000');
        expect((wrong.status, wrong.errorMessage), (AuthStatus.error, 'Invalid verification code.'));
        final code =
            await backend.verifyCode(phoneNumber: phone, phoneCodeHash: sent.phoneCodeHash!, code: '12345');
        expect(code.status, AuthStatus.waitingFor2FA);
        expect(await BridgeSession.exists(phone), isFalse);
        final done = await backend.verify2FA(phoneNumber: phone, password: 'pw');
        expect(done.status, AuthStatus.authenticated);

        bridge.requests.clear();
        await backend
            .uploadChunk(
              part: SealedPart.memory(Uint8List(1), sha256: ''),
              fileName: 'a',
              uploadId: 'u',
              chunkIndex: 0,
              totalChunks: 1,
              totalSize: 1,
              userPhone: phone,
            )
            .then((_) {}, onError: (_) {});
        await backend.downloadChunk(
            message: const VaultMessageRef(messageId: 1, chatId: 1, fileName: 'a'), userPhone: phone);
        await backend.scanVault(userPhone: phone);
        await backend.deleteMessages(
            messages: const [VaultMessageRef(messageId: 1, chatId: 1, fileName: 'a')], userPhone: phone);
        await backend.syncManifest(manifestEnvelope: Uint8List(1), userPhone: phone);
        await backend.fetchManifest(userPhone: phone);
        await backend.logout();
      });
      expect(bridge.requests.length, 7);
      for (final request in bridge.requests) {
        expect(request.headers['Authorization'], 'Bearer fresh-token', reason: request.url.path);
        expect(request.url.queryParameters.containsKey('phone'), isFalse);
      }
      expect(await BridgeSession.exists(phone), isFalse, reason: 'logout forgets the token');
    });

    test('a rejected token ends the session instead of showing an empty drive', () async {
      await BridgeSession.save(phone, 'revoked');
      final backend = HttpBridgeBackend();
      final expired = expectLater(backend.sessionExpired, emits(anything));
      await bridge
          .run(() => expectLater(backend.scanVault(userPhone: phone), throwsA(isA<BridgeLoginRequired>())));
      await expired;
      expect(await BridgeSession.exists(phone), isFalse);
      expect(await TelegramAuthService(backend: backend).hasActiveSession(), isFalse);
    });

    test('a session from before tokens existed asks for a login on start', () async {
      final backend = HttpBridgeBackend();
      final expired = expectLater(backend.sessionExpired, emits(anything));
      expect(await backend.restoreSession(), isNull);
      await expired;
    });

    test('another relay never receives the token of the first one', () async {
      await BridgeSession.save(phone, 'secret');
      await NetworkConfig.setCustomRelayOrigin('https://other.example');
      expect(await BridgeSession.exists(phone), isFalse);
      await bridge.run(() => expectLater(
          BridgeSession.send(phone, (h) => http.get(Uri.parse('https://other.example'), headers: h)),
          throwsA(isA<BridgeLoginRequired>())));
      expect(bridge.requests, isEmpty);
    });
  });

  group('Shares and deletes', () {
    ProviderContainer containerWith(List<DriveItem> items, {VaultStorageService? service}) {
      final container = ProviderContainer(overrides: [
        vaultStorageServiceProvider
            .overrideWithValue(service ?? VaultStorageService(backend: HttpBridgeBackend())),
      ]);
      addTearDown(container.dispose);
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      container.read(driveControllerProvider.notifier).state = items;
      return container;
    }

    final shared = DriveItem(
      id: 'a',
      name: 'a.pdf',
      size: 1,
      extension: 'pdf',
      uploadDate: DateTime(2026),
      privacy: FilePrivacy.publicWithLink,
      isLinkActive: true,
      directShareUrl: 'http://relay/s/abc#k=1',
      chunks: const [ChunkRecord(index: 0, telegramMessageId: 1, sha256Hash: 'x', byteLength: 1)],
    );

    test('a link that could not be revoked is not shown as private', () async {
      final container = containerWith([shared]);
      await bridge.run(() => expectLater(
          container
              .read(driveControllerProvider.notifier)
              .setPrivacy('a', FilePrivacy.privateOnly, masterPassword: 'p', userPhone: phone),
          throwsA(isA<BridgeLoginRequired>())));
      expect(container.read(driveControllerProvider).single.isPublic, isTrue);
    });

    test('a file stays listed when deleting it failed', () async {
      final container = containerWith([shared.copyWith(isLinkActive: false)]);
      await bridge.run(() => expectLater(
          container.read(driveControllerProvider.notifier).deleteItem('a', userPhone: phone),
          throwsException));
      expect(container.read(driveControllerProvider), hasLength(1));
    });
  });

  group('Screens', () {
    Future<FakeAuthBackend> openApp(WidgetTester tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final backend = FakeAuthBackend();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          telegramAuthServiceProvider.overrideWithValue(TelegramAuthService(backend: backend)),
          vaultStorageServiceProvider.overrideWithValue(VaultStorageService(backend: backend)),
        ],
        child: const UnboundDriveApp(initialHasSession: true),
      ));
      await tester.pumpAndSettle();
      expect(find.byType(HomeDriveScreen), findsOneWidget);
      return backend;
    }

    Future<void> logIn(WidgetTester tester) async {
      await tester.enterText(find.byType(TextField).first, '5550100');
      await tester.tap(find.byType(ElevatedButton).first);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '12345');
      await tester.pumpAndSettle();
      expect(find.byType(HomeDriveScreen), findsOneWidget);
      expect(find.byType(LoginScreen), findsNothing);
    }

    testWidgets('an ended session leads to the login screen and back', (tester) async {
      final backend = await openApp(tester);
      backend.expiry.add(null);
      await tester.pumpAndSettle();
      expect(find.byType(HomeDriveScreen), findsNothing);
      expect(find.text('Your session has ended. Please log in again.'), findsOneWidget);
      await logIn(tester);
    });

    testWidgets('logging in again after logging out reaches the drive', (tester) async {
      await openApp(tester);
      final container = ProviderScope.containerOf(tester.element(find.byType(HomeDriveScreen)));
      await container.read(authControllerProvider.notifier).logout();
      await tester.pumpAndSettle();
      expect(find.byType(LoginScreen), findsOneWidget);
      await logIn(tester);
    });

    testWidgets('a phone can log in to the share relay', (tester) async {
      bridge.needsPassword = true;
      bool? result;
      await bridge.run(() async {
        await tester.pumpWidget(MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await RelayLoginDialog.show(context, phone),
              child: const Text('open'),
            ),
          ),
        ));
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Send code'));
        await tester.pumpAndSettle();
        for (final (answer, expected) in [
          ('00000', 'Invalid verification code.'),
          ('12345', 'Enter your Telegram two-step verification password.'),
          ('nope', 'Incorrect 2FA password.'),
        ]) {
          await tester.enterText(find.byType(TextField), answer);
          await tester.tap(find.text('Log in'));
          await tester.pumpAndSettle();
          expect(find.text(expected), findsOneWidget);
        }
        await tester.enterText(find.byType(TextField), 'pw');
        await tester.tap(find.text('Log in'));
        await tester.pumpAndSettle();
      });
      expect(result, isTrue);
      expect(await BridgeSession.exists(phone), isTrue);
    });
  });
}
