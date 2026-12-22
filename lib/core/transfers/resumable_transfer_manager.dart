import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import '../network/circuit_breaker.dart';
import '../network/load_balanced_transfer_pool.dart';
import '../security/isolate_crypto_worker.dart';
import '../security/zero_knowledge_crypto.dart';
import 'sealed_part.dart';
import 'speed_meter.dart';

/// Where Telegram stored an uploaded chunk
class UploadedMessage {
  final int messageId;
  final int? chatId;

  const UploadedMessage({required this.messageId, this.chatId});
}

/// Metadata for an individual uploaded chunk
class ChunkRecord {
  static final RegExp _sha256Hex = RegExp(r'^[a-fA-F0-9]{64}$');

  final int index;
  final int telegramMessageId;

  /// Chat holding the message. Message IDs repeat across chats, so without this
  /// the ID alone does not identify a message. Null in records saved by older
  /// versions.
  final int? chatId;
  final String sha256Hash;
  final int byteLength;

  const ChunkRecord({
    required this.index,
    required this.telegramMessageId,
    this.chatId,
    required this.sha256Hash,
    required this.byteLength,
  });

  /// True when [sha256Hash] was computed from the file during upload, rather
  /// than being a placeholder from a sync.
  bool get hasRealHash => _sha256Hex.hasMatch(sha256Hash);

  ChunkRecord withChatId(int? chatId) => ChunkRecord(
        index: index,
        telegramMessageId: telegramMessageId,
        chatId: chatId,
        sha256Hash: sha256Hash,
        byteLength: byteLength,
      );

  Map<String, dynamic> toJson() => {
        "index": index,
        "telegramMessageId": telegramMessageId,
        if (chatId != null) "chatId": chatId,
        "sha256Hash": sha256Hash,
        "byteLength": byteLength,
      };

  factory ChunkRecord.fromJson(Map<String, dynamic> json) => ChunkRecord(
        index: (json["index"] as num?)?.toInt() ?? 0,
        telegramMessageId: (json["telegramMessageId"] as num?)?.toInt() ??
            (json["telegram_message_id"] as num?)?.toInt() ??
            0,
        chatId: (json["chatId"] as num?)?.toInt(),
        sha256Hash: (json["sha256Hash"] as String?) ??
            (json["sha256_hash"] as String?) ??
            "tg_verified",
        byteLength: (json["byteLength"] as num?)?.toInt() ??
            (json["byte_length"] as num?)?.toInt() ??
            0,
      );
}

enum UploadStage { encrypting, sending, confirming }

class UploadProgress {
  /// From 0 to 1. It is 1 only once Telegram has confirmed every part.
  final double fraction;
  final int bytes;

  /// Empty while it is not known.
  final String speed;
  final UploadStage stage;

  const UploadProgress({required this.fraction, required this.bytes, required this.speed, required this.stage});
}

/// ResumableTransferManager
/// ----------------------------------------------------
/// Military-Grade Resilient File Transmission Controller
///
/// Features:
/// 1. Resumable by part: finished parts are not uploaded again (see UploadJournal).
/// 2. Isolated Crypto: Background isolate encryption avoids UI lag.
/// 3. SHA-256 Per-Chunk Integrity Verification (Self-Healing).
/// 4. Integrated Circuit Breaker & Adaptive Load-Balanced Pool.
class ResumableTransferManager {
  final LoadBalancedTransferPool _pool;
  final CircuitBreaker _circuitBreaker;

  ResumableTransferManager({
    LoadBalancedTransferPool? pool,
    CircuitBreaker? circuitBreaker,
  })  : _circuitBreaker = circuitBreaker ?? CircuitBreaker(serviceName: "ResumableEngine"),
        _pool = pool ?? LoadBalancedTransferPool();

  void resetCircuitBreaker() {
    _circuitBreaker.reset();
    _pool.circuitBreaker.reset();
  }

  /// Uploads the chunks that are not in [completed] yet. [onChunkDone] is called
  /// after each one, so the caller can remember it for a later resume.
  ///
  /// [uploadFn] reports with `onSent` how much of the part has arrived, from 0 to 1.
  Future<List<ChunkRecord>> executeResumableUpload({
    required int totalBytes,
    required int chunkSize,
    required Future<SealedPart> Function(int start, int end) seal,
    required Future<UploadedMessage> Function(int index, SealedPart part, void Function(double sent) onSent) uploadFn,
    Map<int, ChunkRecord> completed = const {},
    void Function(Map<int, ChunkRecord> completed)? onChunkDone,
    void Function(UploadProgress progress)? onProgress,
  }) async {
    final totalChunks = (totalBytes / chunkSize).ceil();
    int lengthOf(int index) => min(chunkSize, totalBytes - index * chunkSize);

    final done = {...completed};
    final missingIndices = [
      for (int i = 0; i < totalChunks; i++)
        if (!done.containsKey(i)) i,
    ];

    final sent = <int, double>{}; // parts on their way
    final meter = SpeedMeter();
    final stopwatch = Stopwatch()..start();
    void report() {
      final confirmed = done.values.fold<int>(0, (sum, c) => sum + c.byteLength);
      final underway = sent.entries.fold<double>(0, (sum, e) => sum + lengthOf(e.key) * e.value).round();
      final bytes = min(confirmed + underway, totalBytes);
      final isDone = done.length == totalChunks;
      final hasStarted = sent.isNotEmpty || done.length > completed.length;
      final speed = hasStarted ? meter.add(stopwatch.elapsed, bytes) : 0.0;
      final isKnown = !meter.averageOnly || done.length > completed.length;
      onProgress?.call(UploadProgress(
        // Only Telegram's confirmation makes it 100%
        fraction: isDone ? 1 : min(bytes / totalBytes, 0.99),
        bytes: bytes,
        speed: isKnown && bytes < totalBytes ? formatSpeed(speed) : "",
        stage: !hasStarted
            ? UploadStage.encrypting
            : bytes >= totalBytes && !isDone
                ? UploadStage.confirming
                : UploadStage.sending,
      ));
    }

    // Also while nothing arrives, or a stalled upload would keep showing its last speed
    final ticker = Timer.periodic(const Duration(milliseconds: 500), (_) => report());
    try {
      // Each worker reads its own part, so only a few parts are in memory at a time
      await _pool.processChunks<void>(
        chunks: List.filled(missingIndices.length, Uint8List(0)),
        task: (slotIndex, _) async {
          final index = missingIndices[slotIndex];
          final start = index * chunkSize;
          final part = await seal(start, start + lengthOf(index));
          try {
            sent[index] = 0;
            report(); // the speed counts from here, not from when encrypting began
            final uploaded = await _circuitBreaker.execute(() => uploadFn(index, part, (fraction) {
                  if (!sent.containsKey(index)) return; // a late report of a part that is done
                  if (fraction > 0 && fraction < 1) meter.averageOnly = false;
                  sent[index] = fraction.clamp(0.0, 1.0);
                }));
            done[index] = ChunkRecord(
              index: index,
              telegramMessageId: uploaded.messageId,
              chatId: uploaded.chatId,
              sha256Hash: part.sha256,
              byteLength: lengthOf(index),
            );
          } finally {
            sent.remove(index);
            await part.dispose();
          }
          onChunkDone?.call(Map.of(done));
          report();
        },
      );
    } finally {
      ticker.cancel();
    }

    return [
      for (int i = 0; i < totalChunks; i++)
        done[i] ?? (throw StateError("Upload failed: Missing chunk index $i after completion.")),
    ];
  }

  static bool _isUbdEnvelope(Uint8List bytes) {
    return bytes.length >= 52 &&
        bytes[0] == 0x55 && // 'U'
        bytes[1] == 0x42 && // 'B'
        bytes[2] == 0x44 && // 'D'
        bytes[3] == 0x31; // '1'
  }

  /// Fetches, decrypts and verifies one part. Tries again after network errors.
  Future<Uint8List> _fetchChunk(
    ChunkRecord record,
    List<Uint8List> keys,
    bool isEncrypted,
    Future<Uint8List> Function(ChunkRecord chunk) downloadFn,
  ) async {
    for (int attempt = 1;; attempt++) {
      try {
        final received = await _circuitBreaker.execute(() => downloadFn(record));
        final plaintext = await _open(received, record, keys, isEncrypted);
        if (record.hasRealHash) {
          final hash = await IsolateCryptoWorker.computeSha256Checksum(plaintext);
          if (hash.toLowerCase() != record.sha256Hash.toLowerCase()) {
            throw StateError("SHA-256 integrity mismatch on chunk ${record.index}");
          }
        }
        return plaintext;
      } on _CannotOpen {
        rethrow; // downloading it again would not help
      } catch (_) {
        if (attempt >= 3) rethrow;
        await Future<void>.delayed(CircuitBreaker.calculateExponentialBackoff(attempt));
      }
    }
  }

  static Future<Uint8List> _open(
    Uint8List received,
    ChunkRecord record,
    List<Uint8List> keys,
    bool isEncrypted,
  ) async {
    if (!_isUbdEnvelope(received)) {
      if (!isEncrypted) return received; // put into the channel with a normal Telegram app
      throw _CannotOpen(
        "This file should be encrypted but is not. It may have been replaced, so it is not opened.",
      );
    }
    for (final key in keys) {
      try {
        return await IsolateCryptoWorker.openEnvelope(envelopeBytes: received, keyBytes: key);
      } on SecurityException {
        continue;
      }
    }
    throw _CannotOpen("Decryption failed for chunk ${record.index}. Please verify your Vault Passphrase.");
  }

  /// Downloads all parts in parallel and joins them in memory.
  Future<Uint8List> executeResumableDownload({
    required List<ChunkRecord> chunkRecords,
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    bool isEncrypted = true,
    required Future<Uint8List> Function(ChunkRecord chunk) downloadFn,
    void Function(double progress, String speed)? onProgress,
  }) async {
    final keys = _keyBytes([masterKey, ...fallbackKeys]);
    final speed = _AverageSpeed();
    int finished = 0;
    final parts = await _pool.processChunks<Uint8List>(
      chunks: List.filled(chunkRecords.length, Uint8List(0)),
      task: (index, _) async {
        final part = await _fetchChunk(chunkRecords[index], keys, isEncrypted, downloadFn);
        finished++;
        onProgress?.call(finished / chunkRecords.length, speed.add(part.length));
        return part;
      },
    );
    final builder = BytesBuilder(copy: false);
    parts.forEach(builder.add);
    return builder.takeBytes();
  }

  /// Delivers the parts in order, one at a time, for files that do not fit in memory.
  Stream<Uint8List> downloadInOrder({
    required List<ChunkRecord> chunkRecords,
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    bool isEncrypted = true,
    required Future<Uint8List> Function(ChunkRecord chunk) downloadFn,
    void Function(double progress, String speed)? onProgress,
  }) async* {
    final keys = _keyBytes([masterKey, ...fallbackKeys]);
    final speed = _AverageSpeed();
    for (int i = 0; i < chunkRecords.length; i++) {
      final part = await _fetchChunk(chunkRecords[i], keys, isEncrypted, downloadFn);
      yield part;
      onProgress?.call((i + 1) / chunkRecords.length, speed.add(part.length));
    }
  }

  static List<Uint8List> _keyBytes(List<enc.Key> keys) => [for (final k in keys) Uint8List.fromList(k.bytes)];
}

/// The data arrived but cannot be opened.
class _CannotOpen extends StateError {
  _CannotOpen(super.message);

  @override
  String toString() => message;
}

class _AverageSpeed {
  final Stopwatch _watch = Stopwatch()..start();
  int _bytes = 0;

  String add(int bytes) {
    _bytes += bytes;
    final elapsed = _watch.elapsedMilliseconds;
    return elapsed == 0 ? "" : formatSpeed(_bytes * 1000 / elapsed);
  }
}

String formatSpeed(double bytesPerSecond) {
  final kb = bytesPerSecond / 1024;
  return kb >= 1024 ? "${(kb / 1024).toStringAsFixed(1)} MB/s" : "${kb.toStringAsFixed(0)} KB/s";
}
