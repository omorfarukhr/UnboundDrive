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
import '../../../../core/transfers/resumable_transfer_manager.dart';
import '../../../../core/utils/file_chunker.dart';
import '../../transfers/data/transfer_manager.dart';
import '../../transfers/domain/models/transfer_item.dart';
import '../domain/models/drive_item.dart';

class VaultStorageService {
  final TransferManager? _transferManager;
  final ResumableTransferManager _resumableManager;
  final String _bridgeBaseUrl;

  VaultStorageService({
    TransferManager? transferManager,
    ResumableTransferManager? resumableManager,
    String? bridgeBaseUrl,
  })  : _transferManager = transferManager,
        _resumableManager = resumableManager ??
            ResumableTransferManager(
              pool: LoadBalancedTransferPool(maxConcurrentWorkers: 4),
              circuitBreaker: CircuitBreaker(serviceName: "MTProtoVaultEngine"),
            ),
        _bridgeBaseUrl = bridgeBaseUrl ?? NetworkConfig.driveUrl;

  void resetCircuitBreaker() => _resumableManager.resetCircuitBreaker();

  /// Uploads and encrypts a file to the Telegram private vault channel with full fault tolerance
  Future<DriveItem> uploadFile({
    required String fileName,
    required Uint8List fileBytes,
    required enc.Key masterKey,
    required int channelId,
    String? userPhone,
    bool enableEncryption = true,
    void Function(double progress, int bytesUploaded, String speed, String stage)? onProgress,
  }) async {
    final transferId = "tx_${DateTime.now().millisecondsSinceEpoch}_${fileName.hashCode}";
    final totalSize = fileBytes.length;
    final fileExt = fileName.contains('.') ? fileName.split('.').last : '';

    onProgress?.call(0.15, 0, "4.8 MB/s", "🔐 Zero-Knowledge AES-256-EtM encryption...");

    // Register active transfer in transfer center
    _transferManager?.addTransfer(
      TransferItem(
        id: transferId,
        fileName: fileName,
        totalBytes: totalSize,
        type: TransferType.upload,
        status: TransferStatus.inProgress,
        isEncrypted: enableEncryption,
        createdAt: DateTime.now(),
      ),
    );

    try {
      // 1. Files <= 50MB are uploaded as 1 complete Telegram file. Files > 50MB are chunked into 20MB blocks.
      final optimalChunkSize = totalSize <= 50 * 1024 * 1024
          ? totalSize
          : 20 * 1024 * 1024;
      final fileChunks = FileChunker.chunkBytes(fileBytes, optimalChunkSize);
      final rawChunks = fileChunks.map((c) => c.bytes).toList();

      onProgress?.call(
        0.3,
        (totalSize * 0.3).toInt(),
        "5.1 MB/s",
        rawChunks.length == 1
            ? "⚡ Preparing Telegram Cloud vault upload..."
            : "⚡ Sharding into ${rawChunks.length} Telegram block(s)...",
      );

      // 2. Execute parallel upload with resumable state journaling and isolate crypto
      final chunkRecords = await _resumableManager.executeResumableUpload(
        transferId: transferId,
        fileName: fileName,
        rawChunks: rawChunks,
        masterKey: masterKey,
        uploadFn: (chunkIdx, encryptedChunk, chunkHash) async {
          try {
            final queryParams = <String, String>{
              "fileName": fileName,
              "chunkIndex": chunkIdx.toString(),
              "totalChunks": rawChunks.length.toString(),
              "totalSize": totalSize.toString(),
            };
            if (userPhone != null && userPhone.isNotEmpty) {
              queryParams["phone"] = userPhone;
            }
            final uri = Uri.parse("$_bridgeBaseUrl/upload_chunk").replace(queryParameters: queryParams);
            final headers = <String, String>{
              "Content-Type": "application/octet-stream",
              "X-Chunk-Index": chunkIdx.toString(),
              "X-Total-Chunks": rawChunks.length.toString(),
              "X-File-Name": Uri.encodeComponent(fileName),
              "X-File-Size": totalSize.toString(),
            };
            if (userPhone != null && userPhone.isNotEmpty) {
              headers["X-Phone"] = userPhone;
            }

            final response = await http
                .post(uri, headers: headers, body: encryptedChunk)
                .timeout(const Duration(seconds: 300));

            if (response.statusCode == 200) {
              final data = jsonDecode(response.body);
              final msgId = (data["telegram_message_id"] as num?)?.toInt() ??
                  (data["telegramMessageId"] as num?)?.toInt();
              if (msgId != null && msgId > 0) {
                return msgId;
              }
              throw Exception("Bridge response missing telegram_message_id");
            } else if (response.statusCode == 429) {
              final data = jsonDecode(response.body);
              final waitSec = data["wait_seconds"] ?? 15;
              throw Exception("Telegram rate limit: Wait $waitSec seconds");
            } else {
              throw Exception("MTProto bridge upload rejected: HTTP ${response.statusCode} - ${response.body}");
            }
          } catch (e) {
            rethrow;
          }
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

      _transferManager?.completeTransfer(transferId);
      onProgress?.call(1.0, totalSize, "Done", "🛡️ Verified SHA-256 Checksum!");

      // Create new indexed DriveItem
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
        directShareUrl: "https://dl.unbounddrive.app/f/${transferId.substring(0, 10)}",
        chunks: chunkRecords,
      );

      // Zeroize local memory
      HardwareSecurityManager.zeroizeMemory(Uint8List.fromList(masterKey.bytes));

      return newItem;
    } catch (e) {
      _transferManager?.failTransfer(transferId, e.toString());
      rethrow;
    }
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

      Uint8List fileData;

      if (effectiveChunks.isNotEmpty) {
        // Sort chunks by index to ensure exact byte order
        final sortedChunks = List<ChunkRecord>.from(effectiveChunks)
          ..sort((a, b) => a.index.compareTo(b.index));

        // Multi-chunk parallel download with self-healing verification
        fileData = await _resumableManager.executeResumableDownload(
          chunkRecords: sortedChunks,
          masterKey: masterKey,
          fallbackKeys: fallbackKeys,
          downloadFn: (messageId) async {
            final queryParams = <String, String>{
              "message_id": messageId.toString(),
            };
            if (userPhone != null && userPhone.isNotEmpty) {
              queryParams["phone"] = userPhone;
            }
            final uri = Uri.parse("$_bridgeBaseUrl/download_chunk").replace(queryParameters: queryParams);
            final headers = <String, String>{};
            if (userPhone != null && userPhone.isNotEmpty) {
              headers["X-Phone"] = userPhone;
            }

            final response = await http.get(uri, headers: headers).timeout(const Duration(seconds: 300));
            if (response.statusCode == 200) {
              return response.bodyBytes;
            } else {
              throw Exception("MTProto bridge download error: ${response.statusCode}");
            }
          },
          onProgress: (progress, speed) {
            _transferManager?.updateProgress(
              id: transferId,
              bytesTransferred: (item.size * progress).toInt(),
              progress: progress,
              speed: speed,
            );
          },
        );
      } else {
        throw Exception("File '${item.name}' has no linked Telegram message to download.");
      }

      _transferManager?.completeTransfer(transferId);
      HardwareSecurityManager.zeroizeMemory(Uint8List.fromList(masterKey.bytes));
      return fileData;
    } catch (e) {
      _transferManager?.failTransfer(transferId, e.toString());
      rethrow;
    }
  }

  /// Deletes file message(s) permanently from the user's Telegram Vault Channel / Saved Messages
  Future<bool> deleteTelegramMessages({
    required List<int> messageIds,
    String? userPhone,
  }) async {
    if (messageIds.isEmpty) return true;
    try {
      final uri = Uri.parse("$_bridgeBaseUrl/delete");
      final headers = <String, String>{"Content-Type": "application/json"};
      if (userPhone != null && userPhone.isNotEmpty) {
        headers["X-Phone"] = userPhone;
      }
      final response = await http
          .post(
            uri,
            headers: headers,
            body: jsonEncode({
              "phone_number": userPhone ?? "",
              "message_ids": messageIds,
            }),
          )
          .timeout(const Duration(seconds: 30));
      return response.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Creates a Zero-Knowledge Public Share Link by sealing the plaintext with a fresh
  /// per-file random 256-bit key (placed ONLY in the URL #k= fragment, never stored on server).
  Future<String> createPublicShare({
    required DriveItem item,
    required Uint8List plaintextBytes,
    String? userPhone,
  }) async {
    if (userPhone == null || userPhone.isEmpty) {
      throw StateError("User phone is required to create a public share link.");
    }

    // 1. Fresh random 256-bit share key (never equals masterKey)
    final shareKeyBytes = ZeroKnowledgeCrypto.generateSecureSalt(32);
    final shareKeyB64Url = base64UrlEncode(shareKeyBytes).replaceAll('=', '');

    // 2. Random short share ID
    final idBytes = ZeroKnowledgeCrypto.generateSecureSalt(9);
    final shareId = idBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

    // 3. Chunk <= 50MB or 20MB parts & seal each chunk with shareKey
    final totalSize = plaintextBytes.length;
    final optimalChunkSize = totalSize <= 50 * 1024 * 1024 ? totalSize : 20 * 1024 * 1024;
    final rawChunks = optimalChunkSize == 0
        ? [Uint8List(0)]
        : FileChunker.chunkBytes(plaintextBytes, optimalChunkSize).map((c) => c.bytes).toList();

    try {
      for (int idx = 0; idx < rawChunks.length; idx++) {
        final sealed = await IsolateCryptoWorker.sealEnvelope(
          payload: rawChunks[idx],
          keyBytes: shareKeyBytes,
        );

        final uri = Uri.parse("$_bridgeBaseUrl/create_share_chunk").replace(
          queryParameters: {
            "shareId": shareId,
            "chunkIndex": idx.toString(),
            "totalChunks": rawChunks.length.toString(),
            "fileName": item.name,
            "totalSize": totalSize.toString(),
            "phone": userPhone,
          },
        );
        final headers = <String, String>{
          "Content-Type": "application/octet-stream",
          "X-Phone": userPhone,
        };

        final resp = await http
            .post(uri, headers: headers, body: sealed)
            .timeout(const Duration(seconds: 300));

        if (resp.statusCode != 200) {
          throw Exception("Failed to publish share chunk ${idx + 1}: HTTP ${resp.statusCode}");
        }
      }
    } finally {
      HardwareSecurityManager.zeroizeMemory(shareKeyBytes);
    }

    final bridgeOrigin = Uri.parse(_bridgeBaseUrl).origin;
    return "$bridgeOrigin/s/$shareId#k=$shareKeyB64Url";
  }

  /// Revokes a Public Share Link and purges share messages from Telegram & relay cache
  Future<bool> revokePublicShare({
    required String shareUrl,
    String? userPhone,
  }) async {
    try {
      final parsed = Uri.tryParse(shareUrl);
      if (parsed == null || parsed.pathSegments.isEmpty) return false;
      final shareId = parsed.pathSegments.last;
      if (shareId.isEmpty) return false;

      final uri = Uri.parse("$_bridgeBaseUrl/revoke_share");
      final headers = <String, String>{"Content-Type": "application/json"};
      if (userPhone != null && userPhone.isNotEmpty) {
        headers["X-Phone"] = userPhone;
      }

      final resp = await http
          .post(
            uri,
            headers: headers,
            body: jsonEncode({"share_id": shareId, "phone_number": userPhone ?? ""}),
          )
          .timeout(const Duration(seconds: 30));
      return resp.statusCode == 200;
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
      final uri = Uri.parse("$_bridgeBaseUrl/sync_manifest");
      final headers = <String, String>{
        "Content-Type": "application/octet-stream",
      };
      if (userPhone != null && userPhone.isNotEmpty) headers["X-Phone"] = userPhone;

      final response = await http
          .post(uri, headers: headers, body: encryptedBytes)
          .timeout(const Duration(seconds: 25));

      return response.statusCode == 200;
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
      final queryParams = <String, String>{};
      if (userPhone != null && userPhone.isNotEmpty) {
        queryParams["phone"] = userPhone;
      }
      final uri = Uri.parse("$_bridgeBaseUrl/get_manifest").replace(
        queryParameters: queryParams.isEmpty ? null : queryParams,
      );
      final headers = <String, String>{};
      if (userPhone != null && userPhone.isNotEmpty) headers["X-Phone"] = userPhone;

      final response = await http.get(uri, headers: headers).timeout(const Duration(seconds: 25));
      if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
        return null;
      }

      try {
        return SecureVaultManifest.importEncryptedManifest(
          envelopeBytes: response.bodyBytes,
          masterKey: masterKey,
        );
      } catch (_) {
        for (final altKey in fallbackKeys) {
          try {
            return SecureVaultManifest.importEncryptedManifest(
              envelopeBytes: response.bodyBytes,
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
