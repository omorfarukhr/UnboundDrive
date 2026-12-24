import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import '../domain/models/transfer_item.dart';
import 'transfer_manager.dart';

final uploadNotificationProvider = Provider<UploadNotification>((ref) {
  final notification = UploadNotification();
  ref.listen(transferManagerProvider, (_, items) => notification.update(items), fireImmediately: true);
  ref.onDispose(notification.dispose);
  return notification;
});

/// Shows uploads in Android's notification bar. While it does, Android keeps the
/// app running, also when another app is open. See UploadService.kt.
class UploadNotification {
  static const MethodChannel _channel = MethodChannel('app.unbounddrive/uploads');
  static bool get isSupported => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// How long the app stays protected after the last upload: the next file of a
  /// selection follows, and the file list is saved.
  static const Duration linger = Duration(seconds: 10);
  static const Duration _interval = Duration(seconds: 1);

  final Set<String> _seen = {}; // uploads since the notification appeared
  Map<String, Object>? _shown;
  Map<String, Object>? _next;
  Timer? _pause;
  Timer? _end;

  /// Without the permission uploads run as well, only nobody sees them there.
  Future<void> askPermission() async {
    if (!isSupported) return;
    try {
      await Permission.notification.request();
    } catch (_) {
      // Another request is open
    }
  }

  void update(List<TransferItem> items) {
    if (!isSupported) return;
    final uploads = items.where((i) => i.type == TransferType.upload);
    final running = uploads.where((i) => i.status == TransferStatus.inProgress).toList();
    if (running.isNotEmpty) {
      _end?.cancel();
      _end = null;
      _seen.addAll(running.map((i) => i.id));
      final item = running.last; // the one that started first
      final percent = (item.progress * 100).floor();
      _show({
        'title': running.length == 1 ? item.fileName : "${item.fileName} and ${running.length - 1} more",
        'text': item.stage,
        'numbers': [if (percent > 0) "$percent%", item.speed].where((t) => t.isNotEmpty).join(" · "),
        'percent': percent > 0 ? percent : -1,
        'state': 'running',
      });
    } else if (_seen.isNotEmpty && items.isEmpty && _end == null) {
      _hide(); // logged out
    } else if (_seen.isNotEmpty && _end == null) {
      final ended = uploads.where((i) => _seen.contains(i.id)).toList();
      final failed = ended.where((i) => i.status == TransferStatus.failed).toList();
      final result = {
        'title': failed.isEmpty ? "Upload complete" : "Upload failed",
        'text': failed.isNotEmpty
            ? "${failed.first.fileName}: ${failed.first.errorMessage ?? "unknown error"}"
            : ended.length == 1
                ? ended.single.fileName
                : "${_seen.length} files are in your vault",
        'percent': 100,
        'state': failed.isEmpty ? 'done' : 'failed',
      };
      _show(result);
      _end = Timer(linger, () {
        _seen.clear();
        _end = null;
        _send('finish', result);
      });
    }
  }

  void _hide() {
    _seen.clear();
    _pause?.cancel();
    _pause = null;
    _shown = _next = null;
    _channel.invokeMethod<void>('hide').ignore();
  }

  /// Android ignores notifications that change too often.
  void _show(Map<String, Object> content) {
    if (mapEquals(content, _next ?? _shown)) return;
    _next = content;
    if (_pause != null) return;
    _shown = _next;
    _next = null;
    _send('show', content);
    _pause = Timer(_interval, () {
      _pause = null;
      final next = _next;
      _next = null;
      if (next != null) _show(next);
    });
  }

  void _send(String method, Map<String, Object> content) {
    if (method == 'finish') {
      _pause?.cancel();
      _pause = null;
      _shown = _next = null;
    }
    _channel.invokeMethod<void>(method, content).ignore();
  }

  void dispose() {
    _pause?.cancel();
    _end?.cancel();
  }
}
