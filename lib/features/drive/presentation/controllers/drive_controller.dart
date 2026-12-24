import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../../core/platform/file_saver.dart';
import '../../../../core/security/hardware_security_manager.dart';
import '../../../../core/security/isolate_crypto_worker.dart';
import '../../../../core/security/secure_vault_manifest.dart';
import '../../../../core/telegram/bridge_session.dart';
import '../../../../core/streaming/streamed_file.dart';
import '../../../../core/telegram/vault_messages.dart';
import '../../../../core/transfers/resumable_transfer_manager.dart';
import '../../../../core/transfers/upload_journal.dart';
import '../../../../core/transfers/upload_source.dart';
import '../../../../core/utils/thumbnail/thumbnail_helper.dart';
import '../../../transfers/data/transfer_manager.dart';
import '../../data/vault_storage_service.dart';
import '../../domain/models/drive_item.dart';

final vaultStorageServiceProvider = Provider<VaultStorageService>((ref) {
  final transferManager = ref.watch(transferManagerProvider.notifier);
  return VaultStorageService(transferManager: transferManager);
});

final driveControllerProvider = StateNotifierProvider<DriveController, List<DriveItem>>((ref) {
  final service = ref.watch(vaultStorageServiceProvider);
  return DriveController(service);
});

enum _CloudMerge { upToDate, cloudIsBehind, locked }

class DriveController extends StateNotifier<List<DriveItem>> {
  final VaultStorageService _storageService;

  /// The phone number of the currently logged-in user. Used as the namespace
  /// key for all persistence operations so that different accounts never
  /// leak files into each other.
  String? _currentPhone;
  String? _sessionPassphrase;

  /// Deleted files and folders, so other devices do not bring them back.
  Map<String, DateTime> _deleted = {};

  DriveController(this._storageService) : super(const []);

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

  /// Whether nobody has chosen a passphrase for this vault yet. Throws if
  /// Telegram cannot be reached.
  Future<bool> isNewVault([String? phone]) async {
    // Older versions could fail to save the list, but their files are there
    if (state.any((i) => !i.isFolder && i.isEncrypted)) return false;
    return !await _storageService.hasCloudList(userPhone: phone ?? _currentPhone);
  }

  /// Whether [passphrase] is the one this vault was encrypted with. Files
  /// uploaded with any other could not be opened together with the rest.
  Future<bool> opensVault(String passphrase, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    final list = await _storageService.readCloudList(
      masterKey: await _deriveMasterKey(passphrase, effectivePhone),
      userPhone: effectivePhone,
    );
    return !list.isLocked;
  }

  /// Stores a passphrase that was checked with [opensVault].
  Future<void> setVaultPassphrase(String passphrase, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    _sessionPassphrase = passphrase;
    await HardwareSecurityManager.storeVaultPassphrase(effectivePhone, passphrase);
  }

  /// Called when a user logs in (or the app restores a session). Sets the
  /// phone-scoped namespace and loads ONLY that user's persisted files, then
  /// restores cloud manifest and syncs from Telegram. Throws if Telegram cannot
  /// be reached; the saved list is shown in that case.
  Future<void> loadAccountFiles(String? phone) async {
    _currentPhone = phone;
    _sessionPassphrase = await HardwareSecurityManager.getVaultPassphrase(phone);

    // Always start fresh for this account – never carry over another user's
    // in-memory state.
    state = const [];
    _deleted = {};
    _storageService.clearTransfers();

    // 1. Load from phone-specific local cache
    await _loadPersistedItemsForPhone(phone);

    unawaited(_shrinkOldThumbnails());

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

  /// Takes over the folders, names and deletions other devices saved.
  Future<void> restoreCloudManifest(String passphrase, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    final masterKey = await _deriveMasterKey(passphrase, effectivePhone);
    final result = await _mergeCloudList(masterKey, effectivePhone);
    if (result == _CloudMerge.locked) {
      await forgetPassphrase(effectivePhone);
      return;
    }
    if (effectivePhone != _currentPhone) return;
    _persistLedgerCache(effectivePhone);
    if (result == _CloudMerge.cloudIsBehind) _saveListToCloud(masterKey, effectivePhone);
  }

  Future<_CloudMerge> _mergeCloudList(enc.Key masterKey, String? phone) async {
    final cloud = await _storageService.readCloudList(
      masterKey: masterKey,
      fallbackKeys: await _getLegacyFallbackKeys(),
      userPhone: phone,
    );
    // The user switched accounts meanwhile: this list belongs to someone else
    if (!mounted || phone != _currentPhone) return _CloudMerge.upToDate;
    if (cloud.isLocked) return _CloudMerge.locked;
    final manifest = cloud.manifest;
    if (manifest == null) return state.isEmpty ? _CloudMerge.upToDate : _CloudMerge.cloudIsBehind;

    bool isBehind = !cloud.isCurrent || _deleted.keys.any((id) => !manifest.deleted.containsKey(id));
    for (final entry in manifest.deleted.entries) {
      final known = _deleted[entry.key];
      if (known == null || entry.value.isAfter(known)) _deleted[entry.key] = entry.value;
    }

    final cloudItems = {for (final item in manifest.items) item.id: item};
    final merged = <DriveItem>[];
    for (final item in state) {
      final fromCloud = cloudItems.remove(item.id);
      if (fromCloud == null || item.isNewerThan(fromCloud)) {
        merged.add(item);
        isBehind = true;
      } else {
        merged.add(fromCloud.copyWith(
          rawBytes: item.rawBytes,
          thumbnailBytes: item.thumbnailBytes,
          previewText: item.previewText,
        ));
      }
    }
    merged.addAll(cloudItems.values);
    state = merged.where((i) => !_isDeleted(i)).toList();
    return isBehind ? _CloudMerge.cloudIsBehind : _CloudMerge.upToDate;
  }

  /// A change made after the deletion, on another device, keeps the item.
  bool _isDeleted(DriveItem item) {
    final at = _deleted[item.id];
    return at != null && !(item.modifiedAt?.isAfter(at) ?? false);
  }

  /// Removes the saved passphrase from this device. It has to be entered again.
  Future<void> forgetPassphrase(String? phone) async {
    _sessionPassphrase = null;
    await HardwareSecurityManager.clearVaultPassphrase(phone);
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
    _deleted = {};
    state = const [];
    _storageService.clearTransfers();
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
        final isReadable = savedJsonStr.startsWith("{"); // saved by an older version
        final json = isReadable
            ? savedJsonStr
            : utf8.decode(await IsolateCryptoWorker.openEnvelope(
                envelopeBytes: base64Decode(savedJsonStr),
                keyBytes: await HardwareSecurityManager.deviceKey(),
              ));
        if (phone != _currentPhone) return;
        final data = jsonDecode(json) as Map<String, dynamic>;
        final manifest = SecureVaultManifest.fromJson(data);
        _deleted = {...manifest.deleted};
        state = manifest.items;
        if (isReadable) _persistLedgerCache(phone);
      }
    } catch (_) {}
  }

  /// Older versions kept whole photos as thumbnails, which made the list huge.
  Future<void> _shrinkOldThumbnails() async {
    final phone = _currentPhone;
    bool changed = false;
    for (final item in [...state]) {
      final old = item.thumbnailBytes;
      if (old == null || old.length < 200 * 1024) continue;
      final small = await ThumbnailHelper.imageThumbnail(old);
      if (!mounted || phone != _currentPhone) return;
      if (small == null || small.length >= old.length) continue;
      state = [for (final i in state) i.id == item.id ? i.copyWith(thumbnailBytes: small) : i];
      changed = true;
    }
    if (changed) _persistLedgerCache(phone);
  }

  /// Persists the current state to the phone-specific SharedPreferences key.
  /// Nothing waits for it: encrypting a long list takes a moment.
  void _persistLedgerCache([String? phone]) => cacheWritten = cacheWritten.then((_) async {
        // Writes are queued, or an older list could be written last
        final owner = phone ?? _currentPhone;
        if (!mounted || owner == null || owner.isEmpty || owner != _currentPhone) return;
        try {
          final list = _currentList();
          final thumbnails = state.fold<int>(0, (sum, i) => sum + (i.thumbnailBytes?.length ?? 0));
          final json = jsonEncode(list.toJson(
            includeThumbnails: !kIsWeb || thumbnails < 2 * 1024 * 1024, // browsers allow about 5 MB
          ));
          final envelope = await IsolateCryptoWorker.sealEnvelope(
            payload: utf8.encode(json),
            keyBytes: await HardwareSecurityManager.deviceKey(),
          );
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString("ubd_cached_vault_ledger_$owner", base64Encode(envelope));
        } catch (_) {
          // Only a cache: Telegram has the list as well
        }
      });

  @visibleForTesting
  Future<void> cacheWritten = Future.value();

  SecureVaultManifest _currentList() {
    final expiry = DateTime.now().subtract(const Duration(days: 180));
    _deleted.removeWhere((_, at) => at.isBefore(expiry));
    return SecureVaultManifest(
      lastUpdated: DateTime.now(),
      channelId: -100982736412,
      items: state,
      deleted: _deleted,
    );
  }

  Future<void> _persistCurrentState(enc.Key masterKey, [String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    _persistLedgerCache(effectivePhone);
    _saveListToCloud(masterKey, effectivePhone);
  }

  bool _listChanged = false;
  Future<void>? _listUpload;

  /// Uploads the list in the background. Only one upload runs at a time, or an
  /// older list could arrive last and count as the newest.
  void _saveListToCloud(enc.Key masterKey, String? phone) {
    _listChanged = true;
    _listUpload ??= _uploadList(masterKey, phone).whenComplete(() => _listUpload = null);
  }

  Future<void> _uploadList(enc.Key masterKey, String? phone) async {
    try {
      while (_listChanged && phone == _currentPhone) {
        _listChanged = false;
        // Another device may have saved something since. Never overwrite it, and
        // never write next to lists that this passphrase cannot open.
        if (await _mergeCloudList(masterKey, phone) == _CloudMerge.locked) {
          await forgetPassphrase(phone);
          return;
        }
        _persistLedgerCache(phone);
        final sent = await _storageService.syncLedgerToTelegram(
          manifest: _currentList(),
          masterKey: masterKey,
          userPhone: phone,
        );
        if (!sent) return;
      }
    } catch (_) {
      // Offline. The next refresh notices that the cloud is behind.
    }
  }

  Future<void> _persistWithActivePassphrase([String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    _persistLedgerCache(effectivePhone);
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
      withData: kIsWeb, // elsewhere the file is read piece by piece
      allowCompression: false,
      compressionQuality: 0,
    );

    if (result == null || result.files.isEmpty) return;

    await setVaultPassphrase(masterPassword, userPhone);
    final masterKey = await _deriveMasterKey(masterPassword, userPhone);

    final failed = <String>[];
    Object? firstError;
    for (final file in result.files) {
      try {
        await uploadSource(
          await _sourceOf(file),
          folderId: targetFolderId,
          masterKey: masterKey,
          userPhone: userPhone,
        );
      } on BridgeLoginRequired {
        rethrow; // the others would fail the same way
      } catch (e) {
        failed.add(file.name);
        firstError ??= e;
      }
    }
    if (!kIsWeb && (_journal?.uploads.isEmpty ?? true)) {
      // The picker leaves readable copies in the cache. Unfinished uploads need them.
      try {
        await FilePicker.platform.clearTemporaryFiles();
      } catch (_) {}
    }
    if (failed.isNotEmpty) {
      throw Exception("${failed.length} of ${result.files.length} not uploaded: ${failed.join(", ")} ($firstError)");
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
      withData: kIsWeb, // elsewhere the file is read piece by piece
      allowCompression: false,
      compressionQuality: 0,
    );
    if (result == null || result.files.isEmpty) return;
    await setVaultPassphrase(masterPassword, userPhone);
    await uploadSource(
      await _sourceOf(result.files.first),
      folderId: targetFolderId,
      masterKey: await _deriveMasterKey(masterPassword, userPhone),
      userPhone: userPhone,
    );
  }

  Future<UploadSource> _sourceOf(PlatformFile file) async {
    final source = kIsWeb
        ? MemorySource(name: file.name, bytes: file.bytes ?? Uint8List(0))
        : await FileSource.open(file.path!, name: file.name);
    if (source.length == 0) throw Exception("the file is empty");
    return source;
  }

  static const int _maxPictureForThumbnail = 60 * 1024 * 1024;
  static const int _maxTextPreview = 100 * 1024;

  /// Encrypts and uploads one file and adds it to the list.
  Future<DriveItem> uploadSource(
    UploadSource source, {
    required enc.Key masterKey,
    String? folderId,
    String? userPhone,
  }) async {
    final account = _currentPhone;
    // Made while the file is on its way, so the upload starts and shows at once
    final previews = _previewsOf(source);
    final uploadedItem = await _storageService.uploadFile(
      source: source,
      masterKey: masterKey,
      journal: await _openJournal(masterKey, userPhone),
      folderId: folderId,
      userPhone: userPhone,
    );
    final (thumbnailBytes, previewText) = await previews;
    // Someone else may have logged in. The file belongs to the other account.
    if (_currentPhone != account) throw Exception("This account is logged out.");

    final newItem = uploadedItem.copyWith(
      previewText: previewText,
      parentFolderId: folderId,
      thumbnailBytes: thumbnailBytes,
    );

    state = [newItem, ...state];

    // Persist immediately under the current user's phone key
    await _persistCurrentState(masterKey, userPhone);
    return newItem;
  }

  /// A small picture and the text of a file, if it has any. Never throws,
  /// because a file is worth uploading without them.
  Future<(Uint8List?, String?)> _previewsOf(UploadSource source) async {
    final ext = source.name.contains('.') ? source.name.split('.').last.toLowerCase() : '';
    try {
      if (['mp4', 'webm', 'mov', 'mkv', 'avi', 'm4v'].contains(ext)) {
        final bytes = source is MemorySource ? source.bytes : Uint8List(0);
        return (await ThumbnailHelper.generateVideoThumbnail(bytes, ext, filePath: source.path), null);
      } else if (['jpg', 'jpeg', 'png', 'webp', 'gif', 'heic'].contains(ext) &&
          source.length <= _maxPictureForThumbnail) {
        return (await ThumbnailHelper.imageThumbnail(await source.read(0, source.length)), null);
      } else if (['txt', 'md', 'json', 'csv', 'dart', 'py', 'html', 'js', 'xml', 'log'].contains(ext) &&
          source.length <= _maxTextPreview) {
        return (null, utf8.decode(await source.read(0, source.length)));
      }
    } catch (_) {
      // For example text that is not UTF-8. It can still be opened after downloading.
    }
    return (null, null);
  }

  /// Uploads a file of the camera backup into a top-level folder.
  Future<void> backUp(
    UploadSource source, {
    required String folderName,
    required String passphrase,
    String? userPhone,
  }) async {
    DriveItem? folder() => state
        .where((i) => i.isFolder && i.name == folderName && i.parentFolderId == null)
        .firstOrNull;
    if (folder() == null) await createFolder(folderName);
    await uploadSource(
      source,
      masterKey: await _deriveMasterKey(passphrase, userPhone),
      folderId: folder()?.id,
      userPhone: userPhone,
    );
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

      final source = await _readAgain(upload) ?? await _pickAgain(upload);
      if (source == null) return;
      await uploadSource(
        source,
        folderId: state.any((i) => i.id == upload.folderId) ? upload.folderId : null,
        masterKey: masterKey,
        userPhone: userPhone,
      );
    } finally {
      _resuming.remove(key);
    }
  }

  Future<bool> _isSameFile(PendingUpload upload, UploadSource source) async =>
      source.length == upload.totalBytes && await source.sha256() == upload.sha256;

  Future<UploadSource?> _readAgain(PendingUpload upload) async {
    if (kIsWeb || upload.localPath == null) return null;
    try {
      final source = await FileSource.open(upload.localPath!, name: upload.fileName);
      return await _isSameFile(upload, source) ? source : null;
    } catch (_) {
      return null;
    }
  }

  Future<UploadSource?> _pickAgain(PendingUpload upload) async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: "Choose '${upload.fileName}' again to continue",
      withData: kIsWeb,
      allowCompression: false,
      compressionQuality: 0,
    );
    if (result == null || result.files.isEmpty) return null;
    final picked = await _sourceOf(result.files.first);
    if (!await _isSameFile(upload, picked)) {
      throw Exception("This is not the same file as '${upload.fileName}', or it has changed since.");
    }
    // It may have been renamed on the device meanwhile
    return picked is MemorySource
        ? MemorySource(name: upload.fileName, bytes: picked.bytes)
        : await FileSource.open(picked.path!, name: upload.fileName);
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
    void Function(double progress, String speed)? onProgress,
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
      onProgress: onProgress,
    );

    _keepBytes(item.id, downloadedBytes);
    return downloadedBytes;
  }

  bool get canStream => _storageService.canStream;

  /// Opens a video or audio file to play it while it downloads.
  Future<StreamedFile> openStream(DriveItem item, {required String masterPassword, String? userPhone}) async {
    final effectivePhone = userPhone ?? _currentPhone;
    return _storageService.openStream(
      item: item,
      masterKey: await _deriveMasterKey(masterPassword, effectivePhone),
      fallbackKeys: await _getLegacyFallbackKeys(),
      userPhone: effectivePhone,
    );
  }

  @visibleForTesting
  int maxBytesInMemory = 64 * 1024 * 1024;
  final Map<String, int> _inMemory = {}; // item ID -> size, oldest first

  /// Keeps the files opened last, so opening them again is instant, without
  /// filling the memory.
  void _keepBytes(String id, Uint8List bytes) {
    if (bytes.length > maxBytesInMemory) return;
    _inMemory
      ..remove(id)
      ..[id] = bytes.length;
    final dropped = <String>{};
    while (_inMemory.values.fold<int>(0, (a, b) => a + b) > maxBytesInMemory) {
      dropped.add(_inMemory.keys.first);
      _inMemory.remove(_inMemory.keys.first);
    }
    state = [
      for (final i in state)
        i.id == id
            ? i.copyWith(rawBytes: bytes)
            : dropped.contains(i.id)
                ? i.copyWith(dropBytes: true)
                : i,
    ];
  }

  /// Saves a file on the device without loading it into memory as a whole.
  Future<SavedFile> saveToDevice(DriveItem item, {required String masterPassword, String? userPhone}) async {
    final bytes = item.rawBytes;
    if (bytes != null && bytes.isNotEmpty) return saveFile(item.name, Stream.value(bytes));
    final effectivePhone = userPhone ?? _currentPhone;
    return saveFile(
      item.name,
      _storageService.downloadParts(
        item: item,
        masterKey: await _deriveMasterKey(masterPassword, effectivePhone),
        fallbackKeys: await _getLegacyFallbackKeys(),
        userPhone: effectivePhone,
      ),
    );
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

    await _removeFromList(toRemoveIds, effectivePhone);
  }

  Future<void> _removeFromList(Set<String> ids, String? phone) async {
    final now = DateTime.now();
    for (final id in ids) {
      _deleted[id] = now;
    }
    state = state.where((item) => !ids.contains(item.id)).toList();
    await _persistWithActivePassphrase(phone);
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

  /// Finds files other devices uploaded or deleted. Throws if Telegram cannot
  /// be reached.
  Future<void> syncFromTelegram([String? phone]) async {
    final effectivePhone = phone ?? _currentPhone;
    final scan = await _storageService.scanVault(userPhone: effectivePhone);
    if (!mounted || effectivePhone != _currentPhone) return;
    state = mergeSyncedItems(state, groupVaultMessages(scan.messages));
    _persistLedgerCache(effectivePhone);

    final gone = await _storageService.confirmDeleted(missingFiles(state, scan), userPhone: effectivePhone);
    if (gone.isNotEmpty) await _removeFromList({for (final i in gone) i.id}, effectivePhone);
  }
}
