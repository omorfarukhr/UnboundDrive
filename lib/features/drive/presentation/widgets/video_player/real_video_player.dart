import 'dart:typed_data';
import 'package:flutter/material.dart';

import 'real_video_player_stub.dart'
    if (dart.library.html) 'real_video_player_web.dart' as impl;

class RealVideoPlayerWidget extends StatelessWidget {
  final String videoId;
  final Uint8List? videoBytes;
  final String? videoUrl;
  final String fileName;
  final String extension;

  /// Shown until the video plays.
  final Uint8List? poster;

  /// Called once if the video cannot be played. Without it the player says so itself.
  final void Function()? onError;

  const RealVideoPlayerWidget({
    super.key,
    required this.videoId,
    this.videoBytes,
    this.videoUrl,
    required this.fileName,
    required this.extension,
    this.poster,
    this.onError,
  });

  @override
  Widget build(BuildContext context) {
    return impl.buildPlatformVideoPlayer(
      videoId: videoId,
      videoBytes: videoBytes,
      videoUrl: videoUrl,
      fileName: fileName,
      extension: extension,
      poster: poster,
      onError: onError,
    );
  }
}
