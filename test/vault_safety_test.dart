import 'dart:convert';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/security/hardware_security_manager.dart';
import 'package:unbounddrive/core/security/secure_vault_manifest.dart';
import 'package:unbounddrive/core/transfers/sealed_part.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/drive/domain/models/drive_item.dart';
import 'package:unbounddrive/features/drive/presentation/controllers/drive_controller.dart';
import 'fake_vault.dart';

const phone = '+100';
const right = 'correct horse', typo = 'corect horse';

/// Devices share one Telegram but nothing else.
class Device {
  final ProviderContainer container;
  Device._(this.container);

  static Future<Device> open(FakeVault vault, {String? passphrase = right}) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    if (passphrase != null) await HardwareSecurityManager.storeVaultPassphrase(phone, passphrase);
    final container = ProviderContainer(overrides: [
      vaultStorageServiceProvider.overrideWithValue(VaultStorageService(backend: vault)),
    ]);
    addTearDown(container.dispose);
    final device = Device._(container);
    await device.drive.loadAccountFiles(phone);
    await pumpEventQueue();
    return device;
  }

  DriveController get drive => container.read(driveControllerProvider.notifier);
  List<DriveItem> get items => container.read(driveControllerProvider);
  List<String> get names => items.map((i) => i.name).toList();
  DriveItem named(String name) => items.singleWhere((i) => i.name == name);

  Future<void> addFolder(String name, {String? inside}) async {
    await Future<void>.delayed(const Duration(milliseconds: 2)); // folder IDs are timestamps
    await drive.createFolder(name, parentFolderId: inside);
    await pumpEventQueue();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeVault vault;
  setUp(() {
    vault = FakeVault();
    useTemporaryStorage();
  });

  Future<void> put(String name) => vault.uploadChunk(
      part: SealedPart.memory(Uint8List(60), sha256: ''), fileName: name, uploadId: name, chunkIndex: 0, totalChunks: 1, totalSize: 1);

  group('A mistyped passphrase', () {
    test('is recognised, and a new vault is not mistaken for one', () async {
      final a = await Device.open(vault);
      expect(await a.drive.isNewVault(), isTrue);
      expect(await a.drive.opensVault('anything'), isTrue);
      await a.addFolder('Family');
      expect(await a.drive.isNewVault(), isFalse);
      expect(await a.drive.opensVault(right), isTrue);
      expect(await a.drive.opensVault(typo), isFalse);
      vault.offline = true;
      await expectLater(a.drive.opensVault(right), throwsException);
      await expectLater(a.drive.isNewVault(), throwsException);
    });

    test('never overwrites the folders of the vault', () async {
      await (await Device.open(vault)).addFolder('Family');
      final lists = vault.manifests.length;
      final b = await Device.open(vault, passphrase: typo);
      expect(await b.drive.getSavedPassphrase(phone), isNull, reason: 'a wrong one must be asked again');
      await b.drive.setVaultPassphrase(typo, phone); // even if something let it through
      await b.addFolder('Work');
      expect(vault.manifests.length, lists);
      expect((await Device.open(vault)).names, ['Family']);
    });

    test('stored by an older version is skipped and covered by a good list', () async {
      final a = await Device.open(vault);
      await a.addFolder('Family');
      vault.manifests.insert(
        0,
        SecureVaultManifest(lastUpdated: DateTime.now(), channelId: 0, items: const [])
            .exportEncryptedManifest(enc.Key(Uint8List(32))),
      );
      final b = await Device.open(vault);
      expect(b.names, ['Family']);
      expect((await VaultStorageService(backend: vault).hasCloudList()), isTrue);
      expect(await b.drive.opensVault(right), isTrue);
      expect((await Device.open(vault)).names, ['Family']);
    });
  });

  test('a vault with files but without a list is not treated as new', () async {
    await put('old.pdf');
    final a = await Device.open(vault, passphrase: null);
    expect(vault.manifests, isEmpty);
    expect(await a.drive.isNewVault(), isFalse);
    expect(await a.drive.opensVault('short'), isTrue, reason: 'nothing to compare it with');
  });

  group('Several devices', () {
    test('a deleted file and folder stay deleted everywhere', () async {
      await put('old.pdf');
      await put('keep.pdf');
      final a = await Device.open(vault);
      await a.addFolder('Trash');
      final b = await Device.open(vault);
      expect(b.names, unorderedEquals(['old.pdf', 'keep.pdf', 'Trash']));

      await a.drive.deleteItem(a.named('old.pdf').id, userPhone: phone);
      await a.drive.deleteItem(a.named('Trash').id, userPhone: phone);
      await pumpEventQueue();
      await b.drive.reloadPersistedItems(phone);
      expect(b.names, ['keep.pdf']);
      await b.addFolder('New');
      expect((await Device.open(vault)).names, unorderedEquals(['keep.pdf', 'New']));
    });

    test('a file deleted in the Telegram app disappears from the list', () async {
      await put('a.pdf');
      await put('b.pdf');
      final a = await Device.open(vault);
      vault.messages.remove(1);
      await a.drive.reloadPersistedItems(phone);
      await pumpEventQueue();
      expect(a.names, ['b.pdf']);
      expect((await Device.open(vault)).names, ['b.pdf']);
    });

    test('changes made at the same time are both kept', () async {
      final a = await Device.open(vault);
      final b = await Device.open(vault);
      await a.addFolder('From A');
      await b.addFolder('From B'); // B has not refreshed since
      expect((await Device.open(vault)).names, unorderedEquals(['From A', 'From B']));
    });

    test('something renamed after it was deleted elsewhere survives', () async {
      final a = await Device.open(vault);
      await a.addFolder('Plans');
      final b = await Device.open(vault);
      await a.drive.deleteItem(a.named('Plans').id, userPhone: phone);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await b.drive.renameItem(b.named('Plans').id, 'Plans 2026');
      await pumpEventQueue();
      expect((await Device.open(vault)).names, ['Plans 2026']);
    });
  });

  test('without a connection nothing is lost and the failure is reported', () async {
    await put('a.pdf');
    final a = await Device.open(vault);
    vault.offline = true;
    await expectLater(a.drive.reloadPersistedItems(phone), throwsException);
    await a.addFolder('Offline');
    expect(a.names, unorderedEquals(['a.pdf', 'Offline']));
    await expectLater(a.drive.deleteItem(a.named('a.pdf').id, userPhone: phone), throwsException);
    expect(a.names, contains('a.pdf'));
    vault.offline = false;
    await a.drive.reloadPersistedItems(phone);
    await pumpEventQueue();
    expect((await Device.open(vault)).names, unorderedEquals(['a.pdf', 'Offline']));
  });

  test('the list saved on the device is encrypted, and older readable ones are replaced', () async {
    await put('salary.pdf');
    final a = await Device.open(vault);
    await a.addFolder('Private');
    await a.drive.cacheWritten;
    final prefs = await SharedPreferences.getInstance();
    String saved() => prefs.getString('ubd_cached_vault_ledger_$phone')!;
    expect(utf8.decode(base64Decode(saved()), allowMalformed: true), isNot(contains('salary')));

    vault.offline = true;
    await expectLater(a.drive.loadAccountFiles(phone), throwsException);
    expect(a.names, unorderedEquals(['salary.pdf', 'Private']), reason: 'readable without a connection');

    await prefs.setString(
      'ubd_cached_vault_ledger_$phone',
      jsonEncode(SecureVaultManifest(lastUpdated: DateTime.now(), channelId: 0, items: a.items).toJson()),
    );
    expect(saved(), contains('salary'));
    await expectLater(a.drive.loadAccountFiles(phone), throwsException);
    await a.drive.cacheWritten;
    expect(a.names, contains('salary.pdf'));
    expect(saved(), isNot(contains('salary')));
  });

  test('many quick changes end with the latest list on top', () async {
    final a = await Device.open(vault);
    await a.addFolder('F');
    for (final name in ['1', '2', '3', '4', 'final']) {
      a.drive.renameItem(a.items.single.id, name); // not awaited on purpose
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect((await Device.open(vault)).names, ['final']);
  });
}
