import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/core/telegram/http_bridge_backend.dart';
import 'package:unbounddrive/core/telegram/telegram_backend.dart';
import 'package:unbounddrive/core/telegram/vault_messages.dart';
import 'package:unbounddrive/core/transfers/resumable_transfer_manager.dart';
import 'package:unbounddrive/core/transfers/sealed_part.dart';
import 'package:unbounddrive/features/drive/domain/models/drive_item.dart';

const vaultChat = -1001;

/// Telegram in memory: keeps what is sent and can go offline.
class FakeVault extends HttpBridgeBackend {
  final messages = <int, (VaultMessage, Uint8List)>{};
  final manifests = <Uint8List>[];
  bool offline = false;
  @override
  TelegramLink link = const TelegramLink();
  int _nextId = 1;
  int uploads = 0;

  /// Uploads fail once this many more have succeeded. Null means online.
  int? failAfter;
  bool manifestOffline = false;

  /// Runs while a part is on its way, for example to report progress.
  Future<void> Function(int chunkIndex, void Function(int uploadedBytes, int totalBytes) onProgress)? whileSending;

  @override
  Future<UploadedMessage> uploadChunk({
    required SealedPart part,
    required String fileName,
    required String uploadId,
    required int chunkIndex,
    required int totalChunks,
    required int totalSize,
    String? userPhone,
    void Function(int uploadedBytes, int totalBytes)? onProgress,
  }) async {
    if (failAfter != null && failAfter! <= 0) throw Exception("offline");
    if (failAfter != null) failAfter = failAfter! - 1;
    await whileSending?.call(chunkIndex, onProgress ?? (a, b) {});
    uploads++;
    final encryptedBytes = await part.bytes();
    final id = _nextId++;
    messages[id] = (
      VaultMessage(
        messageId: id,
        chatId: vaultChat,
        caption: buildVaultCaption(
            fileName: fileName, chunkIndex: chunkIndex, totalChunks: totalChunks, uploadId: uploadId),
        fileName: fileName,
        size: encryptedBytes.length,
        date: DateTime(2026).add(Duration(minutes: id)),
      ),
      encryptedBytes,
    );
    return UploadedMessage(messageId: id, chatId: vaultChat);
  }

  (VaultMessage, Uint8List)? _find(VaultMessageRef ref) {
    final hit = messages[toServerMessageId(ref.messageId)];
    return hit != null && hit.$1.matches(ref) ? hit : null;
  }

  @override
  Future<Uint8List> downloadChunk({required VaultMessageRef message, String? userPhone}) async =>
      _find(message)?.$2 ?? (throw Exception("404"));

  @override
  Future<List<bool>> messagesExist({required List<VaultMessageRef> messages, String? userPhone}) async {
    _needConnection();
    return [for (final ref in messages) _find(ref) != null];
  }

  @override
  Future<bool> deleteMessages({required List<VaultMessageRef> messages, String? userPhone}) async {
    if (offline) return false;
    for (final ref in messages) {
      if (_find(ref) != null) this.messages.remove(toServerMessageId(ref.messageId));
    }
    return true;
  }

  List<DriveItem> get files => groupVaultMessages(messages.values.map((m) => m.$1));

  void _needConnection() {
    if (offline) throw Exception("offline");
  }

  @override
  Future<VaultScan> scanVault({String? userPhone}) async {
    _needConnection();
    return VaultScan(
      messages: [for (final m in messages.values) m.$1],
      chats: [ChatScan(chatId: vaultChat, messageIds: {...messages.keys, _nextId - 1}, complete: true)],
    );
  }

  @override
  Future<bool> syncManifest({required Uint8List manifestEnvelope, String? userPhone}) async {
    if (manifestOffline || offline) return false;
    manifests.insert(0, manifestEnvelope);
    return true;
  }

  @override
  Future<Uint8List?> fetchManifest({int skip = 0, String? userPhone}) async {
    _needConnection();
    return manifests.elementAtOrNull(skip);
  }
}

/// Gives the app a real, temporary documents folder.
Directory useTemporaryStorage() {
  final folder = Directory.systemTemp.createTempSync('unbounddrive_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('plugins.flutter.io/path_provider'),
    (_) async => folder.path,
  );
  addTearDown(() => folder.deleteSync(recursive: true));
  return folder;
}
