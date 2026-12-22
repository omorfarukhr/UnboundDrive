import 'dart:io';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/security/hardware_security_manager.dart';
import 'package:unbounddrive/core/security/isolate_crypto_worker.dart';
import 'package:unbounddrive/core/transfers/upload_journal.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/drive/domain/models/drive_item.dart';
import 'package:unbounddrive/features/drive/presentation/controllers/drive_controller.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/organize_dialogs.dart';
import 'package:unbounddrive/features/transfers/data/transfer_manager.dart';
import 'package:unbounddrive/features/transfers/domain/models/transfer_item.dart';
import 'fake_vault.dart';

const phone = '+100';
const passphrase = 'correct horse';
const partSize = 1000;

VaultStorageService serviceFor(FakeVault vault, [TransferManager? transfers]) => VaultStorageService(
    backend: vault, transferManager: transfers, singlePartLimit: 2 * partSize, partSize: partSize);

/// One installation of the app. Several can share a [FakeVault].
class Device {
  final ProviderContainer container;

  Device(FakeVault vault)
      : container = ProviderContainer(overrides: [
          vaultStorageServiceProvider.overrideWith(
            (ref) => serviceFor(vault, ref.watch(transferManagerProvider.notifier)),
          ),
        ]) {
    addTearDown(container.dispose);
  }

  DriveController get drive => container.read(driveControllerProvider.notifier);
  List<DriveItem> get items => container.read(driveControllerProvider);
  List<TransferItem> get transfers => container.read(transferManagerProvider);
  DriveItem named(String name) => items.singleWhere((i) => i.name == name);
}

Future<enc.Key> vaultKey() async => enc.Key(await IsolateCryptoWorker.deriveKeyArgon2id(
    passphrase: passphrase, salt: HardwareSecurityManager.getAccountSalt(phone)));

/// Needs 6 parts, the last one shorter.
Uint8List bigFile() => Uint8List.fromList(List.generate(5 * partSize + 100, (i) => i * 7 ~/ 5 & 0xFF));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeVault vault;
  late Directory storage;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await HardwareSecurityManager.storeVaultPassphrase(phone, passphrase);
    vault = FakeVault();
    storage = useTemporaryStorage();
  });

  Future<Device> deviceWithFiles(List<String> names) async {
    final service = serviceFor(vault);
    final key = await vaultKey();
    for (final name in names) {
      await service.uploadFile(
          fileName: name, fileBytes: Uint8List.fromList(name.codeUnits), sha256: 'x', masterKey: key);
    }
    final device = Device(vault);
    await device.drive.loadAccountFiles(phone);
    return device;
  }

  group('Rename and move', () {
    test('survive a sync, reach another device and keep the file readable', () async {
      final a = await deviceWithFiles(['IMG_1.jpg', 'IMG_2.jpg']);
      await a.drive.createFolder('Trip');
      await a.drive.renameItem(a.named('IMG_1.jpg').id, 'Beach.jpg');
      await a.drive.moveItem(a.named('Beach.jpg').id, a.named('Trip').id);
      await a.drive.reloadPersistedItems(phone);

      SharedPreferences.setMockInitialValues({}); // a device without a local copy
      final b = Device(vault);
      await b.drive.loadAccountFiles(phone);
      for (final device in [a, b]) {
        expect(device.items.map((i) => i.name), unorderedEquals(['Trip', 'Beach.jpg', 'IMG_2.jpg']));
        expect(device.named('Beach.jpg').parentFolderId, device.named('Trip').id);
      }
      final bytes = await b.drive.downloadItem(b.named('Beach.jpg'), masterPassword: passphrase, userPhone: phone);
      expect(String.fromCharCodes(bytes), 'IMG_1.jpg');

      await b.drive.moveItem(b.named('Beach.jpg').id, null);
      expect(b.named('Beach.jpg').parentFolderId, isNull);
      await b.drive.deleteItem(b.named('Beach.jpg').id, userPhone: phone);
      expect(vault.messages.values.map((m) => m.$1.fileName), ['IMG_2.jpg']);
    });

    test('made offline are not undone by the older cloud copy', () async {
      final a = await deviceWithFiles(['a.txt']);
      await a.drive.createFolder('Work');
      vault.manifestOffline = true;
      await a.drive.renameItem(a.named('a.txt').id, 'b.txt');
      await a.drive.moveItem(a.named('b.txt').id, a.named('Work').id);
      vault.manifestOffline = false;
      await a.drive.reloadPersistedItems(phone);
      expect(a.named('b.txt').parentFolderId, a.named('Work').id);
      await pumpEventQueue();

      SharedPreferences.setMockInitialValues({});
      final b = Device(vault);
      await b.drive.loadAccountFiles(phone);
      expect(b.named('b.txt').parentFolderId, b.named('Work').id, reason: 'the cloud copy catches up');
    });

    test('a folder cannot be moved into itself or below itself', () async {
      final a = await deviceWithFiles([]);
      await a.drive.createFolder('Outer');
      await Future<void>.delayed(const Duration(milliseconds: 2)); // folder IDs are timestamps
      await a.drive.createFolder('Inner', parentFolderId: a.named('Outer').id);
      final outer = a.named('Outer').id, inner = a.named('Inner').id;
      expect(a.drive.moveTargets(outer), isEmpty);
      expect(a.drive.moveTargets(inner).map((f) => f.id), [outer]);
      await expectLater(a.drive.moveItem(outer, inner), throwsArgumentError);
      await expectLater(a.drive.moveItem(outer, outer), throwsArgumentError);
    });

    test('unusable names are refused', () {
      for (final name in ['', '   ', 'a/b', r'a\b', 'a:b', 'x' * 201]) {
        expect(DriveController.nameProblem(name), isNotNull, reason: name);
      }
      expect(DriveController.nameProblem('ছবি ২০২৬ (1).jpg'), isNull);
    });

    testWidgets('dialogs keep the extension and tell "top level" from "cancel"', (tester) async {
      DriveItem item(String id, String name, {String? parent, bool folder = false}) => DriveItem(
          id: id, name: name, size: 0, extension: '', uploadDate: DateTime(2026), isFolder: folder, parentFolderId: parent);
      final photo = item('p', 'my.photo.jpg', parent: 'in');
      Object? result = 'untouched';
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
        context = c;
        return const SizedBox();
      })));

      RenameDialog.show(context, photo).then((r) => result = r);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'a/b');
      await tester.tap(find.text('Rename'));
      await tester.pumpAndSettle();
      expect(find.textContaining('cannot contain'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'sunset');
      await tester.tap(find.text('Rename'));
      await tester.pumpAndSettle();
      expect(result, 'sunset.jpg');

      final folders = [item('in', 'Inner', parent: 'out', folder: true), item('out', 'Outer', folder: true)];
      for (final (label, check) in <(String, bool Function(Object?))>[
        ('All files', (r) => r is MoveTarget && r.folderId == null),
        ('Outer', (r) => r is MoveTarget && r.folderId == 'out'),
        ('Cancel', (r) => r == null),
      ]) {
        MoveDialog.show(context, photo, folders).then((r) => result = r);
        await tester.pumpAndSettle();
        expect(find.text('Current place'), findsOneWidget);
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(check(result), isTrue, reason: label);
      }
    });
  });

  group('Resuming uploads', () {
    /// Uploads until the connection drops after [parts] parts.
    Future<(Uint8List, String)> interruptedUpload(int parts) async {
      final bytes = bigFile();
      final hash = await IsolateCryptoWorker.computeSha256Checksum(bytes);
      final source = File('${storage.path}/film.mkv')..writeAsBytesSync(bytes);
      final key = await vaultKey();
      vault.failAfter = parts;
      await expectLater(
        serviceFor(vault).uploadFile(
          fileName: 'film.mkv',
          fileBytes: bytes,
          sha256: hash,
          masterKey: key,
          journal: await UploadJournal.open(phone: phone, key: key),
          localPath: source.path,
          userPhone: phone,
        ),
        throwsException,
      );
      expect(vault.uploads, parts);
      vault.failAfter = null;
      return (bytes, PendingUpload.keyFor('film.mkv', partSize, hash));
    }

    test('after a restart only the missing parts are sent', () async {
      final (bytes, key) = await interruptedUpload(4);
      final device = Device(vault);
      await device.drive.loadAccountFiles(phone);
      expect(device.items, isEmpty, reason: 'half a file is not a file');
      final waiting = device.transfers.single;
      expect((waiting.canResume, waiting.resumeKey), (true, key));
      expect(waiting.bytesTransferred, inInclusiveRange(3 * partSize, 4 * partSize));

      await device.drive.resumeUpload(key, masterPassword: passphrase, userPhone: phone);
      expect(vault.uploads, 6);
      expect(device.transfers.where((t) => t.canResume), isEmpty);
      final synced = await vault.syncFiles();
      expect(synced.single.chunks!.length, 6);
      final fresh = serviceFor(vault);
      expect(await fresh.downloadFile(item: synced.single, masterKey: await vaultKey()), bytes);
      expect((await UploadJournal.open(phone: phone, key: await vaultKey())).uploads, isEmpty);
    });

    test('parts deleted in Telegram meanwhile are sent again', () async {
      final (bytes, key) = await interruptedUpload(4);
      vault.messages.remove(vault.messages.keys.first);
      final device = Device(vault);
      await device.drive.loadAccountFiles(phone);
      await device.drive.resumeUpload(key, masterPassword: passphrase, userPhone: phone);
      expect(vault.uploads, 7);
      final fresh = serviceFor(vault);
      expect(await fresh.downloadFile(item: device.items.single, masterKey: await vaultKey()), bytes);
    });

    test('discarding removes the parts from Telegram', () async {
      final (_, key) = await interruptedUpload(2);
      final device = Device(vault);
      await device.drive.loadAccountFiles(phone);
      await device.drive.discardUpload(key, masterPassword: passphrase, userPhone: phone);
      expect(vault.messages, isEmpty);
      expect(device.transfers, isEmpty);
      expect((await UploadJournal.open(phone: phone, key: await vaultKey())).uploads, isEmpty);
    });

    test('the journal is encrypted and useless with another passphrase', () async {
      await interruptedUpload(1);
      final file = storage.listSync(recursive: true).whereType<File>().singleWhere((f) => f.path.contains('uploads_'));
      expect(String.fromCharCodes(file.readAsBytesSync()), isNot(contains('film')));
      expect((await UploadJournal.open(phone: phone, key: enc.Key(Uint8List(32)))).uploads, isEmpty);
    });
  });
}
