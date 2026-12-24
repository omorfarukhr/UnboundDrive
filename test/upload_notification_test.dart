import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/features/transfers/data/upload_notification.dart';
import 'package:unbounddrive/features/transfers/domain/models/transfer_item.dart';

void main() {
  late List<(String, Map<Object?, Object?>)> sent;
  late UploadNotification notification;

  setUp(() {
    sent = [];
    notification = UploadNotification();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('app.unbounddrive/uploads'),
      (call) async {
        sent.add((call.method, call.arguments as Map<Object?, Object?>? ?? const {}));
        return null;
      },
    );
  });

  TransferItem item(
    String name, {
    TransferStatus status = TransferStatus.inProgress,
    TransferType type = TransferType.upload,
    double progress = 0,
    String speed = "",
    String stage = "",
    String? error,
  }) =>
      TransferItem(
        id: name,
        fileName: name,
        totalBytes: 100,
        type: type,
        status: status,
        progress: progress,
        speed: speed,
        stage: stage,
        errorMessage: error,
        createdAt: DateTime(2026),
      );

  void testOnAndroid(String description, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(description, body, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testOnAndroid('shows the progress, at most once a second', (tester) async {
    notification.update([item('a.jpg', stage: 'Preparing')]);
    await tester.pump();
    expect(sent.single.$1, 'show');
    expect(sent.single.$2, {'title': 'a.jpg', 'text': 'Preparing', 'numbers': '', 'percent': -1, 'state': 'running'});

    notification.update([item('a.jpg', progress: 0.2, speed: '5 KB/s', stage: 'Uploading to Telegram')]);
    notification.update([item('a.jpg', progress: 0.4, speed: '6 KB/s', stage: 'Uploading to Telegram')]);
    await tester.pump();
    expect(sent, hasLength(1));
    await tester.pump(const Duration(seconds: 1));
    expect(sent, hasLength(2));
    expect(sent.last.$2['numbers'], '40% · 6 KB/s');
    expect(sent.last.$2['text'], 'Uploading to Telegram');
    expect(sent.last.$2['percent'], 40);
    notification.dispose();
  });

  testOnAndroid('stays between the files of a selection and ends after the last one', (tester) async {
    const done = TransferStatus.completed;
    notification.update([item('a.jpg')]);
    await tester.pump(const Duration(seconds: 2));
    notification.update([item('a.jpg', status: done)]);
    await tester.pump(const Duration(seconds: 5));
    notification.update([item('b.jpg'), item('a.jpg', status: done)]);
    await tester.pump(const Duration(seconds: 20));
    expect(sent.where((s) => s.$1 == 'finish'), isEmpty);
    expect(sent.last.$2['title'], 'b.jpg');

    notification.update([item('b.jpg', status: done), item('a.jpg', status: done)]);
    await tester.pump(UploadNotification.linger);
    expect(sent.last.$1, 'finish');
    expect(sent.last.$2, containsPair('title', 'Upload complete'));
    expect(sent.last.$2, containsPair('text', '2 files are in your vault'));
  });

  testOnAndroid('says which file failed and why', (tester) async {
    notification.update([item('a.jpg')]);
    notification.update([item('a.jpg', status: TransferStatus.failed, error: 'offline')]);
    await tester.pump(UploadNotification.linger);
    expect(sent.last.$1, 'finish');
    expect(sent.last.$2, {'title': 'Upload failed', 'text': 'a.jpg: offline', 'percent': 100, 'state': 'failed'});
  });

  testOnAndroid('disappears when the user logs out', (tester) async {
    notification.update([item('a.jpg')]);
    await tester.pump(const Duration(seconds: 2));
    notification.update([]);
    await tester.pump(const Duration(minutes: 1));
    expect(sent.last.$1, 'hide');
    expect(sent.where((s) => s.$1 == 'finish'), isEmpty);
  });

  testOnAndroid('downloads and unfinished uploads of an earlier day do not appear', (tester) async {
    notification.update([
      item('d.jpg', type: TransferType.download),
      item('old.jpg', status: TransferStatus.paused),
    ]);
    await tester.pump(const Duration(minutes: 1));
    expect(sent, isEmpty);
  });
}
