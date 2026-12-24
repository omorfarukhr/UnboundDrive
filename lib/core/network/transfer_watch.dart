import 'dart:async';

/// Tells a slow transfer from one that is stuck.
///
/// Files travel in pieces, several of them at once, so over a slow connection no
/// piece is finished for minutes although it works. What the phone really sends
/// or receives tells the difference.
class TransferWatch {
  static const Duration _interval = Duration(seconds: 2);

  /// Less than this in [stuckAfter] are only attempts to reach the other side.
  static const int _minimumBytes = 30 * 1024;
  static const Duration stuckAfter = Duration(seconds: 30);
  static const Duration giveUpAfter = Duration(minutes: 3);

  /// The limit while data moves but no piece is ever finished.
  static const Duration unconfirmedLimit = Duration(minutes: 15);

  /// What the phone has sent, or received, so far.
  final Future<int?> Function() movedBytes;

  /// Called when nothing moved for [stuckAfter], and again after each further one.
  final void Function() reconnect;

  /// Told how many bytes per second move, null if that is not known.
  final void Function(double? bytesPerSecond)? onRate;

  TransferWatch({required this.movedBytes, required this.reconnect, this.onRate});

  final List<(Duration, int)> _samples = []; // of the last [stuckAfter], oldest first
  Duration _now = Duration.zero;
  Duration _lastConfirmed = Duration.zero;
  Duration _lastMoved = Duration.zero;
  Duration _lastReconnect = Duration.zero;

  /// A piece is finished.
  void confirmed() => _lastConfirmed = _lastMoved = _now;

  /// Waits for [result]. Throws a [TimeoutException] if the transfer is stuck.
  Future<T> wait<T>(Future<T> result) async {
    final stuck = Completer<Never>()..future.ignore();
    movedBytes().then((total) => total == null ? null : _samples.insert(0, (Duration.zero, total))).ignore();
    final timer = Timer.periodic(_interval, (timer) async {
      _now = _interval * timer.tick;
      final total = await movedBytes().catchError((Object _) => null);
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
