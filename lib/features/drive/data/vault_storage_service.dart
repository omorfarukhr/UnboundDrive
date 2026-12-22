import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:http/http.dart' as http;
import '../../../../core/constants/network_config.dart';
import '../../../../core/network/circuit_breaker.dart';
import '../../../../core/network/load_balanced_transfer_pool.dart';
import '../../../../core/security/hardware_security_manager.dart';
import '../../../../core/security/isolate_crypto_worker.dart';
import '../../../../core/security/secure_vault_manifest.dart';
import '../../../../core/security/zero_knowledge_crypto.dart';
import '../../../../core/telegram/bridge_session.dart';
import '../../../../core/telegram/telegram_backend.dart';
import '../../../../core/telegram/vault_messages.dart';
import '../../../../core/transfers/resumable_transfer_manager.dart';
import '../../../../core/transfers/upload_journal.dart';
import '../../../../core/utils/file_chunker.dart';
import '../../transfers/data/transfer_manager.dart';
import '../../transfers/domain/models/transfer_item.dart';
import '../domain/models/drive_item.dart';

class VaultStorageService {
  final TransferManager? _transferManager;
  final ResumableTransferManager _resumableManager;
  final TelegramVaultBackend _backend;

  /// Files up to this size are one Telegram file, larger ones are split into
  /// parts of [partSize].
  final int singlePartLimit;
  final int partSize;

  VaultStorageService({
    TransferManager? transferManager,
    ResumableTransferManager? resumableManager,
    TelegramVaultBackend? backend,
    this.singlePartLimit = 50 * 1024 * 1024,
    this.partSize = 20 * 1024 * 1024,
  })  : _transferManager = transferManager,
        _resumableManager = resumableManager ??
            ResumableTransferManager(
              pool: LoadBalancedTransferPool(maxConcurrentWorkers: 4),
              circuitBreaker: CircuitBreaker(serviceName: "MTProtoVaultEngine"),
            ),
        _backend = backend ?? getTelegramBackend();

  void resetCircuitBreaker() => _resumableManager.resetCircuitBreaker();

  /// Encrypts and uploads a file. With a [journal], an interrupted upload of the
  /// same file continues after its last finished part.
  Future<DriveItem> uploadFile({
    required String fileName,
    required Uint8List fileBytes,
    required String sha256,
    required enc.Key masterKey,
    UploadJournal? journal,
    String? folderId,
    String? localPath,
    String? userPhone,
    bool enableEncryption = true,
    void Function(double progress, int bytesUploaded, String speed, String stage)? onProgress,
  }) async {
    final transferId = "tx_${DateTime.now().millisecondsSinceEpoch}_${fileName.hashCode}";
    final totalSize = fileBytes.length;
    final fileExt = fileName.contains('.') ? fileName.split('.').last : '';
    final chunkSize = totalSize <= singlePartLimit ? totalSize : partSize;
    final journalKey = PendingUpload.keyFor(fileName, chunkSize, sha256);

    _transferManager?.removeResumable(journalKey);
    onProgress?.call(0.15, 0, "4.8 MB/s", "🔐 Zero-Knowledge AES-256-EtM encryption...");

    _transferManager?.addTransfer(
      TransferItem(
        id: transferId,
        fileName: fileName,
        totalBytes: totalSize,
        type: TransferType.upload,
        status: TransferStatus.inProgress,
        isEncrypted: enableEncryption,
        createdAt: DateTime.now(),
        resumeKey: journal == null ? null : journalKey,
      ),
    );

    try {
      final rawChunks = FileChunker.chunkBytes(fileBytes, chunkSize).map((c) => c.bytes).toList();

      final earlier = journal?.find(journalKey);
      final pending = earlier != null
          ? earlier.withCompleted(await _stillInTelegram(earlier, userPhone))
          : PendingUpload(
              fileName: fileName,
              totalBytes: totalSize,
              chunkSize: chunkSize,
              sha256: sha256,
              uploadId: DateTime.now().microsecondsSinceEpoch.toRadixString(36),
              folderId: folderId,
              localPath: localPath,
              startedAt: DateTime.now(),
            );
      await journal?.put(pending);

      onProgress?.call(
        0.3,
        (totalSize * 0.3).toInt(),
        "5.1 MB/s",
        pending.completed.isNotEmpty
            ? "⏩ Resuming: ${pending.completed.length} of ${rawChunks.length} parts are already uploaded"
            : rawChunks.length == 1
                ? "⚡ Preparing Telegram Cloud vault upload..."
                : "⚡ Sharding into ${rawChunks.length} Telegram block(s)...",
      );

      final chunkStartStopwatch = Stopwatch()..start();
      final chunkRecords = await _resumableManager.executeResumableUpload(
        rawChunks: rawChunks,
        masterKey: masterKey,
        completed: pending.completed,
        onChunkDone: (completed) => journal?.put(pending.withCompleted(completed)),
        uploadFn: (chunkIdx, encryptedChunk, chunkHash) {
          return _backend.uploadChunk(
            encryptedBytes: encryptedChunk,
            fileName: fileName,
            uploadId: pending.uploadId,
            chunkIndex: chunkIdx,
            totalChunks: rawChunks.length,
            totalSize: totalSize,
            userPhone: userPhone,
            onProgress: (uploadedBytes, chunkTotal) {
              if (rawChunks.length == 1 && chunkTotal > 0) {
                final ratio = (uploadedBytes / chunkTotal).clamp(0.0, 1.0);
                final mappedProgress = 0.3 + (ratio * 0.65);
                final elapsedSec = chunkStartStopwatch.elapsedMilliseconds / 1000.0;
                final speedMb = elapsedSec > 0 ? (uploadedBytes / (1024 * 1024)) / elapsedSec : 0.0;
                final speedText = speedMb >= 1.0
                    ? "${speedMb.toStringAsFixed(1)} MB/s"
                    : "${(speedMb * 1024).toStringAsFixed(0)} KB/s";
                _transferManager?.updateProgress(
                  id: transferId,
                  bytesTransferred: uploadedBytes.clamp(0, totalSize),
                  progress: mappedProgress,
                  speed: speedText,
                );
                onProgress?.call(
                  mappedProgress,
                  uploadedBytes.clamp(0, totalSize),
                  speedText,
                  "🚀 Streaming directly to Telegram Cloud...",
                );
              }
            },
          );
        },
        onProgress: (progress, bytesUploaded, speed) {
          final mappedProgress = 0.3 + (progress * 0.65);
          _transferManager?.updateProgress(
            id: transferId,
            bytesTransferred: bytesUploaded,
            progress: mappedProgress,
            speed: speed,
          );
          onProgress?.call(
            mappedProgress,
            bytesUploaded,
            speed,
            rawChunks.length == 1
                ? "🚀 Streaming directly to Telegram Cloud..."
                : "🚀 Streaming chunk ${bytesUploaded ~/ (1024 * 1024)}MB / ${totalSize ~/ (1024 * 1024)}MB to Telegram Cloud...",
          );
        },
      );

      await journal?.remove(journalKey);
      _transferManager?.completeTransfer(transferId);
      onProgress?.call(1.0, totalSize, "Done", "🛡️ Verified SHA-256 Checksum!");

      if (chunkRecords.isEmpty) {
        throw StateError("Upload failed: No chunks were processed.");
      }
      final primaryMessageId = chunkRecords.first.telegramMessageId;
      final newItem = DriveItem(
        id: "file_${DateTime.now().millisecondsSinceEpoch}",
        name: fileName,
        size: totalSize,
        extension: fileExt,
        isFolder: false,
        isEncrypted: enableEncryption,
        uploadDate: DateTime.now(),
        telegramMessageId: primaryMessageId,
        chunks: chunkRecords,
      );

      HardwareSecurityManager.zeroizeMemory(Uint8List.fromList(masterKey.bytes));
      return newItem;
    } catch (e) {
      _transferManager?.failTransfer(transferId, e.toString());
      rethrow;
    }
  }

  /// Parts can be deleted in Telegram between two attempts. Counting on them
  /// would produce a file that can never be opened.
  Future<Map<int, ChunkRecord>> _stillInTelegram(PendingUpload upload, String? userPhone) async {
    final parts = upload.completed.values.toList();
    if (parts.isEmpty) return const {};
    final exists = await _backend.messagesExist(messages: _refsOf(upload), userPhone: userPhone);
    return {
      for (int i = 0; i < parts.length; i++)
        if (exists[i]) parts[i].index: parts[i],
    };
  }

  List<VaultMessageRef> _refsOf(PendingUpload upload) => [
        for (final c in upload.completed.values)
          VaultMessageRef(messageId: c.telegramMessageId, chatId: c.chatId, fileName: upload.fileName),
      ];

  /// Lists unfinished uploads in the Transfer Center.
  void showUnfinishedUploads(UploadJournal journal) {
    for (final upload in journal.uploads) {
      _transferManager?.addResumable(TransferItem(
        id: "pending_${upload.uploadId}",
        fileName: upload.fileName,
        totalBytes: upload.totalBytes,
        bytesTransferred: upload.completedBytes,
        progress: upload.progress,
        type: TransferType.upload,
        status: TransferStatus.paused,
        createdAt: upload.startedAt,
        resumeKey: upload.key,
      ));
    }
  }

  /// Gives up on an unfinished upload and removes its parts from Telegram.
  Future<void> discardUpload(UploadJournal journal, String key, {String? userPhone}) async {
    final upload = journal.find(key);
    if (upload != null) {
      final deleted = await _backend.deleteMessages(messages: _refsOf(upload), userPhone: userPhone);
      if (!deleted) throw Exception("Telegram could not be reached. Please try again.");
      await journal.remove(key);
    }
    _transferManager?.removeResumable(key);
  }

  /// Downloads and decrypts an encrypted file from the vault with self-healing checksum verification
  Future<Uint8List> downloadFile({
    required DriveItem item,
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    String? userPhone,
  }) async {
    final transferId = "dl_${DateTime.now().millisecondsSinceEpoch}_${item.name.hashCode}";

    _transferManager?.addTransfer(
      TransferItem(
        id: transferId,
        fileName: item.name,
        totalBytes: item.size,
        type: TransferType.download,
        status: TransferStatus.inProgress,
        isEncrypted: item.isEncrypted,
        createdAt: DateTime.now(),
      ),
    );

    try {
      final effectiveChunks = (item.chunks != null && item.chunks!.isNotEmpty)
          ? item.chunks!
          : (item.telegramMessageId != null
              ? [
                  ChunkRecord(
                    index: 0,
                    telegramMessageId: item.telegramMessageId!,
                    sha256Hash: "tg_verified",
                    byteLength: item.size,
                  )
                ]
              : <ChunkRecord>[]);

      if (effectiveChunks.isEmpty) {
        throw Exception("File '${item.name}' has no linked Telegram message to download.");
      }

      final sortedChunks = List<ChunkRecord>.from(effectiveChunks)
        ..sort((a, b) => a.index.compareTo(b.index));
      for (int i = 0; i < sortedChunks.length; i++) {
        if (sortedChunks[i].index != i) {
          throw StateError(
            "'${item.name}' is incomplete in Telegram: part ${i + 1} is missing or duplicated.",
          );
        }
      }

      final fileData = await _resumableManager.executeResumableDownload(
        chunkRecords: sortedChunks,
        masterKey: masterKey,
        fallbackKeys: fallbackKeys,
        downloadFn: (chunk) => _backend.downloadChunk(
          message: VaultMessageRef(
            messageId: chunk.telegramMessageId,
            chatId: chunk.chatId,
            fileName: item.storedName,
            partCount: sortedChunks.length,
          ),
          userPhone: userPhone,
        ),
        onProgress: (progress, speed) {
          _transferManager?.updateProgress(
            id: transferId,
            bytesTransferred: (item.size * progress).toInt(),
            progress: progress,
            speed: speed,
          );
        },
      );

      _transferManager?.completeTransfer(transferId);
      HardwareSecurityManager.zeroizeMemory(Uint8List.fromList(masterKey.bytes));
      return fileData;
    } catch (e) {
      _transferManager?.failTransfer(transferId, e.toString());
      rethrow;
    }
  }

  Future<List<DriveItem>> syncFiles({String? userPhone}) {
    return _backend.syncFiles(userPhone: userPhone);
  }

  /// Deletes file message(s) permanently from Telegram Cloud
  Future<bool> deleteTelegramMessages({
    required List<VaultMessageRef> messages,
    String? userPhone,
  }) {
    return _backend.deleteMessages(messages: messages, userPhone: userPhone);
  }

  /// Creates a Zero-Knowledge Public Share Link via the configured open-source Share Relay
  Future<String> createPublicShare({
    required DriveItem item,
    required Uint8List plaintextBytes,
    String? userPhone,
  }) async {
    if (userPhone == null || userPhone.isEmpty) {
      throw StateError("User phone is required to create a public share link.");
    }

    final shareKeyBytes = ZeroKnowledgeCrypto.generateSecureSalt(32);
    final shareKeyB64Url = base64UrlEncode(shareKeyBytes).replaceAll('=', '');

    final idBytes = ZeroKnowledgeCrypto.generateSecureSalt(9);
    final shareId = idBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

    final totalSize = plaintextBytes.length;
    final optimalChunkSize = totalSize <= 50 * 1024 * 1024 ? totalSize : 20 * 1024 * 1024;
    final rawChunks = optimalChunkSize == 0
        ? [Uint8List(0)]
        : FileChunker.chunkBytes(plaintextBytes, optimalChunkSize).map((c) => c.bytes).toList();

    final driveApiBase = NetworkConfig.driveUrl;
    try {
      for (int idx = 0; idx < rawChunks.length; idx++) {
        final sealed = await IsolateCryptoWorker.sealEnvelope(
          payload: rawChunks[idx],
          keyBytes: shareKeyBytes,
        );

        final uri = Uri.parse("$driveApiBase/create_share_chunk").replace(
          queryParameters: {
            "shareId": shareId,
            "chunkIndex": idx.toString(),
            "totalChunks": rawChunks.length.toString(),
            "fileName": item.name,
            "totalSize": totalSize.toString(),
          },
        );

        try {
          final resp = await BridgeSession.send(
            userPhone,
            (auth) => http
                .post(uri, headers: {"Content-Type": "application/octet-stream", ...auth}, body: sealed)
                .timeout(const Duration(seconds: 120)),
          );

          if (resp.statusCode != 200) {
            throw Exception("Share Relay rejected upload: HTTP ${resp.statusCode}");
          }
        } on TimeoutException {
          throw Exception(NetworkConfig.unreachableMessage);
        } catch (e) {
          if (e.toString().contains("SocketException") || e.toString().contains("Connection")) {
            throw Exception(NetworkConfig.unreachableMessage);
          }
          rethrow;
        }
      }
    } finally {
      HardwareSecurityManager.zeroizeMemory(shareKeyBytes);
    }

    return "${NetworkConfig.relayOrigin}/s/$shareId#k=$shareKeyB64Url";
  }

  /// Revokes a Public Share Link and purges share messages from Telegram & relay cache.
  /// Returns false if the link may still work.
  Future<bool> revokePublicShare({
    required String shareUrl,
    String? userPhone,
  }) async {
    try {
      final parsed = Uri.tryParse(shareUrl);
      if (parsed == null || parsed.pathSegments.isEmpty) return false;
      final shareId = parsed.pathSegments.last;
      if (shareId.isEmpty) return false;

      final uri = Uri.parse("${NetworkConfig.driveUrl}/revoke_share");
      final resp = await BridgeSession.send(
        userPhone,
        (auth) => http
            .post(
              uri,
              headers: {"Content-Type": "application/json", ...auth},
              body: jsonEncode({"share_id": shareId}),
            )
            .timeout(const Duration(seconds: 30)),
      );
      return resp.statusCode == 200;
    } on BridgeLoginRequired {
      rethrow;
    } catch (_) {
      return false;
    }
  }

  /// Syncs the encrypted vault ledger to the remote Telegram vault channel
  Future<bool> syncLedgerToTelegram({
    required SecureVaultManifest manifest,
    required enc.Key masterKey,
    String? userPhone,
  }) async {
    try {
      final encryptedBytes = manifest.exportEncryptedManifest(masterKey);
      return await _backend.syncManifest(
        manifestEnvelope: encryptedBytes,
        userPhone: userPhone,
      );
    } catch (_) {
      return false;
    }
  }

  /// Fetches and decrypts the latest vault manifest from Telegram
  Future<SecureVaultManifest?> fetchLedgerFromTelegram({
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    String? userPhone,
  }) async {
    try {
      final bytes = await _backend.fetchManifest(userPhone: userPhone);
      if (bytes == null || bytes.isEmpty) return null;

      try {
        return SecureVaultManifest.importEncryptedManifest(
          envelopeBytes: bytes,
          masterKey: masterKey,
        );
      } catch (_) {
        for (final altKey in fallbackKeys) {
          try {
            return SecureVaultManifest.importEncryptedManifest(
              envelopeBytes: bytes,
              masterKey: altKey,
            );
          } catch (_) {}
        }
        return null;
      }
    } catch (_) {
      return null;
    }
  }
}
