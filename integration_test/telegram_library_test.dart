// Runs on an Android device or emulator:
//   flutter test integration_test/telegram_library_test.dart
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tdlib/td_runtime.dart' as td;
import 'package:unbounddrive/core/platform/network_monitor.dart';
import 'package:unbounddrive/features/transfers/data/upload_notification.dart';
import 'package:unbounddrive/features/transfers/domain/models/transfer_item.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // The package once brought a library three years older than its Dart code. The
  // app could not read how uploads ended and waited forever.
  testWidgets('the Telegram library is the one the Dart code was made for', (tester) async {
    final runtime = await td.TdRuntime.start(checkVersion: true); // throws if not
    expect(runtime.isReceiving, isTrue);
  });

  testWidgets('Android tells which network is used and what the app sends', (tester) async {
    final type = await NetworkMonitor.changes.first.timeout(const Duration(seconds: 10));
    expect(type, isIn(['wifi', 'mobile', 'other']));
    expect(await NetworkMonitor.sentBytes(), greaterThanOrEqualTo(0));
  });

  testWidgets('an upload appears in the notification bar', (tester) async {
    const platform = MethodChannel('app.unbounddrive/uploads');
    final notification = UploadNotification();
    TransferItem item(TransferStatus status, double progress) => TransferItem(
          id: 'a',
          fileName: 'holiday.jpg',
          totalBytes: 1000,
          type: TransferType.upload,
          status: status,
          progress: progress,
          speed: '120 KB/s',
          stage: 'Uploading to Telegram',
          createdAt: DateTime(2026),
        );
    for (int i = 0; i < 20; i++) {
      notification.update([item(TransferStatus.inProgress, i / 20)]);
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    notification.update([item(TransferStatus.completed, 1)]);
    await Future<void>.delayed(UploadNotification.linger + const Duration(seconds: 1));
    debugPrint("NOW: the result is shown");
    await Future<void>.delayed(const Duration(seconds: 5));
    // An upload that ends at once must not crash the service that is starting
    for (int i = 0; i < 5; i++) {
      await platform.invokeMethod<void>('show', {'title': 'b', 'text': '', 'percent': -1, 'state': 'running'});
      await platform.invokeMethod<void>('finish', {'title': 'b', 'text': '', 'percent': 100, 'state': 'done'});
    }
    debugPrint("NOW: a short upload");
    await Future<void>.delayed(const Duration(seconds: 5));
  });
}
