import 'dart:async';

/// Tells a slow upload from one that is stuck.
///
/// Telegram confirms an upload in pieces and has several of them on the way at
/// once, so over a slow connection nothing is confirmed for minutes although it
/// works. What the phone really sends tells the difference.
class UploadWatch {
  static const Duration _interval = Duration(seconds: 2);

  /// Less than this in [stuckAfter] are only attempts to reach the other side.
  static const int _minimumBytes = 30 * 1024;
  static const Duration stuckAfter = Duration(seconds: 30);
  static const Duration giveUpAfter = Duration(minutes: 3);

  /// The limit while data leaves the phone but Telegram confirms none of it.
  static const Duration unconfirmedLimit = Duration(minutes: 15);

  final Future<int?> Function() sentBytes;

  /// Called when nothing moved for [stuckAfter], and again after each further one.
  final void Function() reconnect;

  /// Told how many bytes per second leave the phone, null if that is not known.
  final void Function(double? bytesPerSecond)? onRate;

  UploadWatch({required this.sentBytes, required this.reconnect, this.onRate});

  final List<(Duration, int)> _samples = []; // of the last [stuckAfter], oldest first
  Duration _now = Duration.zero;
  Duration _lastConfirmed = Duration.zero;
  Duration _lastMoved = Duration.zero;
  Duration _lastReconnect = Duration.zero;

  /// Telegram has received something.
  void confirmed() => _lastConfirmed = _lastMoved = _now;

  /// Waits for [result]. Throws a [TimeoutException] if the upload is stuck.
  Future<T> wait<T>(Future<T> result) async {
    final stuck = Completer<Never>()..future.ignore();
    sentBytes().then((total) => total == null ? null : _samples.insert(0, (Duration.zero, total))).ignore();
    final timer = Timer.periodic(_interval, (timer) async {
      _now = _interval * timer.tick;
      final total = await sentBytes().catchError((Object _) => null);
      if (stuck.isCompleted || !timer.isActive) return;
      _look(total);
      if (_now - _lastMoved >= giveUpAfter || _now - _lastConfirmed >= unconfirmedLimit) {
        stuck.completeError(TimeoutException("No progress"));
      }
    });
    try {
      return await Future.any([result, stuck.future]);
    } finally {
      timer.cancel();
    }
  }

  void _look(int? total) {
    if (total == null) {
      // It may just be slow, and a new connection starts the pieces on their way again
      onRate?.call(null);
      return;
    }
    _samples.add((_now, total));
    while (_samples.length > 2 && _now - _samples[1].$1 >= stuckAfter) {
      _samples.removeAt(0);
    }
    final recent = _samples.firstWhere((s) => _now - s.$1 <= const Duration(seconds: 6));
    final seconds = (_now - recent.$1).inMilliseconds / 1000;
    onRate?.call(seconds > 0 ? (total - recent.$2) / seconds : null);

    final (since, before) = _samples.first;
    if (_now - since < stuckAfter) return;
    if (total - before >= _minimumBytes) {
      _lastMoved = _now;
    } else if (_now - _lastConfirmed >= stuckAfter && _now - _lastReconnect >= stuckAfter) {
      _lastReconnect = _now;
      reconnect();
    }
  }
}
