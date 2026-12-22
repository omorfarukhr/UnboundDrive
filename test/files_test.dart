import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/platform/file_saver.dart';
import 'package:unbounddrive/core/platform/temporary_media.dart';
import 'package:unbounddrive/core/security/hardware_security_manager.dart';
import 'package:unbounddrive/core/security/isolate_crypto_worker.dart';
import 'package:unbounddrive/core/telegram/vault_messages.dart';
import 'package:unbounddrive/core/transfers/upload_source.dart';
import 'package:unbounddrive/core/utils/thumbnail/thumbnail_helper.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/drive/domain/models/drive_item.dart';
import 'package:unbounddrive/features/drive/presentation/controllers/drive_controller.dart';
import 'fake_vault.dart';

Future<Uint8List> picture(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  for (int i = 0; i < 400; i++) {
    canvas.drawCircle(ui.Offset(i * 37.0 % width, i * 91.0 % height), 60,
        ui.Paint()..color = ui.Color(0xFF000000 | i * 7919));
  }
  final image = await recorder.endRecording().toImage(width, height);
  return (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final key = enc.Key(Uint8List(32));
  late FakeVault vault;
  late Directory storage;
  late DriveController drive;
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    vault = FakeVault();
    storage = useTemporaryStorage();
    container = ProviderContainer(overrides: [
      vaultStorageServiceProvider.overrideWithValue(
          VaultStorageService(backend: vault, singlePartLimit: 1000, partSize: 400)),
    ]);
    addTearDown(container.dispose);
    drive = container.read(driveControllerProvider.notifier);
    await drive.loadAccountFiles('+1');
  });

  Future<DriveItem> upload(String name, List<int> bytes) async {
    final file = File('${storage.path}/$name')..writeAsBytesSync(bytes);
    return drive.uploadSource(await FileSource.open(file.path), masterKey: key, userPhone: '+1');
  }

  test('a file is read piece by piece and arrives unchanged', () async {
    final bytes = List.generate(1950, (i) => i * 31 % 256);
    final item = await upload('big.bin', bytes);
    expect(item.chunks!.map((c) => c.byteLength), [400, 400, 400, 400, 350]);
    expect(item.rawBytes, isNull);
    final service = VaultStorageService(backend: vault);
    expect(await service.downloadFile(item: item, masterKey: key), bytes);
    final parts = await service.downloadParts(item: item, masterKey: key).toList();
    expect(parts.map((p) => p.length), [400, 400, 400, 400, 350]);
    expect(parts.expand((p) => p), bytes);
  });

  test('a file that changes during the upload is not mixed up', () async {
    final file = File('${storage.path}/log.txt')..writeAsBytesSync(List.filled(2000, 1));
    final source = await FileSource.open(file.path);
    file.writeAsBytesSync(List.filled(900, 2));
    await expectLater(source.read(800, 1200), throwsException);
  });

  test('a photo gets a small thumbnail, and huge ones from older versions shrink', () async {
    final photo = await picture(1600, 1200);
    final item = await upload('p.png', photo);
    expect(item.thumbnailBytes!.length, lessThan(photo.length ~/ 4));
    final shown = await (await ui.instantiateImageCodec(item.thumbnailBytes!)).getNextFrame();
    expect((shown.image.width, shown.image.height), (240, 180));
    expect(await ThumbnailHelper.imageThumbnail(Uint8List.fromList(utf8.encode('no picture'))), isNull);
  });

  test('only the files opened last stay in memory', () async {
    final vaultKey = enc.Key(await IsolateCryptoWorker.deriveKeyArgon2id(
        passphrase: 'pass', salt: HardwareSecurityManager.getAccountSalt('+1')));
    for (final name in ['a', 'b', 'c', 'huge']) {
      final file = File('${storage.path}/$name')..writeAsBytesSync(List.filled(name == 'huge' ? 200 : 60, 1));
      await drive.uploadSource(await FileSource.open(file.path), masterKey: vaultKey, userPhone: '+1');
    }
    drive.maxBytesInMemory = 130;
    List<String> held() =>
        [for (final i in container.read(driveControllerProvider)) if (i.rawBytes != null) i.name]..sort();
    for (final (open, expected) in [('a', ['a']), ('b', ['a', 'b']), ('c', ['b', 'c']), ('huge', ['b', 'c'])]) {
      final item = container.read(driveControllerProvider).singleWhere((i) => i.name == open);
      expect(await drive.downloadItem(item, masterPassword: 'pass', userPhone: '+1'), isNotEmpty);
      expect(held(), expected);
    }
  });

  test('a file that should be encrypted but is not is refused', () async {
    final item = await upload('contract.pdf', utf8.encode('real'));
    final (message, _) = vault.messages[item.telegramMessageId!]!;
    vault.messages[item.telegramMessageId!] = (message, Uint8List.fromList(utf8.encode('forged')));
    final service = VaultStorageService(backend: vault);
    await expectLater(service.downloadFile(item: item, masterKey: key), throwsA(predicate((e) => '$e'.contains('replaced'))));

    final direct = groupVaultMessages([
      VaultMessage(messageId: 9, chatId: vaultChat, caption: '', fileName: 'x.pdf', size: 6, date: DateTime(2026)),
    ]).single;
    expect(direct.isEncrypted, isFalse, reason: 'put there with a normal Telegram app');
    vault.messages[9] = (
      VaultMessage(messageId: 9, chatId: vaultChat, caption: '', fileName: 'x.pdf', size: 6, date: DateTime(2026)),
      Uint8List.fromList(utf8.encode('direct'))
    );
    expect(utf8.decode(await service.downloadFile(item: direct, masterKey: key)), 'direct');
  });

  test('names from Telegram cannot leave the Downloads folder', () {
    expect(safeFileName('../../etc/passwd'), isNot(contains('/')));
    expect(safeFileName('../../etc/passwd'), isNot(startsWith('.')));
    expect(safeFileName('a:b?.txt'), 'a_b_.txt');
    expect(safeFileName('...'), 'file');
    expect(safeFileName('ছুটির ছবি.jpg'), 'ছুটির ছবি.jpg');
  });

  test('saving twice keeps both files and leaves no decrypted copy behind', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (int i = 0; i < 2; i++) {
      await saveFile('note.txt', Stream.value(Uint8List.fromList(utf8.encode('text $i'))));
    }
    expect(File('${storage.path}/note.txt').readAsStringSync(), 'text 0');
    expect(File('${storage.path}/note (1).txt').readAsStringSync(), 'text 1');
    expect(Directory('${storage.path}/saving').listSync(), isEmpty);
    await expectLater(saveFile('bad.txt', Stream.error(Exception('offline'))), throwsException);
    expect(File('${storage.path}/bad.txt').existsSync(), isFalse);
    expect(Directory('${storage.path}/saving').listSync(), isEmpty);
  });

  test('previews remove their decrypted copy, also those of older versions', () async {
    File('${storage.path}/unbound_preview_file_1.mp4').writeAsStringSync('secret');
    final media = await TemporaryMedia.create(Uint8List(3), extension: 'mp3', mimeType: 'audio/mpeg');
    expect(File(media.path!).existsSync(), isTrue);
    expect(File('${storage.path}/unbound_preview_file_1.mp4').existsSync(), isFalse);
    await media.dispose();
    expect(File(media.path!).existsSync(), isFalse);
  });
}
