import 'dart:async';
import 'dart:convert';
import 'dart:math';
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
import '../../../../core/streaming/streamed_file.dart';
import '../../../../core/telegram/vault_messages.dart';
import '../../../../core/transfers/resumable_transfer_manager.dart';
import '../../../../core/transfers/speed_meter.dart';
import '../../../../core/transfers/upload_journal.dart';
import '../../../../core/transfers/upload_source.dart';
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
    int singlePartLimit = 50 * 1024 * 1024,
    int partSize = 20 * 1024 * 1024,
  }) : this._(transferManager, resumableManager, backend ?? getTelegramBackend(), singlePartLimit, partSize);

  VaultStorageService._(
    this._transferManager,
    ResumableTransferManager? resumableManager,
    this._backend,
    this.singlePartLimit,
    this.partSize,
  ) : _resumableManager = resumableManager ??
            ResumableTransferManager(
              // TDLib fills the connection with one file at a time. More of them would
              // only mean more unfinished parts to repeat after an interruption.
              pool: LoadBalancedTransferPool(maxConcurrentWorkers: _backend.isNativeTdlib ? 2 : 4),
              circuitBreaker: CircuitBreaker(serviceName: "MTProtoVaultEngine"),
            );

  void resetCircuitBreaker() => _resumableManager.resetCircuitBreaker();

  /// Encrypts and uploads a file. With a [journal], an interrupted upload of the
  /// same file continues after its last finished part.
  Future<DriveItem> uploadFile({
    required UploadSource source,
    required enc.Key masterKey,
    UploadJournal? journal,
    String? folderId,
    String? userPhone,
  }) async {
    final fileName = source.name;
    final transferId = "tx_${DateTime.now().millisecondsSinceEpoch}_${fileName.hashCode}";
    final totalSize = source.length;
    final fileExt = fileName.contains('.') ? fileName.split('.').last : '';
    final chunkSize = totalSize <= singlePartLimit ? totalSize : partSize;

    _transferManager?.addTransfer(
      TransferItem(
        id: transferId,
        fileName: fileName,
        totalBytes: totalSize,
        type: TransferType.upload,
        status: TransferStatus.inProgress,
        stage: "Preparing",
        isEncrypted: true,
        createdAt: DateTime.now(),
      ),
    );

    try {
      final sha256 = await source.sha256();
      final journalKey = PendingUpload.keyFor(fileName, chunkSize, sha256);
      _transferManager?.removeResumable(journalKey);
      if (journal != null) _transferManager?.setResumeKey(transferId, journalKey);

      final totalChunks = (totalSize / chunkSize).ceil();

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
              localPath: source.path,
              startedAt: DateTime.now(),
            );
      await journal?.put(pending);

      final waiting = pending.completed.isEmpty
          ? "Encrypting"
          : "Resuming: ${pending.completed.length} of $totalChunks parts are already uploaded";
      _transferManager?.updateProgress(
        id: transferId,
        bytesTransferred: pending.completedBytes,
        progress: min(pending.progress, 0.99),
        speed: "",
        stage: waiting,
      );

      final keyBytes = Uint8List.fromList(masterKey.bytes);
      final chunkRecords = await _resumableManager.executeResumableUpload(
        totalBytes: totalSize,
        chunkSize: chunkSize,
        seal: (start, end) => source.seal(start, end, keyBytes),
        completed: pending.completed,
        onChunkDone: (completed) => journal?.put(pending.withCompleted(completed)),
        uploadFn: (index, part, onSent) => _backend.uploadChunk(
          part: part,
          fileName: fileName,
          uploadId: pending.uploadId,
          chunkIndex: index,
          totalChunks: totalChunks,
          totalSize: totalSize,
          userPhone: userPhone,
          onProgress: (sentBytes, partBytes) => onSent(partBytes > 0 ? sentBytes / partBytes : 0),
        ),
        onProgress: (now) {
          final link = _backend.link;
          final leaving = link.bytesPerSecond;
          _transferManager?.updateProgress(
            id: transferId,
            bytesTransferred: now.bytes,
            progress: now.fraction,
            // Over a slow connection it takes minutes until Telegram confirms the first piece
            speed: now.speed.isEmpty && leaving != null && now.stage == UploadStage.sending
                ? formatSpeed(leaving)
                : now.speed,
            stage: switch (now.stage) {
              UploadStage.encrypting => waiting,
              _ when !link.isConnected => "Waiting for a connection to Telegram",
              UploadStage.sending => "Uploading to Telegram",
              UploadStage.confirming => "Waiting for Telegram to confirm",
            },
          );
        },
      );

      await journal?.remove(journalKey);
      _transferManager?.completeTransfer(transferId);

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
        isEncrypted: true,
        sha256Checksum: sha256,
        uploadDate: DateTime.now(),
        telegramMessageId: primaryMessageId,
        chunks: chunkRecords,
      );

      return newItem;
    } catch (e) {
      _transferManager?.failTransfer(transferId, e);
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

  /// The parts of a file in order. Throws if one is missing, so that nobody gets
  /// a truncated file.
  static List<ChunkRecord> _partsOf(DriveItem item) {
    final parts = [
      ...?item.chunks,
      if ((item.chunks ?? const []).isEmpty && item.telegramMessageId != null)
        ChunkRecord(
          index: 0,
          telegramMessageId: item.telegramMessageId!,
          sha256Hash: "tg_verified",
          byteLength: item.size,
        ),
    ]..sort((a, b) => a.index.compareTo(b.index));
    if (parts.isEmpty) throw Exception("'${item.name}' has no data in Telegram.");
    for (int i = 0; i < parts.length; i++) {
      if (parts[i].index != i) {
        throw StateError("'${item.name}' is incomplete in Telegram: part ${i + 1} is missing or duplicated.");
      }
    }
    return parts;
  }

  static VaultMessageRef _messageOf(DriveItem item, ChunkRecord part, int partCount) => VaultMessageRef(
        messageId: part.telegramMessageId,
        chatId: part.chatId,
        fileName: item.storedName,
        partCount: partCount,
      );

  Future<Uint8List> Function(ChunkRecord) _downloader(
    DriveItem item,
    int partCount,
    String? userPhone,
    void Function(int part, double received) report,
  ) =>
      (chunk) async {
        final bytes = await _backend.downloadChunk(
          message: _messageOf(item, chunk, partCount),
          userPhone: userPhone,
          onProgress: (received, total) => report(chunk.index, total > 0 ? min(received / total, 1) : 0),
        );
        report(chunk.index, 1);
        return bytes;
      };

  /// Lists a download in the Transfer Center.
  String _addDownload(DriveItem item) {
    final id = "dl_${DateTime.now().microsecondsSinceEpoch}_${item.name.hashCode}";
    _transferManager?.addTransfer(TransferItem(
      id: id,
      fileName: item.name,
      totalBytes: item.size,
      type: TransferType.download,
      status: TransferStatus.inProgress,
      stage: "Downloading from Telegram",
      isEncrypted: item.isEncrypted,
      createdAt: DateTime.now(),
    ));
    return id;
  }

  void Function(double, String) _listProgress(DriveItem item, String id) =>
      (progress, speed) => _transferManager?.updateProgress(
            id: id,
            bytesTransferred: (item.size * progress).toInt(),
            progress: progress,
            speed: speed,
          );

  /// Forgets the transfers of the account that was logged in before.
  void clearTransfers() => _transferManager?.clear();

  /// Turns what is known about single parts, from 0 to 1, into the progress of the file.
  static void Function(int part, double received) _progressOf(
    List<ChunkRecord> parts,
    void Function(double progress, String speed) report,
  ) {
    final total = parts.fold<int>(0, (sum, p) => sum + p.byteLength);
    final received = <int, double>{};
    final meter = SpeedMeter()..averageOnly = false;
    final watch = Stopwatch()..start();
    return (part, share) {
      received[part] = share;
      final bytes = parts.fold<double>(0, (sum, p) => sum + p.byteLength * (received[p.index] ?? 0));
      // Decrypting and checking follow
      report(total == 0 ? 0 : min(bytes / total, 0.99), formatSpeed(meter.add(watch.elapsed, bytes.round())));
    };
  }

  bool get canStream => _backend.canStream;

  /// Opens a file for watching or listening while it downloads.
  Future<StreamedFile> openStream({
    required DriveItem item,
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    String? userPhone,
  }) {
    final parts = _partsOf(item);
    return StreamedFile.open(
      partLengths: [for (final p in parts) p.byteLength],
      openPart: (index) =>
          _backend.openPart(message: _messageOf(item, parts[index], parts.length), userPhone: userPhone),
      keys: [for (final key in [masterKey, ...fallbackKeys]) Uint8List.fromList(key.bytes)],
      isEncrypted: item.isEncrypted,
    );
  }

  /// Downloads and decrypts a file into memory. With [onProgress] it is not
  /// listed as a download, because the caller shows the progress.
  Future<Uint8List> downloadFile({
    required DriveItem item,
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    String? userPhone,
    void Function(double progress, String speed)? onProgress,
  }) async {
    final id = onProgress == null ? _addDownload(item) : "";
    final report = onProgress ?? _listProgress(item, id);
    try {
      final parts = _partsOf(item);
      final bytes = await _resumableManager.executeResumableDownload(
        chunkRecords: parts,
        masterKey: masterKey,
        fallbackKeys: fallbackKeys,
        isEncrypted: item.isEncrypted,
        downloadFn: _downloader(item, parts.length, userPhone, _progressOf(parts, report)),
      );
      _transferManager?.completeTransfer(id);
      return bytes;
    } catch (e) {
      _transferManager?.failTransfer(id, e);
      rethrow;
    }
  }

  /// Like [downloadFile], but delivers one part after the other.
  Stream<Uint8List> downloadParts({
    required DriveItem item,
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    String? userPhone,
  }) async* {
    final id = _addDownload(item);
    final report = _listProgress(item, id);
    try {
      final parts = _partsOf(item);
      yield* _resumableManager.downloadInOrder(
        chunkRecords: parts,
        masterKey: masterKey,
        fallbackKeys: fallbackKeys,
        isEncrypted: item.isEncrypted,
        downloadFn: _downloader(item, parts.length, userPhone, _progressOf(parts, report)),
      );
      _transferManager?.completeTransfer(id);
    } catch (e) {
      _transferManager?.failTransfer(id, e);
      rethrow;
    }
  }

  Future<VaultScan> scanVault({String? userPhone}) => _backend.scanVault(userPhone: userPhone);

  /// Of [candidates], the files that really are gone from Telegram.
  Future<List<DriveItem>> confirmDeleted(List<DriveItem> candidates, {String? userPhone}) async {
    final gone = <DriveItem>[];
    for (final item in candidates) {
      final exists = await _backend.messagesExist(
        messages: [
          for (final c in item.chunks!)
            VaultMessageRef(messageId: c.telegramMessageId, chatId: c.chatId, fileName: item.storedName),
        ],
        userPhone: userPhone,
      );
      if (!exists.contains(true)) gone.add(item);
    }
    return gone;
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
    if (!NetworkConfig.hasRelay) throw Exception(NetworkConfig.missingRelayMessage);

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
    if (!NetworkConfig.hasRelay) return false;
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

  /// Reads the newest file list in Telegram that [masterKey] opens. Throws if
  /// Telegram cannot be reached.
  Future<CloudList> readCloudList({
    required enc.Key masterKey,
    List<enc.Key> fallbackKeys = const [],
    String? userPhone,
  }) async {
    // Older app versions did not notice a mistyped passphrase and could put an
    // unreadable list on top of the good ones.
    for (int skip = 0; skip < 5; skip++) {
      final envelope = await _backend.fetchManifest(skip: skip, userPhone: userPhone);
      if (envelope == null) return skip == 0 ? const CloudList.none() : const CloudList.locked();
      for (final key in [masterKey, ...fallbackKeys]) {
        try {
          final manifest = SecureVaultManifest.importEncryptedManifest(envelopeBytes: envelope, masterKey: key);
          return CloudList.opened(manifest, isCurrent: skip == 0 && key == masterKey);
        } on SecurityException {
          continue;
        }
      }
    }
    return const CloudList.locked();
  }

  /// Whether a passphrase was already chosen for this vault, on any device.
  Future<bool> hasCloudList({String? userPhone}) async =>
      await _backend.fetchManifest(userPhone: userPhone) != null;
}

/// The file list found in Telegram.
class CloudList {
  final SecureVaultManifest? manifest;

  /// There are lists, but the passphrase opens none of them.
  final bool isLocked;

  /// False if a readable list should be written on top.
  final bool isCurrent;

  const CloudList.none()
      : manifest = null,
        isLocked = false,
        isCurrent = false;

  const CloudList.locked()
      : manifest = null,
        isLocked = true,
        isCurrent = false;

  const CloudList.opened(SecureVaultManifest this.manifest, {required this.isCurrent}) : isLocked = false;
}
