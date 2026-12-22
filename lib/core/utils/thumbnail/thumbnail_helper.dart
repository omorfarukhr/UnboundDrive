import 'dart:typed_data';
import 'dart:ui' as ui;

import 'thumbnail_helper_stub.dart'
    if (dart.library.html) 'thumbnail_helper_web.dart' as impl;

class ThumbnailHelper {
  /// Generates a real visual frame thumbnail from video binary bytes
  static Future<Uint8List?> generateVideoThumbnail(Uint8List videoBytes, String extension, {String? filePath}) async {
    return impl.generateVideoThumbnailPlatform(videoBytes, extension, filePath: filePath);
  }

  /// A small version of a picture for the file list, or null if it cannot be read.
  static Future<Uint8List?> imageThumbnail(Uint8List image, {int width = 240}) async {
    try {
      final codec = await ui.instantiateImageCodec(image, targetWidth: width, allowUpscaling: false);
      final frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
      frame.image.dispose();
      codec.dispose();
      return data?.buffer.asUint8List();
    } catch (_) {
      return null;
    }
  }
}
