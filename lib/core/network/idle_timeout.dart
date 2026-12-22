import 'dart:async';

/// Gives up on something only when it stopped moving. A fixed limit would end
/// large uploads over a slow connection, again and again.
class IdleTimeout {
  final Duration limit;
  final Completer<Never> _idle = Completer();
  Timer? _timer;

  IdleTimeout(this.limit) {
    _idle.future.ignore();
  }

  /// Something moved: the time starts again.
  void touch() {
    _timer?.cancel();
    _timer = Timer(limit, () {
      if (!_idle.isCompleted) _idle.completeError(TimeoutException("No progress", limit));
    });
  }

  Future<T> wait<T>(Future<T> result) async {
    touch();
    try {
      return await Future.any([result, _idle.future]);
    } finally {
      _timer?.cancel();
    }
  }
}
