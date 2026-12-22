import 'dart:typed_data';
import 'temporary_media_io.dart' if (dart.library.html) 'temporary_media_web.dart' as impl;

/// Decrypted data that a player or viewer can only read from an address. It is
/// removed with [dispose].
abstract class TemporaryMedia {
  Uri get uri;

  /// Path on the device, null in a browser.
  String? get path;

  Future<void> dispose();

  static Future<TemporaryMedia> create(Uint8List bytes, {required String extension, required String mimeType}) =>
      impl.createTemporaryMedia(bytes, extension, mimeType);
}
