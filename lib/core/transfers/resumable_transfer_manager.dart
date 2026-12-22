import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import '../network/circuit_breaker.dart';
import '../network/load_balanced_transfer_pool.dart';
import '../security/isolate_crypto_worker.dart';
import '../security/zero_knowledge_crypto.dart';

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
  Future<List<ChunkRecord>> executeResumableUpload({
    required int totalChunks,
    required Future<Uint8List> Function(int index) readChunk,
    required enc.Key masterKey,
    required Future<UploadedMessage> Function(int chunkIndex, Uint8List encryptedData, String hash) uploadFn,
    Map<int, ChunkRecord> completed = const {},
    void Function(Map<int, ChunkRecord> completed)? onChunkDone,
    void Function(double progress, int bytesUploaded, String speed)? onProgress,
  }) async {
    final done = {...completed};
    final resumedBytes = done.values.fold<int>(0, (sum, c) => sum + c.byteLength);

    final keyBytes = Uint8List.fromList(masterKey.bytes);
    final stopwatch = Stopwatch()..start();

    final missingIndices = <int>[];
    for (int i = 0; i < totalChunks; i++) {
      if (!done.containsKey(i)) {
        missingIndices.add(i);
      }
    }

    // Process remaining chunks through the load-balanced worker pool
    // Each worker reads its own part, so only a few parts are in memory at a time
    await _pool.processChunks<void>(
      chunks: List.filled(missingIndices.length, Uint8List(0)),
      task: (slotIndex, _) async {
        final originalIndex = missingIndices[slotIndex];
        final chunkBytes = await readChunk(originalIndex);

        // Background isolate: Calculate SHA-256 hash & encrypt chunk
        final hash = await IsolateCryptoWorker.computeSha256Checksum(chunkBytes);
        final encryptedChunk = await IsolateCryptoWorker.sealEnvelope(
          payload: chunkBytes,
          keyBytes: keyBytes,
        );

        // Upload chunk to Telegram via network callback
        final uploaded = await _circuitBreaker.execute(() => uploadFn(
              originalIndex,
              encryptedChunk,
              hash,
            ));

        done[originalIndex] = ChunkRecord(
          index: originalIndex,
          telegramMessageId: uploaded.messageId,
          chatId: uploaded.chatId,
          sha256Hash: hash,
          byteLength: chunkBytes.length,
        );
        onChunkDone?.call(Map.of(done));

        // Compute real-time upload speed and progress
        if (onProgress != null) {
          final completedBytes = done.values.fold<int>(
            0,
            (sum, item) => sum + item.byteLength,
          );
          onProgress(
            done.length / totalChunks,
            completedBytes,
            formatSpeed(completedBytes - resumedBytes, stopwatch.elapsed),
          );
        }
      },
    );

    // Return ordered list of all chunks
    final result = <ChunkRecord>[];
    for (int i = 0; i < totalChunks; i++) {
      final chunk = done[i];
      if (chunk == null) {
        throw StateError("Upload failed: Missing chunk index $i after completion.");
      }
      result.add(chunk);
    }

    return result;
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
    final speed = _SpeedMeter();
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
    final speed = _SpeedMeter();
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

class _SpeedMeter {
  final Stopwatch _watch = Stopwatch()..start();
  int _bytes = 0;

  String add(int bytes) {
    _bytes += bytes;
    return formatSpeed(_bytes, _watch.elapsed);
  }
}

String formatSpeed(int bytes, Duration elapsed) {
  if (elapsed.inMilliseconds == 0) return "";
  final mbPerSecond = bytes / (1024 * 1024) / (elapsed.inMilliseconds / 1000);
  return mbPerSecond >= 1
      ? "${mbPerSecond.toStringAsFixed(1)} MB/s"
      : "${(mbPerSecond * 1024).toStringAsFixed(0)} KB/s";
}
