/// How fast a transfer is right now: what arrived during the last seconds, not
/// the average since the start, which hides that a connection got slow.
class SpeedMeter {
  static const Duration window = Duration(seconds: 5);

  final List<(Duration, int)> _samples = [];

  /// Without progress inside a part, a whole part arrives at once. Then only the
  /// average over all parts says something.
  bool averageOnly = true;

  /// [transferred] is the total so far. Returns bytes per second.
  double add(Duration now, int transferred) {
    // A part that failed starts again
    if (_samples.isNotEmpty && transferred < _samples.last.$2) _samples.clear();
    _samples.add((now, transferred));
    while (!averageOnly && _samples.length > 2 && now - _samples[1].$1 >= window) {
      _samples.removeAt(0);
    }
    final (since, before) = _samples.first;
    final elapsed = (now - since).inMilliseconds;
    return elapsed <= 0 ? 0 : (transferred - before) * 1000 / elapsed;
  }
}
