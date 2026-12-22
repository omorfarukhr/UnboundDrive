import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import '../network/circuit_breaker.dart';
import '../network/load_balanced_transfer_pool.dart';
import '../security/isolate_crypto_worker.dart';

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
    required List<Uint8List> rawChunks,
    required enc.Key masterKey,
    required Future<UploadedMessage> Function(int chunkIndex, Uint8List encryptedData, String hash) uploadFn,
    Map<int, ChunkRecord> completed = const {},
    void Function(Map<int, ChunkRecord> completed)? onChunkDone,
    void Function(double progress, int bytesUploaded, String speed)? onProgress,
  }) async {
    final totalChunks = rawChunks.length;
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
    final missingChunks = missingIndices.map((idx) => rawChunks[idx]).toList();

    await _pool.processChunks<void>(
      chunks: missingChunks,
      task: (slotIndex, chunkBytes) async {
        final originalIndex = missingIndices[slotIndex];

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
          final elapsedSec = stopwatch.elapsedMilliseconds / 1000.0;
          final speedMb = elapsedSec > 0 ? ((completedBytes - resumedBytes) / (1024 * 1024)) / elapsedSec : 0.0;

          onProgress(
            done.length / totalChunks,
            completedBytes,
            "${speedMb.toStringAsFixed(1)} MB/s",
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

  /// Downloads chunks with self-healing verification: corrupt chunks are automatically re-fetched
  Future<Uint8List> executeResumableDownload({
    required List<ChunkRecord> chunkRecords,
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    required Future<Uint8List> Function(ChunkRecord chunk) downloadFn,
    void Function(double progress, String speed)? onProgress,
  }) async {
    final totalChunks = chunkRecords.length;
    final decryptedChunks = List<Uint8List?>.filled(totalChunks, null);
    final keyBytes = Uint8List.fromList(masterKey.bytes);
    final fallbackKeyBytesList = fallbackKeys.map((k) => Uint8List.fromList(k.bytes)).toList();
    final stopwatch = Stopwatch()..start();
    int completedCount = 0;

    // Parallel fetch with LoadBalancedTransferPool
    final dummyChunks = List<Uint8List>.generate(totalChunks, (_) => Uint8List(0));

    await _pool.processChunks<void>(
      chunks: dummyChunks,
      task: (index, _) async {
        final record = chunkRecords[index];
        int retries = 0;
        const maxRetries = 3;

        while (true) {
          try {
            // Fetch chunk from Telegram
            final encryptedBytes = await _circuitBreaker.execute(() => downloadFn(record));

            Uint8List plaintext;
            if (_isUbdEnvelope(encryptedBytes)) {
              Uint8List? decrypted;
              Object? lastCryptoErr;

              try {
                decrypted = await IsolateCryptoWorker.openEnvelope(
                  envelopeBytes: encryptedBytes,
                  keyBytes: keyBytes,
                );
              } catch (e) {
                lastCryptoErr = e;
              }

              if (decrypted == null && fallbackKeyBytesList.isNotEmpty) {
                for (final altKeyBytes in fallbackKeyBytesList) {
                  try {
                    decrypted = await IsolateCryptoWorker.openEnvelope(
                      envelopeBytes: encryptedBytes,
                      keyBytes: altKeyBytes,
                    );
                    break;
                  } catch (_) {}
                }
              }

              if (decrypted == null) {
                throw StateError(
                  "Decryption failed for chunk ${record.index} (${lastCryptoErr ?? 'Invalid key'}). "
                  "Please verify your Vault Passphrase.",
                );
              }
              plaintext = decrypted;
            } else {
              // Direct unencrypted Telegram file (uploaded outside UnboundDrive encryption)
              plaintext = encryptedBytes;
            }

            // Strictly verify SHA-256 only when record holds a real 64-char SHA-256 digest
            if (record.hasRealHash) {
              final calculatedHash = await IsolateCryptoWorker.computeSha256Checksum(plaintext);
              if (calculatedHash.toLowerCase() != record.sha256Hash.toLowerCase()) {
                throw StateError("SHA-256 integrity mismatch on chunk ${record.index}");
              }
            }

            decryptedChunks[index] = plaintext;
            completedCount++;

            if (onProgress != null) {
              final elapsedSec = stopwatch.elapsedMilliseconds / 1000.0;
              final speedMb = elapsedSec > 0 ? (completedCount * 2.0) / elapsedSec : 0.0;
              onProgress(completedCount / totalChunks, "${speedMb.toStringAsFixed(1)} MB/s");
            }
            break;
          } catch (e) {
            final errStr = e.toString();
            // Do not retry wrong-passphrase decryption errors on network
            if (errStr.contains("Decryption failed")) {
              rethrow;
            }
            retries++;
            if (retries >= maxRetries) {
              rethrow;
            }
            await Future.delayed(CircuitBreaker.calculateExponentialBackoff(retries));
          }
        }
      },
    );

    // Reassemble full file
    final builder = BytesBuilder(copy: false);
    for (int i = 0; i < totalChunks; i++) {
      final chunk = decryptedChunks[i];
      if (chunk == null) {
        throw StateError("Download failed: Missing chunk index $i");
      }
      builder.add(chunk);
    }

    return builder.toBytes();
  }
}
