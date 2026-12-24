import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/core/streaming/part_reader.dart';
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
  Future<Uint8List> downloadChunk({
    required VaultMessageRef message,
    String? userPhone,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final bytes = _find(message)?.$2 ?? (throw Exception("404"));
    await whileReceiving?.call((received) => onProgress?.call(received, bytes.length));
    return bytes;
  }

  /// Runs while a part arrives.
  Future<void> Function(void Function(int receivedBytes) onProgress)? whileReceiving;

  @override
  bool canStream = false;

  /// The readers handed out, newest last.
  final readers = <FakePartReader>[];

  @override
  Future<PartReader> openPart({required VaultMessageRef message, String? userPhone}) async {
    final reader = FakePartReader(_find(message)?.$2 ?? (throw Exception("404")));
    readers.add(reader);
    return reader;
  }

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

/// A part that arrives only where it is read, as with a slow connection.
class FakePartReader implements PartReader {
  final Uint8List bytes;
  final reads = <(int, int)>[];
  bool isClosed = false;
  final _whole = Completer<String>();

  FakePartReader(this.bytes) {
    _whole.future.ignore();
  }

  int get bytesRead => reads.fold(0, (sum, r) => sum + r.$2 - r.$1);

  /// The rest arrives as well.
  void finish(String path) {
    File(path).writeAsBytesSync(bytes);
    _whole.complete(path);
  }

  @override
  int get length => bytes.length;

  @override
  Future<Uint8List> read(int start, int end, {bool Function()? isCurrent}) async {
    if (isClosed) throw StateError("closed");
    reads.add((start, end));
    return Uint8List.sublistView(bytes, start, end);
  }

  @override
  Future<String> get whole => _whole.future;

  @override
  Future<void> close() async => isClosed = true;
}

/// Gives the app a real, temporary documents folder.
Directory useTemporaryStorage() {
  final folder = Directory.systemTemp.createTempSync('unbounddrive_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('plugins.flutter.io/path_provider'),
    (_) async => folder.path,
  );
  addTearDown(() async {
    for (int attempt = 1;; attempt++) {
      try {
        return folder.deleteSync(recursive: true);
      } on FileSystemException {
        // Something is still being saved in the background
        if (attempt == 20) rethrow;
        sleep(const Duration(milliseconds: 100));
        await Future<void>.value();
      }
    }
  });
  return folder;
}
