import 'dart:io';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/platform/device_media.dart';
import 'package:unbounddrive/core/security/hardware_security_manager.dart';
import 'package:unbounddrive/features/backup/data/camera_backup.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/drive/presentation/controllers/drive_controller.dart';
import 'fake_vault.dart';

const phone = '+100';

class FakeCamera extends DeviceMedia {
  final pictures = <CameraMedia>[];
  bool wifi = true, charging = false;
  final gone = <String>{};
  int limit = 500;

  void take(String name, int second) =>
      pictures.add(CameraMedia(uri: 'content://$name', name: name, size: 3, added: second));

  @override
  Future<List<CameraMedia>> newMedia({
    required int since,
    required bool images,
    required bool videos,
    int limit = 500,
  }) async =>
      (pictures.where((p) => p.added > since && (p.name.endsWith('mp4') ? videos : images)).toList()
            ..sort((a, b) => a.added.compareTo(b.added)))
          .take(this.limit)
          .toList();

  @override
  Future<void> copyMedia(String uri, String path) async {
    if (gone.contains(uri)) throw Exception('gone');
    await File(path).writeAsString(uri);
  }

  @override
  Future<DeviceConditions> conditions() async =>
      DeviceConditions(online: true, unmetered: wifi, charging: charging, sdk: 35);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeVault vault;
  late FakeCamera camera;
  late ProviderContainer container;
  late Directory storage;

  ProviderContainer startApp() {
    final c = ProviderContainer(overrides: [
      vaultStorageServiceProvider.overrideWithValue(VaultStorageService(backend: vault)),
      cameraBackupProvider.overrideWith((ref) => CameraBackup(camera, ref.watch(driveControllerProvider.notifier))),
    ]);
    addTearDown(c.dispose);
    return c;
  }

  CameraBackup backup() => container.read(cameraBackupProvider.notifier);
  BackupStatus status() => container.read(cameraBackupProvider);
  List<String> uploaded() => vault.files.map((f) => f.name).toList()..sort();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await HardwareSecurityManager.storeVaultPassphrase(phone, 'secret phrase');
    storage = useTemporaryStorage();
    vault = FakeVault();
    camera = FakeCamera()
      ..take('1.jpg', 10)
      ..take('2.jpg', 10)
      ..take('3.mp4', 11);
    container = startApp();
    await container.read(driveControllerProvider.notifier).loadAccountFiles(phone);
  });

  test('does nothing until it is turned on', () async {
    await backup().run(phone: phone);
    expect(uploaded(), isEmpty);
  });

  test('uploads each picture once into its folder and continues with new ones', () async {
    await backup().enable(includeExisting: true, phone: phone);
    await backup().run(phone: phone);
    expect(uploaded(), ['1.jpg', '2.jpg', '3.mp4']);
    final items = container.read(driveControllerProvider);
    final folder = items.singleWhere((i) => i.isFolder);
    expect(folder.name, CameraBackup.folderName);
    expect(items.where((i) => !i.isFolder).every((i) => i.parentFolderId == folder.id), isTrue);
    expect((status().isRunning, status().waitingFor, status().lastFinished != null), (false, null, true));
    expect(Directory('${storage.path}/backup').listSync(), isEmpty, reason: 'no unencrypted copies stay behind');

    camera.take('4.jpg', 11); // the same second as the last one
    container = startApp();
    await container.read(driveControllerProvider.notifier).loadAccountFiles(phone);
    await backup().run(phone: phone);
    expect(uploaded(), ['1.jpg', '2.jpg', '3.mp4', '4.jpg']);
    expect(vault.uploads, 4);
  });

  test('only new pictures, if the user wants that', () async {
    await backup().enable(includeExisting: false, phone: phone);
    camera.take('later.jpg', DateTime.now().millisecondsSinceEpoch ~/ 1000 + 5);
    await backup().run(phone: phone);
    expect(uploaded(), ['later.jpg']);
  });

  test('waits for Wi-Fi and the charger unless asked to start now', () async {
    camera.wifi = false;
    await backup().enable(includeExisting: true, phone: phone);
    await backup().run(phone: phone);
    expect(uploaded(), isEmpty);
    expect(status().waitingFor, 'Wi-Fi');
    camera.wifi = true;
    await backup().change(whileCharging: true);
    await backup().run(phone: phone);
    expect(uploaded(), isEmpty);
    expect(status().waitingFor, 'the charger');
    await backup().run(phone: phone, now: true);
    expect(uploaded().length, 3);
  });

  test('an interruption loses nothing and a deleted picture does not block the rest', () async {
    camera.gone.add('content://1.jpg');
    vault.failAfter = 1;
    await backup().enable(includeExisting: true, phone: phone);
    await backup().run(phone: phone);
    expect(uploaded(), ['2.jpg']);
    expect(status().waitingFor, 'a working connection');
    vault.failAfter = null;
    await backup().run(phone: phone, now: true);
    expect(uploaded(), ['2.jpg', '3.mp4']);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('videos can be left out', () async {
    await backup().change(videos: false);
    await backup().enable(includeExisting: true, phone: phone);
    await backup().run(phone: phone);
    expect(uploaded(), ['1.jpg', '2.jpg']);
  });
}
