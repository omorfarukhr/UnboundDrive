import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/core/constants/app_version.dart';
import 'package:unbounddrive/core/network/idle_timeout.dart';
import 'package:unbounddrive/core/transfers/resumable_transfer_manager.dart';
import 'package:unbounddrive/core/transfers/speed_meter.dart';
import 'package:unbounddrive/core/transfers/upload_source.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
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
    final seen = <(double, int, String)>[];
    final upload = VaultStorageService(backend: vault, singlePartLimit: 1000, partSize: 1000).uploadFile(
      source: MemorySource(name: 'a.bin', bytes: Uint8List(2000)),
      masterKey: key,
      onProgress: (progress, bytes, speed, stage) => seen.add((progress, bytes, speed)),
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
    const mb = 1024 * 1024;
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
      expect(formatSpeed(speed), '102 KB/s');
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
      expect(formatSpeed(meter.add(s(40), 20 * mb)), '512 KB/s');
    });

    test('starts again when a part has to be repeated', () {
      final meter = SpeedMeter()..averageOnly = false;
      meter.add(s(0), 0);
      meter.add(s(1), 10 * mb);
      expect(meter.add(s(2), 0), 0);
      expect(formatSpeed(meter.add(s(3), mb)), '1.0 MB/s');
    });
  });

  group('Slow connections', () {
    testWidgets('an upload that keeps moving may take as long as it needs', (tester) async {
      final idle = IdleTimeout(const Duration(minutes: 3));
      final sent = Completer<int>();
      int? result;
      idle.wait(sent.future).then((r) => result = r);
      for (int i = 0; i < 60; i++) {
        await tester.pump(const Duration(minutes: 2));
        idle.touch();
      }
      sent.complete(7);
      await tester.pump();
      expect(result, 7);
      await tester.pump(const Duration(minutes: 5)); // no timer is left
    });

    testWidgets('an upload that stopped moving is given up', (tester) async {
      Object? error;
      IdleTimeout(const Duration(minutes: 3)).wait(Completer<void>().future).catchError((Object e) {
        error = e;
      });
      await tester.pump(const Duration(minutes: 2));
      expect(error, isNull);
      await tester.pump(const Duration(minutes: 2));
      expect(error, isA<TimeoutException>());
    });
  });

  test('the version shown in the settings is the one of the app', () {
    final version = RegExp(r'^version: ([\d.]+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync())!;
    expect(appVersion, version.group(1));
  });
}
