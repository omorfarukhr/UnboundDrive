import 'dart:async';
import 'dart:typed_data';
import 'circuit_breaker.dart';

typedef ChunkWorkerFunction = Future<dynamic> Function(int chunkIndex, Uint8List chunkData);

/// Runs the parts of a transfer in parallel, up to [maxConcurrentWorkers] at once,
/// and tries each one three times.
class LoadBalancedTransferPool {
  final int maxConcurrentWorkers;
  final CircuitBreaker circuitBreaker;

  int _activeWorkers = 0;
  final List<Completer<void>> _waitQueue = [];

  LoadBalancedTransferPool({
    this.maxConcurrentWorkers = 4,
    CircuitBreaker? circuitBreaker,
  }) : circuitBreaker = circuitBreaker ?? CircuitBreaker(serviceName: "MTProtoPool");

  /// Processes chunks in parallel while respecting maximum concurrency limit
  Future<List<T>> processChunks<T>({
    required List<Uint8List> chunks,
    required Future<T> Function(int index, Uint8List chunkData) task,
    void Function(int completed, int total)? onProgress,
  }) async {
    final results = List<T?>.filled(chunks.length, null);
    int completedCount = 0;
    final List<Future<void>> runningFutures = [];
    bool hasFailed = false;

    for (int i = 0; i < chunks.length; i++) {
      final chunkIndex = i;
      final chunkData = chunks[i];

      // Wait until a slot in the worker pool opens up
      await _acquireWorkerSlot();
      if (hasFailed) {
        // The whole transfer fails anyway: report it now instead of trying every chunk
        _releaseWorkerSlot();
        break;
      }

      final workerFuture = () async {
        int attempts = 0;
        const maxRetries = 3;

        while (true) {
          try {
            final result = await circuitBreaker.execute(() => task(chunkIndex, chunkData));
            results[chunkIndex] = result;
            break;
          } catch (e) {
            attempts++;
            if (attempts >= maxRetries) {
              hasFailed = true;
              rethrow;
            }
            // Exponential backoff
            final delay = CircuitBreaker.calculateExponentialBackoff(attempts);
            await Future.delayed(delay);
          }
        }

        completedCount++;
        if (onProgress != null) {
          onProgress(completedCount, chunks.length);
        }
      }().whenComplete(() {
        _releaseWorkerSlot();
      });

      // Awaited below. Until then its error must not count as unhandled.
      runningFutures.add(workerFuture..ignore());
    }

    // Wait for all chunk workers to finalize
    await Future.wait(runningFutures);

    return results.cast<T>();
  }

  Future<void> _acquireWorkerSlot() async {
    while (_activeWorkers >= maxConcurrentWorkers) {
      final completer = Completer<void>();
      _waitQueue.add(completer);
      await completer.future;
    }
    _activeWorkers++;
  }

  void _releaseWorkerSlot() {
    _activeWorkers--;
    if (_waitQueue.isNotEmpty) {
      final nextWorker = _waitQueue.removeAt(0);
      nextWorker.complete();
    }
  }
}
