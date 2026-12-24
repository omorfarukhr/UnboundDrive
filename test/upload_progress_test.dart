import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/core/constants/app_version.dart';
import 'package:unbounddrive/core/network/transfer_watch.dart';
import 'package:unbounddrive/core/telegram/telegram_backend.dart';
import 'package:unbounddrive/core/transfers/resumable_transfer_manager.dart';
import 'package:unbounddrive/core/transfers/speed_meter.dart';
import 'package:unbounddrive/core/transfers/upload_source.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/transfers/data/transfer_manager.dart';
import 'fake_vault.dart';

void main() {
  final key = enc.Key(Uint8List(32));

  Future<void> until(bool Function() condition) async {
    for (int i = 0; i < 100 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(condition(), isTrue, reason: 'nothing happened for 5 seconds');
  }

  test('a file in several parts shows progress inside a part, and is not done before Telegram confirms', () async {
    final vault = FakeVault();
    final release = Completer<void>();
    final sending = <int, void Function(int, int)>{};
    vault.whileSending = (index, onProgress) {
      sending[index] = onProgress;
      return release.future;
    };
    final seen = <(double, int)>[];
    final transfers = TransferManager();
    transfers.addListener((items) {
      if (items.isNotEmpty) seen.add((items.single.progress, items.single.bytesTransferred));
    });
    final upload = VaultStorageService(
            backend: vault, transferManager: transfers, singlePartLimit: 1000, partSize: 1000)
        .uploadFile(
      source: MemorySource(name: 'a.bin', bytes: Uint8List(2000)),
      masterKey: key,
    );
    await until(() => sending.length == 2);
    sending[0]!(500, 1000);
    await until(() => seen.any((s) => s.$1 >= 0.24 && s.$1 <= 0.26));
    sending[0]!(1000, 1000);
    sending[1]!(1000, 1000);
    await until(() => seen.last.$1 > 0.9);
    expect(seen.last.$1, lessThan(1.0));
    release.complete();
    await upload;
    expect(seen.last.$1, 1.0);
    expect(seen.last.$2, 2000);
  });

  group('Speed', () {
    const mb = 1000 * 1000;
    Duration s(double seconds) => Duration(milliseconds: (seconds * 1000).round());

    test('is what arrived during the last seconds', () {
      final meter = SpeedMeter()..averageOnly = false;
      double speed = 0;
      for (double t = 0; t <= 20; t += 0.5) {
        speed = meter.add(s(t), (t * 4 * mb).round());
      }
      expect(formatSpeed(speed), '4.0 MB/s');
      // The connection gets 40 times slower
      for (double t = 20.5; t <= 26; t += 0.5) {
        speed = meter.add(s(t), 80 * mb + ((t - 20) * 0.1 * mb).round());
      }
      expect(formatSpeed(speed), '100 KB/s');
    });

    test('falls to zero when nothing arrives any more', () {
      final meter = SpeedMeter()..averageOnly = false;
      for (double t = 0; t <= 3; t += 0.5) {
        meter.add(s(t), (t * mb).round());
      }
      double speed = 1;
      for (double t = 3.5; t <= 9; t += 0.5) {
        speed = meter.add(s(t), 3 * mb);
      }
      expect(formatSpeed(speed), '0 KB/s');
    });

    test('is the average when only whole parts are reported', () {
      final meter = SpeedMeter();
      meter.add(s(0), 0);
      meter.add(s(39.5), 0);
      // 20 MB at once are not 20 MB in half a second
      expect(formatSpeed(meter.add(s(40), 20 * mb)), '500 KB/s');
    });

    test('starts again when a part has to be repeated', () {
      final meter = SpeedMeter()..averageOnly = false;
      meter.add(s(0), 0);
      meter.add(s(1), 10 * mb);
      expect(meter.add(s(2), 0), 0);
      expect(formatSpeed(meter.add(s(3), mb)), '1.0 MB/s');
    });
  });

  test('says what is happening until Telegram confirms the first piece', () async {
    final vault = FakeVault();
    final release = Completer<void>();
    vault.whileSending = (_, __) => release.future;
    final transfers = TransferManager();
    final upload = VaultStorageService(backend: vault, transferManager: transfers)
        .uploadFile(source: MemorySource(name: 'a.bin', bytes: Uint8List(2000)), masterKey: key);
    expect(transfers.state.single.stage, 'Preparing', reason: 'it is listed at once');

    vault.link = const TelegramLink(isConnected: false, bytesPerSecond: 0);
    await until(() => transfers.state.single.stage == 'Waiting for a connection to Telegram');
    vault.link = const TelegramLink(bytesPerSecond: 5 * 1000);
    await until(() => transfers.state.single.stage == 'Uploading to Telegram');
    expect(transfers.state.single.speed, '5 KB/s', reason: 'what leaves the phone');
    expect(transfers.state.single.bytesTransferred, 0, reason: 'nothing is confirmed');
    release.complete();
    await upload;
    expect(transfers.state.single.bytesTransferred, 2000);
  });

  test('a failed upload says why', () async {
    final transfers = TransferManager();
    final service = VaultStorageService(backend: FakeVault()..failAfter = 0, transferManager: transfers);
    await expectLater(
      service.uploadFile(source: MemorySource(name: 'a.bin', bytes: Uint8List(9)), masterKey: key),
      throwsException,
    );
    expect(transfers.state.single.errorMessage, 'offline');
  });

  group('A slow or dead connection', () {
    late int sent; // counted by the phone
    late int reconnects;
    late TransferWatch watch;
    double? rate;
    Object? error;

    setUp(() {
      sent = 5000000;
      reconnects = 0;
      error = null;
      watch = TransferWatch(
          movedBytes: () async => sent, reconnect: () => reconnects++, onRate: (now) => rate = now);
    });

    Completer<int> start() {
      final result = Completer<int>();
      watch.wait(result.future).then((_) {}, onError: (Object e) {
        error = e;
      });
      return result;
    }

    Future<void> pass(WidgetTester tester, Duration time, {int bytesPerSecond = 0}) async {
      for (int i = 0; i < time.inSeconds; i++) {
        sent += bytesPerSecond;
        await tester.pump(const Duration(seconds: 1));
      }
    }

    testWidgets('a slow upload goes on although Telegram confirms nothing for minutes', (tester) async {
      final result = start();
      await pass(tester, const Duration(minutes: 7), bytesPerSecond: 5 * 1000);
      expect(error, isNull);
      expect(reconnects, 0, reason: 'new connections would start the pieces on their way again');
      expect(formatSpeed(rate!), '5 KB/s');
      result.complete(1);
      await tester.pump(const Duration(minutes: 5)); // no timer is left
      expect(error, isNull);
    });

    testWidgets('a dead connection is replaced after half a minute, and the upload goes on', (tester) async {
      final result = start();
      await pass(tester, const Duration(seconds: 28));
      expect(reconnects, 0);
      await pass(tester, const Duration(seconds: 4));
      expect(reconnects, 1);
      expect(rate, 0);
      await pass(tester, const Duration(minutes: 5), bytesPerSecond: 100 * 1024);
      expect(reconnects, 1);
      expect(error, isNull);
      result.complete(1);
      await tester.pump();
    });

    testWidgets('it gives up when nothing moves for three minutes', (tester) async {
      start();
      await pass(tester, const Duration(seconds: 175));
      expect(error, isNull);
      expect(reconnects, 5);
      await pass(tester, const Duration(seconds: 6));
      expect(error, isA<TimeoutException>());
    });

    testWidgets('it gives up when data leaves but never arrives', (tester) async {
      start();
      await pass(tester, const Duration(minutes: 14), bytesPerSecond: 50 * 1024);
      expect(error, isNull);
      await pass(tester, const Duration(minutes: 2), bytesPerSecond: 50 * 1024);
      expect(error, isA<TimeoutException>());
    });

    testWidgets('confirmations count where the phone cannot tell what it sends', (tester) async {
      watch = TransferWatch(movedBytes: () async => null, reconnect: () => reconnects++);
      start();
      for (int i = 0; i < 10; i++) {
        await pass(tester, const Duration(minutes: 2));
        watch.confirmed();
      }
      expect(error, isNull);
      expect(reconnects, 0);
      await pass(tester, const Duration(minutes: 4));
      expect(error, isA<TimeoutException>());
    });
  });

  test('the version shown in the settings is the one of the app', () {
    final version = RegExp(r'^version: ([\d.]+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync())!;
    expect(appVersion, version.group(1));
  });
}
