import 'dart:convert';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import '../security/encrypted_vault_storage.dart';
import 'resumable_transfer_manager.dart';

/// An upload that was started but not finished.
class PendingUpload {
  final String fileName;
  final int totalBytes;
  final int chunkSize;

  /// SHA-256 of the whole file. Parts may only be combined if this matches.
  final String sha256;

  /// Marks the parts in Telegram as belonging together.
  final String uploadId;
  final String? folderId;

  /// Where the file was read from, if the platform tells us.
  final String? localPath;
  final DateTime startedAt;
  final Map<int, ChunkRecord> completed;

  const PendingUpload({
    required this.fileName,
    required this.totalBytes,
    required this.chunkSize,
    required this.sha256,
    required this.uploadId,
    this.folderId,
    this.localPath,
    required this.startedAt,
    this.completed = const {},
  });

  static String keyFor(String fileName, int chunkSize, String sha256) => "$sha256:$chunkSize:$fileName";

  String get key => keyFor(fileName, chunkSize, sha256);

  int get completedBytes => completed.values.fold(0, (sum, c) => sum + c.byteLength);

  double get progress => totalBytes == 0 ? 0 : completedBytes / totalBytes;

  PendingUpload withCompleted(Map<int, ChunkRecord> completed) => PendingUpload(
        fileName: fileName,
        totalBytes: totalBytes,
        chunkSize: chunkSize,
        sha256: sha256,
        uploadId: uploadId,
        folderId: folderId,
        localPath: localPath,
        startedAt: startedAt,
        completed: completed,
      );

  Map<String, dynamic> toJson() => {
        "fileName": fileName,
        "totalBytes": totalBytes,
        "chunkSize": chunkSize,
        "sha256": sha256,
        "uploadId": uploadId,
        "folderId": folderId,
        "localPath": localPath,
        "startedAt": startedAt.toIso8601String(),
        "completed": [for (final c in completed.values) c.toJson()],
      };

  factory PendingUpload.fromJson(Map<String, dynamic> json) {
    final completed = (json["completed"] as List<dynamic>)
        .map((c) => ChunkRecord.fromJson(c as Map<String, dynamic>));
    return PendingUpload(
      fileName: json["fileName"] as String,
      totalBytes: json["totalBytes"] as int,
      chunkSize: json["chunkSize"] as int,
      sha256: json["sha256"] as String,
      uploadId: json["uploadId"] as String,
      folderId: json["folderId"] as String?,
      localPath: json["localPath"] as String?,
      startedAt: DateTime.parse(json["startedAt"] as String),
      completed: {for (final c in completed) c.index: c},
    );
  }
}

/// Remembers unfinished uploads of one account across restarts, encrypted with
/// its vault key.
class UploadJournal {
  final enc.Key _key;
  final String _file;
  final Map<String, PendingUpload> _uploads;
  Future<void> _lastWrite = Future.value();

  UploadJournal._(this._key, this._file, this._uploads);

  static Future<UploadJournal> open({required String phone, required enc.Key key}) async {
    final file = "uploads_${phone.replaceAll(RegExp(r'\D'), '')}.ubd";
    final uploads = <String, PendingUpload>{};
    try {
      final bytes = await EncryptedVaultStorage.readEncryptedFile(fileName: file, masterKey: key);
      if (bytes != null) {
        for (final entry in jsonDecode(utf8.decode(bytes)) as List<dynamic>) {
          final upload = PendingUpload.fromJson(entry as Map<String, dynamic>);
          uploads[upload.key] = upload;
        }
      }
    } catch (_) {
      // Written with another passphrase or damaged. Those uploads start over.
    }
    return UploadJournal._(key, file, uploads);
  }

  List<PendingUpload> get uploads => List.unmodifiable(_uploads.values);

  PendingUpload? find(String key) => _uploads[key];

  Future<void> put(PendingUpload upload) {
    _uploads[upload.key] = upload;
    return _write();
  }

  Future<void> remove(String key) {
    _uploads.remove(key);
    return _write();
  }

  /// Parts finish in parallel, so writes are queued. A failed write only costs
  /// some progress after a restart and must never fail the upload itself.
  Future<void> _write() => _lastWrite = _lastWrite.then((_) async {
        try {
          await EncryptedVaultStorage.saveEncryptedFile(
            fileName: _file,
            payload: Uint8List.fromList(utf8.encode(jsonEncode([for (final u in _uploads.values) u.toJson()]))),
            masterKey: _key,
          );
        } catch (_) {}
      });
}
