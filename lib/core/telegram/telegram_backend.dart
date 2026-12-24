import 'dart:typed_data';
import '../../features/auth/domain/models/auth_state.dart';
import '../transfers/resumable_transfer_manager.dart';
import '../transfers/sealed_part.dart';
import '../streaming/part_reader.dart';
import 'telegram_backend_stub.dart'
    if (dart.library.io) 'tdlib_native_backend.dart'
    if (dart.library.html) 'http_bridge_backend.dart' as impl;
import 'vault_messages.dart';

/// How the connection to Telegram is doing.
class TelegramLink {
  final bool isConnected;

  /// What leaves the device per second. Null if that is not known.
  final double? bytesPerSecond;

  const TelegramLink({this.isConnected = true, this.bytesPerSecond});
}

abstract class TelegramVaultBackend {
  bool get isNativeTdlib;

  TelegramLink get link;

  /// Fires when the login stopped being valid and the user has to log in again.
  Stream<void> get sessionExpired;

  Future<AuthState?> restoreSession();

  Future<AuthState> sendVerificationCode({
    required String phoneNumber,
    required String apiId,
    required String apiHash,
  });

  Future<AuthState> verifyCode({
    required String phoneNumber,
    required String phoneCodeHash,
    required String code,
  });

  Future<AuthState> verify2FA({
    required String phoneNumber,
    required String password,
  });

  Future<void> logout({String? phoneNumber});

  /// [uploadId] is shared by all chunks of one upload and differs between
  /// uploads, so parts of two files with the same name are never mixed up.
  /// [onProgress] is told what Telegram has received, not what was handed over.
  Future<UploadedMessage> uploadChunk({
    required SealedPart part,
    required String fileName,
    required String uploadId,
    required int chunkIndex,
    required int totalChunks,
    required int totalSize,
    String? userPhone,
    void Function(int uploadedBytes, int totalBytes)? onProgress,
  });

  /// [onProgress] is told what has arrived, if the backend knows it.
  Future<Uint8List> downloadChunk({
    required VaultMessageRef message,
    String? userPhone,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  });

  /// Whether [openPart] works. Otherwise parts are only delivered as a whole.
  bool get canStream;

  /// For reading a part while it arrives.
  Future<PartReader> openPart({required VaultMessageRef message, String? userPhone});

  /// Reads the vault channels and the recent part of Saved Messages.
  Future<VaultScan> scanVault({String? userPhone});

  /// For each message, whether it is still there. Throws if that is unknown,
  /// for example without a connection.
  Future<List<bool>> messagesExist({
    required List<VaultMessageRef> messages,
    String? userPhone,
  });

  /// Deletes only messages that are confirmed to belong to the named vault
  /// file. Anything else sharing the same message ID must be left alone.
  Future<bool> deleteMessages({
    required List<VaultMessageRef> messages,
    String? userPhone,
  });

  Future<bool> syncManifest({
    required Uint8List manifestEnvelope,
    String? userPhone,
  });

  /// The encrypted file list, newest first: [skip] 1 is the one before. Null if
  /// there is none. Throws if Telegram cannot be reached, because "no list" means
  /// a new vault.
  Future<Uint8List?> fetchManifest({int skip = 0, String? userPhone});
}

TelegramVaultBackend? _sharedBackend;

TelegramVaultBackend getTelegramBackend() {
  return _sharedBackend ??= impl.createTelegramBackend();
}
