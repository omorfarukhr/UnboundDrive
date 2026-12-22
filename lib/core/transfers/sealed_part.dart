import 'dart:io' as io;
import 'dart:typed_data';

/// An encrypted part of a file, in memory or in a temporary file.
class SealedPart {
  /// Of the part before it was encrypted.
  final String sha256;
  final Uint8List? _bytes;

  /// The temporary file, if it is in one.
  final String? path;

  const SealedPart.memory(Uint8List bytes, {required this.sha256})
      : _bytes = bytes,
        path = null;

  const SealedPart.file(String this.path, {required this.sha256}) : _bytes = null;

  Future<Uint8List> bytes() async => _bytes ?? await io.File(path!).readAsBytes();

  /// Deletes the temporary file.
  Future<void> dispose() async {
    if (path == null) return;
    try {
      await io.File(path!).delete();
    } catch (_) {
      // Android empties the cache folder when it needs the space
    }
  }
}
