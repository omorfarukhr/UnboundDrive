import 'dart:typed_data';
import '../../features/auth/domain/models/auth_state.dart';
import '../../features/drive/domain/models/drive_item.dart';
import 'telegram_backend_stub.dart'
    if (dart.library.io) 'tdlib_native_backend.dart'
    if (dart.library.html) 'http_bridge_backend.dart' as impl;

abstract class TelegramVaultBackend {
  bool get isNativeTdlib;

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

  Future<int> uploadChunk({
    required Uint8List encryptedBytes,
    required String fileName,
    required int chunkIndex,
    required int totalChunks,
    required int totalSize,
    String? userPhone,
    void Function(int uploadedBytes, int totalBytes)? onProgress,
  });

  Future<Uint8List> downloadChunk({
    required int messageId,
    String? userPhone,
  });

  Future<List<DriveItem>> syncFiles({String? userPhone});

  Future<bool> deleteMessages({
    required List<int> messageIds,
    String? userPhone,
  });

  Future<bool> syncManifest({
    required Uint8List manifestEnvelope,
    String? userPhone,
  });

  Future<Uint8List?> fetchManifest({String? userPhone});
}

TelegramVaultBackend? _sharedBackend;

TelegramVaultBackend getTelegramBackend() {
  return _sharedBackend ??= impl.createTelegramBackend();
}
