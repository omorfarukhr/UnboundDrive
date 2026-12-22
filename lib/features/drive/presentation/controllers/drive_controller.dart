import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../../core/security/encrypted_vault_storage.dart';
import '../../../../core/security/hardware_security_manager.dart';
import '../../../../core/security/isolate_crypto_worker.dart';
import '../../../../core/security/secure_vault_manifest.dart';
import '../../../../core/telegram/vault_messages.dart';
import '../../../../core/transfers/resumable_transfer_manager.dart';
import '../../../../core/transfers/upload_journal.dart';
import '../../../../core/utils/thumbnail/thumbnail_helper.dart';
import '../../../transfers/data/active_upload_notifier.dart';
import '../../../transfers/data/transfer_manager.dart';
import '../../data/vault_storage_service.dart';
import '../../domain/models/drive_item.dart';

final vaultStorageServiceProvider = Provider<VaultStorageService>((ref) {
  final transferManager = ref.watch(transferManagerProvider.notifier);
  return VaultStorageService(transferManager: transferManager);
});

final driveControllerProvider = StateNotifierProvider<DriveController, List<DriveItem>>((ref) {
  final service = ref.watch(vaultStorageServiceProvider);
  final uploadNotifier = ref.watch(activeUploadProvider.notifier);
  return DriveController(service, uploadNotifier);
});

class DriveController extends StateNotifier<List<DriveItem>> {
  final VaultStorageService _storageService;
  final ActiveUploadNotifier _uploadNotifier;

  /// The phone number of the currently logged-in user. Used as the namespace
  /// key for all persistence operations so that different accounts never
  /// leak files into each other.
  String? _currentPhone;
  String? _sessionPassphrase;

  DriveController(this._storageService, this._uploadNotifier)
      : super(const []);

  // ---------------------------------------------------------------------------
  // Account lifecycle & Vault Passphrase
  // ---------------------------------------------------------------------------

  Future<String?> getSavedPassphrase([String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    if (_sessionPassphrase != null && _sessionPassphrase!.isNotEmpty) {
      return _sessionPassphrase;
    }
    final stored = await HardwareSecurityManager.getVaultPassphrase(effectivePhone);
    if (stored != null && stored.isNotEmpty) {
      _sessionPassphrase = stored;
    }
    return stored;
  }

  Future<void> setVaultPassphrase(String passphrase, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    _sessionPassphrase = passphrase;
    await HardwareSecurityManager.storeVaultPassphrase(effectivePhone, passphrase);
  }

  /// Called when a user logs in (or the app restores a session). Sets the
  /// phone-scoped namespace and loads ONLY that user's persisted files, then
  /// restores cloud manifest and syncs from Telegram.
  Future<void> loadAccountFiles(String? phone) async {
    _currentPhone = phone;
    _sessionPassphrase = await HardwareSecurityManager.getVaultPassphrase(phone);

    // Always start fresh for this account – never carry over another user's
    // in-memory state.
    state = const [];

    // 1. Load from phone-specific local cache
    await _loadPersistedItemsForPhone(phone);

    // 2. If passphrase is available, restore folders & encrypted metadata from Telegram manifest
    if (_sessionPassphrase != null && _sessionPassphrase!.isNotEmpty) {
      final masterKey = await _deriveMasterKey(_sessionPassphrase!, phone);
      final journal = await _openJournal(masterKey, phone);
      if (journal != null) _storageService.showUnfinishedUploads(journal);
      await restoreCloudManifest(_sessionPassphrase!, phone);
    }

    // 3. Sync from Telegram to pick up any files uploaded directly or from other devices
    await syncFromTelegram(phone);
  }

  Future<void> restoreCloudManifest(String passphrase, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    try {
      final masterKey = await _deriveMasterKey(passphrase, effectivePhone);
      final fallbacks = await _getLegacyFallbackKeys();
      final remoteManifest = await _storageService.fetchLedgerFromTelegram(
        masterKey: masterKey,
        fallbackKeys: fallbacks,
        userPhone: effectivePhone,
      );
      if (remoteManifest != null && remoteManifest.items.isNotEmpty) {
        final mergedMap = {for (final item in state) item.id: item};
        bool cloudIsBehind = false;
        for (final remoteItem in remoteManifest.items) {
          final existing = mergedMap[remoteItem.id];
          if (existing != null && existing.isNewerThan(remoteItem)) {
            cloudIsBehind = true; // changed here while the cloud copy could not be updated
          } else if (existing != null) {
            mergedMap[remoteItem.id] = remoteItem.copyWith(
              rawBytes: existing.rawBytes,
              thumbnailBytes: existing.thumbnailBytes ?? remoteItem.thumbnailBytes,
              previewText: existing.previewText ?? remoteItem.previewText,
            );
          } else {
            mergedMap[remoteItem.id] = remoteItem;
          }
        }
        state = mergedMap.values.toList();
        if (cloudIsBehind) {
          await _persistCurrentState(masterKey, effectivePhone);
        } else {
          await _persistLedgerCache(effectivePhone);
        }
      }
    } catch (_) {}
  }

  /// Called on pull-to-refresh or manual sync tap. Does NOT wipe state; instead
  /// merges Telegram cloud state into the existing in-memory items.
  Future<void> reloadPersistedItems([String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    final pass = await getSavedPassphrase(effectivePhone);
    if (pass != null && pass.isNotEmpty) {
      await restoreCloudManifest(pass, effectivePhone);
    }
    await syncFromTelegram(effectivePhone);
  }

  /// Called when the user logs out. Wipes in-memory state and session passphrase,
  /// while keeping phone-scoped local cache for faster re-login.
  Future<void> clearCache() async {
    _currentPhone = null;
    _sessionPassphrase = null;
    _journal = null;
    state = const [];
  }

  // ---------------------------------------------------------------------------
  // Persistence (phone-scoped)
  // ---------------------------------------------------------------------------

  /// Loads items from SharedPreferences using the phone-specific key ONLY.
  /// Never falls back to the generic key – that was the source of cross-account
  /// file leakage.
  Future<void> _loadPersistedItemsForPhone(String? phone) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      String? savedJsonStr;
      if (phone != null && phone.isNotEmpty) {
        savedJsonStr = prefs.getString("ubd_cached_vault_ledger_$phone");
      }
      // NOTE: We intentionally do NOT fall back to the generic key
      // "ubd_cached_vault_ledger" because that key is shared across all
      // accounts and causes cross-account file leakage.

      if (savedJsonStr != null && savedJsonStr.isNotEmpty) {
        final data = jsonDecode(savedJsonStr) as Map<String, dynamic>;
        final manifest = SecureVaultManifest.fromJson(data);
        if (manifest.items.isNotEmpty) {
          state = manifest.items;
        }
      }
    } catch (_) {}
  }

  /// Persists the current state to the phone-specific SharedPreferences key.
  Future<void> _persistLedgerCache([String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    if (effectivePhone == null || effectivePhone.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final manifest = SecureVaultManifest(
        lastUpdated: DateTime.now(),
        channelId: -100982736412,
        items: state,
      );
      final jsonStr = jsonEncode(manifest.toJson());
      // Save ONLY under the phone-specific key
      await prefs.setString("ubd_cached_vault_ledger_$effectivePhone", jsonStr);
    } catch (_) {}
  }

  Future<void> _persistCurrentState(enc.Key masterKey, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    try {
      await _persistLedgerCache(effectivePhone);
      final manifest = SecureVaultManifest(
        lastUpdated: DateTime.now(),
        channelId: -100982736412,
        items: state,
      );
      await EncryptedVaultStorage.persistLedger(
        ledgerJson: manifest.toJson(),
        masterKey: masterKey,
      );
      // Mirror lightweight encrypted manifest to Telegram Vault channel in background
      unawaited(_storageService.syncLedgerToTelegram(
        manifest: manifest,
        masterKey: masterKey,
        userPhone: effectivePhone,
      ));
    } catch (_) {
      // Non-blocking persistence
    }
  }

  Future<void> _persistWithActivePassphrase([String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    await _persistLedgerCache(effectivePhone);
    final pass = await getSavedPassphrase(effectivePhone);
    if (pass != null && pass.isNotEmpty) {
      final key = await _deriveMasterKey(pass, effectivePhone);
      await _persistCurrentState(key, effectivePhone);
    }
  }

  // ---------------------------------------------------------------------------
  // Key Derivation
  // ---------------------------------------------------------------------------

  /// Derives master key using deterministic per-account salt and unified Argon2id
  /// parameters across Android & Web.
  Future<enc.Key> _deriveMasterKey(String masterPassword, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    final salt = HardwareSecurityManager.getAccountSalt(effectivePhone);

    final keyBytes = await IsolateCryptoWorker.deriveKeyArgon2id(
      passphrase: masterPassword,
      salt: salt,
    );

    return enc.Key(keyBytes);
  }

  /// Derives optional legacy fallback keys only for files uploaded prior to the
  /// unified cross-device salt migration.
  Future<List<enc.Key>> _getLegacyFallbackKeys() async {
    final keys = <enc.Key>[];
    try {
      final hexSalt = await HardwareSecurityManager.getHardwareSalt();
      if (hexSalt != null && hexSalt.isNotEmpty) {
        final legacySalt = Uint8List.fromList([
          for (int i = 0; i < hexSalt.length; i += 2)
            int.parse(hexSalt.substring(i, i + 2), radix: 16)
        ]);
        const legacyPwd = "user_vault_secure_pwd";
        final kWeb = await IsolateCryptoWorker.deriveKeyArgon2id(
          passphrase: legacyPwd,
          salt: legacySalt,
          memoryCostKb: 512,
          timeCost: 1,
        );
        keys.add(enc.Key(kWeb));
        final kMobile = await IsolateCryptoWorker.deriveKeyArgon2id(
          passphrase: legacyPwd,
          salt: legacySalt,
          memoryCostKb: 16 * 1024,
          timeCost: 3,
        );
        keys.add(enc.Key(kMobile));
      }
    } catch (_) {}
    return keys;
  }

  /// Picks files from device storage, encrypts via isolate/web, and uploads with resumable chunking
  Future<void> pickAndUploadFiles({
    required String masterPassword,
    String? userPhone,
    String? targetFolderId,
  }) async {
    final result = await FilePicker.platform.pickFiles(
      allowMultiple: true,
      withData: true,
    );

    if (result == null || result.files.isEmpty) return;

    await setVaultPassphrase(masterPassword, userPhone);
    final masterKey = await _deriveMasterKey(masterPassword, userPhone);

    for (final file in result.files) {
      final bytes = await _readPickedFile(file);
      if (bytes == null) continue;
      await _uploadBytes(
        fileName: file.name,
        bytes: bytes,
        localPath: _pathOf(file),
        folderId: targetFolderId,
        masterKey: masterKey,
        userPhone: userPhone,
      );
    }
  }

  /// Picks photos or videos from gallery and uploads with resumable chunking
  Future<void> pickAndUploadMedia({
    required String masterPassword,
    String? userPhone,
    String? targetFolderId,
  }) async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.media,
      allowMultiple: false,
      withData: true,
    );
    if (result == null || result.files.isEmpty) return;
    final file = result.files.first;
    final bytes = await _readPickedFile(file);
    if (bytes == null) return;

    await setVaultPassphrase(masterPassword, userPhone);
    await _uploadBytes(
      fileName: file.name,
      bytes: bytes,
      localPath: _pathOf(file),
      folderId: targetFolderId,
      masterKey: await _deriveMasterKey(masterPassword, userPhone),
      userPhone: userPhone,
    );
  }

  // PlatformFile.path throws on the web
  static String? _pathOf(PlatformFile file) => kIsWeb ? null : file.path;

  /// Returns null if the file is empty or cannot be read.
  Future<Uint8List?> _readPickedFile(PlatformFile file) async {
    Uint8List bytes = file.bytes ?? Uint8List(0);

    // On web/streaming or desktop if bytes were not directly attached:
    if (bytes.isEmpty && file.readStream != null) {
      try {
        final builder = BytesBuilder();
        await for (final chunk in file.readStream!) {
          builder.add(chunk);
        }
        bytes = builder.toBytes();
      } catch (_) {}
    }

    final path = _pathOf(file);
    if (bytes.isEmpty && path != null) {
      try {
        bytes = await io.File(path).readAsBytes();
      } catch (_) {}
    }
    return bytes.isEmpty ? null : bytes;
  }

  Future<void> _uploadBytes({
    required String fileName,
    required Uint8List bytes,
    required enc.Key masterKey,
    String? localPath,
    String? folderId,
    String? userPhone,
  }) async {
    final ext = fileName.contains('.') ? fileName.split('.').last.toLowerCase() : '';

    _uploadNotifier.startUpload(fileName: fileName, totalBytes: bytes.length);

    Uint8List? thumbnailBytes;
    if (['mp4', 'webm', 'mov', 'mkv', 'avi', 'm4v'].contains(ext)) {
      _uploadNotifier.updateProgress(
        progress: 0.15,
        bytesTransferred: 0,
        speed: "Generating...",
        stage: "🎬 Extracting Real Video Thumbnail...",
      );
      try {
        thumbnailBytes = await ThumbnailHelper.generateVideoThumbnail(bytes, ext, filePath: localPath);
      } catch (_) {}
    } else if (['jpg', 'jpeg', 'png', 'webp', 'gif', 'heic'].contains(ext)) {
      thumbnailBytes = bytes;
    }

    String? previewText;
    if (['txt', 'md', 'json', 'csv', 'dart', 'py', 'html', 'js', 'xml', 'log'].contains(ext)) {
      try {
        previewText = utf8.decode(bytes);
      } catch (_) {}
    }

    final fileHash = await IsolateCryptoWorker.computeSha256Checksum(bytes);
    final uploadedItem = await _storageService.uploadFile(
      fileName: fileName,
      fileBytes: bytes,
      sha256: fileHash,
      masterKey: masterKey,
      journal: await _openJournal(masterKey, userPhone),
      folderId: folderId,
      localPath: localPath,
      userPhone: userPhone,
      onProgress: (progress, bytesUploaded, speed, stage) {
        _uploadNotifier.updateProgress(
          progress: progress,
          bytesTransferred: bytesUploaded,
          speed: speed,
          stage: stage,
        );
      },
    );

    final newItem = uploadedItem.copyWith(
      rawBytes: bytes,
      previewText: previewText,
      sha256Checksum: fileHash,
      parentFolderId: folderId,
      thumbnailBytes: thumbnailBytes,
    );

    state = [newItem, ...state];
    _uploadNotifier.completeUpload();

    // Persist immediately under the current user's phone key
    await _persistCurrentState(masterKey, userPhone);
  }

  // ---------------------------------------------------------------------------
  // Unfinished uploads
  // ---------------------------------------------------------------------------

  UploadJournal? _journal;
  String? _journalOwner;
  final Set<String> _resuming = {};

  Future<UploadJournal?> _openJournal(enc.Key masterKey, String? phone) async {
    final effectivePhone = phone ?? _currentPhone;
    if (effectivePhone == null || effectivePhone.isEmpty) return null;
    final owner = "$effectivePhone:${masterKey.base64}";
    if (_journal == null || _journalOwner != owner) {
      _journal = await UploadJournal.open(phone: effectivePhone, key: masterKey);
      _journalOwner = owner;
    }
    return _journal;
  }

  /// Continues an unfinished upload. If the file cannot be read again, for
  /// example in a browser, the user is asked to pick it once more.
  Future<void> resumeUpload(String key, {required String masterPassword, String? userPhone}) async {
    if (!_resuming.add(key)) return;
    try {
      resetCircuitBreaker(); // the user asked for a new attempt, do not make them wait
      final masterKey = await _deriveMasterKey(masterPassword, userPhone);
      final upload = (await _openJournal(masterKey, userPhone))?.find(key);
      if (upload == null) throw Exception("This upload is no longer known. Please upload the file again.");

      final bytes = await _readAgain(upload) ?? await _pickAgain(upload);
      if (bytes == null) return;
      await _uploadBytes(
        fileName: upload.fileName,
        bytes: bytes,
        localPath: upload.localPath,
        folderId: state.any((i) => i.id == upload.folderId) ? upload.folderId : null,
        masterKey: masterKey,
        userPhone: userPhone,
      );
    } finally {
      _resuming.remove(key);
    }
  }

  Future<bool> _isSameFile(PendingUpload upload, Uint8List bytes) async =>
      bytes.length == upload.totalBytes &&
      await IsolateCryptoWorker.computeSha256Checksum(bytes) == upload.sha256;

  Future<Uint8List?> _readAgain(PendingUpload upload) async {
    if (kIsWeb || upload.localPath == null) return null;
    try {
      final bytes = await io.File(upload.localPath!).readAsBytes();
      return await _isSameFile(upload, bytes) ? bytes : null;
    } catch (_) {
      return null;
    }
  }

  Future<Uint8List?> _pickAgain(PendingUpload upload) async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: "Choose '${upload.fileName}' again to continue",
      withData: true,
    );
    if (result == null || result.files.isEmpty) return null;
    final bytes = await _readPickedFile(result.files.first);
    if (bytes == null || !await _isSameFile(upload, bytes)) {
      throw Exception("This is not the same file as '${upload.fileName}', or it has changed since.");
    }
    return bytes;
  }

  Future<void> discardUpload(String key, {required String masterPassword, String? userPhone}) async {
    final masterKey = await _deriveMasterKey(masterPassword, userPhone);
    final journal = await _openJournal(masterKey, userPhone);
    if (journal != null) await _storageService.discardUpload(journal, key, userPhone: userPhone ?? _currentPhone);
  }

  // ---------------------------------------------------------------------------
  // Download
  // ---------------------------------------------------------------------------

  /// Downloads an item and verifies integrity
  Future<Uint8List> downloadItem(DriveItem item, {
    required String masterPassword,
    String? userPhone,
  }) async {
    if (item.rawBytes != null && item.rawBytes!.isNotEmpty) {
      return item.rawBytes!;
    }

    final effectivePhone = userPhone ?? _currentPhone;
    final masterKey = await _deriveMasterKey(masterPassword, effectivePhone);
    final fallbacks = await _getLegacyFallbackKeys();
    final downloadedBytes = await _storageService.downloadFile(
      item: item,
      masterKey: masterKey,
      fallbackKeys: fallbacks,
      userPhone: effectivePhone,
    );

    // Cache downloaded bytes into in-memory state so subsequent views don't re-download
    state = state.map((i) {
      if (i.id == item.id) {
        return i.copyWith(rawBytes: downloadedBytes);
      }
      return i;
    }).toList();

    return downloadedBytes;
  }

  void resetCircuitBreaker() => _storageService.resetCircuitBreaker();

  // ---------------------------------------------------------------------------
  // Folder / item management
  // ---------------------------------------------------------------------------

  /// Creates a new virtual folder
  Future<void> createFolder(String folderName, {String? parentFolderId}) async {
    final newFolder = DriveItem(
      id: "folder_${DateTime.now().millisecondsSinceEpoch}",
      name: folderName.trim(),
      size: 0,
      extension: "",
      isFolder: true,
      uploadDate: DateTime.now(),
      parentFolderId: parentFolderId,
    );
    state = [newFolder, ...state];
    await _persistWithActivePassphrase();
  }

  static final RegExp _forbiddenInNames = RegExp(r'[\\/:*?"<>|\x00-\x1f]');

  /// Returns what is wrong with a file or folder name, or null if it is fine.
  static String? nameProblem(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return "Enter a name.";
    if (trimmed.length > 200) return "The name is too long.";
    if (_forbiddenInNames.hasMatch(trimmed)) return 'A name cannot contain \\ / : * ? " < > |';
    return null;
  }

  Future<void> renameItem(String id, String newName) async {
    final problem = nameProblem(newName);
    if (problem != null) throw ArgumentError(problem);
    await _changeItem(id, (item) => item.renamed(newName.trim(), DateTime.now()));
  }

  /// Folders [id] can be moved into: not itself and nothing inside itself.
  List<DriveItem> moveTargets(String id) {
    final excluded = _withDescendants(id);
    return state.where((i) => i.isFolder && !excluded.contains(i.id)).toList();
  }

  /// Moves an item into a folder, or to the top level when [folderId] is null.
  Future<void> moveItem(String id, String? folderId) async {
    if (folderId != null && !moveTargets(id).any((f) => f.id == folderId)) {
      throw ArgumentError("This item cannot be moved there.");
    }
    await _changeItem(id, (item) => item.movedTo(folderId, DateTime.now()));
  }

  Future<void> _changeItem(String id, DriveItem Function(DriveItem item) change) async {
    state = [for (final item in state) item.id == id ? change(item) : item];
    await _persistWithActivePassphrase();
  }

  /// [id] and, for a folder, everything below it.
  Set<String> _withDescendants(String id) {
    final ids = <String>{id};
    int before;
    do {
      before = ids.length;
      ids.addAll(state.where((i) => ids.contains(i.parentFolderId)).map((i) => i.id));
    } while (ids.length > before);
    return ids;
  }

  /// Deletes an item from local state AND permanently from Telegram Cloud
  Future<void> deleteItem(String id, {String? userPhone}) async {
    final effectivePhone = userPhone ?? _currentPhone;
    final target = state.where((i) => i.id == id).firstOrNull;
    if (target == null) return;

    // Gather all items to remove (including children if deleting a folder)
    final toRemoveIds = _withDescendants(id);

    final itemsToDelete = state.where((i) => toRemoveIds.contains(i.id)).toList();
    final messages = <VaultMessageRef>[];
    for (final item in itemsToDelete) {
      if (item.isPublic && item.directShareUrl != null && item.directShareUrl!.isNotEmpty) {
        await _storageService.revokePublicShare(
          shareUrl: item.directShareUrl!,
          userPhone: effectivePhone,
        );
      }
      final chunks = item.chunks ?? const <ChunkRecord>[];
      if (chunks.isNotEmpty) {
        for (final c in chunks) {
          messages.add(VaultMessageRef(
            messageId: c.telegramMessageId,
            chatId: c.chatId,
            fileName: item.storedName,
          ));
        }
      } else if (item.telegramMessageId != null) {
        messages.add(VaultMessageRef(
          messageId: item.telegramMessageId!,
          chatId: null,
          fileName: item.storedName,
        ));
      }
    }

    if (messages.isNotEmpty) {
      final deleted = await _storageService.deleteTelegramMessages(
        messages: messages,
        userPhone: effectivePhone,
      );
      if (!deleted) throw Exception("Telegram could not be reached. Nothing was removed from the list.");
    }

    state = state.where((item) => !toRemoveIds.contains(item.id)).toList();
    await _persistWithActivePassphrase(effectivePhone);
  }

  /// Toggles Zero-Knowledge Public Share Link for a file
  Future<DriveItem> setPrivacy(
    String id,
    FilePrivacy privacy, {
    required String masterPassword,
    String? userPhone,
  }) async {
    final effectivePhone = userPhone ?? _currentPhone;
    final target = state.firstWhere((item) => item.id == id);

    if (privacy == FilePrivacy.publicWithLink) {
      // Ensure we have plaintext bytes to seal with the fresh per-file share key
      final plaintext = (target.rawBytes != null && target.rawBytes!.isNotEmpty)
          ? target.rawBytes!
          : await downloadItem(
              target,
              masterPassword: masterPassword,
              userPhone: effectivePhone,
            );

      final shareUrl = await _storageService.createPublicShare(
        item: target,
        plaintextBytes: plaintext,
        userPhone: effectivePhone,
      );

      final updated = target.copyWith(
        privacy: FilePrivacy.publicWithLink,
        isLinkActive: true,
        directShareUrl: shareUrl,
        modifiedAt: DateTime.now(),
      );
      state = state.map((i) => i.id == id ? updated : i).toList();
      await _persistWithActivePassphrase(effectivePhone);
      return updated;
    } else {
      if (target.directShareUrl != null && target.directShareUrl!.isNotEmpty) {
        final revoked = await _storageService.revokePublicShare(
          shareUrl: target.directShareUrl!,
          userPhone: effectivePhone,
        );
        // Showing "private" now would hide that the link still works
        if (!revoked) throw Exception("The public link could not be turned off. Please try again.");
      }
      final updated = target.copyWith(
        privacy: FilePrivacy.privateOnly,
        isLinkActive: false,
        directShareUrl: "",
        modifiedAt: DateTime.now(),
      );
      state = state.map((i) => i.id == id ? updated : i).toList();
      await _persistWithActivePassphrase(effectivePhone);
      return updated;
    }
  }

  // ---------------------------------------------------------------------------
  // Telegram sync
  // ---------------------------------------------------------------------------

  /// Syncs files uploaded directly to Telegram Cloud channel/Saved Messages
  Future<void> syncFromTelegram([String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    try {
      final syncedItems = await _storageService.syncFiles(userPhone: effectivePhone);
      if (syncedItems.isNotEmpty) {
        state = mergeSyncedItems(state, syncedItems);
        await _persistLedgerCache(effectivePhone);
      }
    } catch (_) {}
  }
}
