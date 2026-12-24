import 'dart:io' as io;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import '../../../../../app/theme/app_colors.dart';
import '../../../../../core/platform/temporary_media.dart';

Widget buildPlatformVideoPlayer({
  required String videoId,
  Uint8List? videoBytes,
  String? videoUrl,
  required String fileName,
  required String extension,
  Uint8List? poster,
  void Function()? onError,
}) {
  return NativeVideoPlayerWidget(
    videoId: videoId,
    videoBytes: videoBytes,
    videoUrl: videoUrl,
    fileName: fileName,
    extension: extension,
    poster: poster,
    onError: onError,
  );
}

class NativeVideoPlayerWidget extends StatefulWidget {
  final String videoId;
  final Uint8List? videoBytes;
  final String? videoUrl;
  final String fileName;
  final String extension;
  final Uint8List? poster;
  final void Function()? onError;

  const NativeVideoPlayerWidget({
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
  State<NativeVideoPlayerWidget> createState() => _NativeVideoPlayerWidgetState();
}

class _NativeVideoPlayerWidgetState extends State<NativeVideoPlayerWidget> {
  VideoPlayerController? _controller;
  bool _isInitialized = false;
  bool _hasError = false;
  String? _errorMessage;
  TemporaryMedia? _media;
  bool _showControls = true;

  @override
  void initState() {
    super.initState();
    _initPlayer();
  }

  Future<void> _initPlayer() async {
    try {
      if (widget.videoBytes != null && widget.videoBytes!.isNotEmpty) {
        final media = await TemporaryMedia.create(
          widget.videoBytes!,
          extension: widget.extension.isNotEmpty ? widget.extension : 'mp4',
          mimeType: 'video/mp4',
        );
        if (!mounted) return await media.dispose();
        _media = media;
        _controller = VideoPlayerController.file(io.File(media.path!));
      } else if (widget.videoUrl != null && widget.videoUrl!.isNotEmpty) {
        if (widget.videoUrl!.startsWith('http://') || widget.videoUrl!.startsWith('https://')) {
          _controller = VideoPlayerController.networkUrl(Uri.parse(widget.videoUrl!));
        } else {
          throw Exception("No video source provided.");
        }
      } else {
        throw Exception("No video source provided.");
      }

      _controller!.addListener(_watchForErrors);
      await _controller!.initialize();
      _controller!.setLooping(true);
      _controller!.play();

      if (mounted) {
        setState(() {
          _isInitialized = true;
        });
      }
    } catch (e) {
      _fail(e.toString());
    }
  }

  /// Also while it is playing, for example if the connection is lost.
  void _watchForErrors() {
    if (_controller!.value.hasError) _fail(_controller!.value.errorDescription ?? "Unknown error");
  }

  void _fail(String message) {
    if (!mounted || _hasError) return;
    setState(() {
      _hasError = true;
      _errorMessage = message;
    });
    widget.onError?.call();
  }

  @override
  void dispose() {
    final controller = _controller;
    final media = _media;
    if (controller == null) {
      media?.dispose();
    } else {
      controller.dispose().whenComplete(() => media?.dispose());
    }
    super.dispose();
  }

  void _openFullscreen() {
    final controller = _controller!;
    Navigator.of(context).push(MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(backgroundColor: Colors.black, title: Text(widget.fileName, overflow: TextOverflow.ellipsis)),
        body: Column(
          children: [
            Expanded(
              child: GestureDetector(
                onTap: () => controller.value.isPlaying ? controller.pause() : controller.play(),
                child: Center(
                  child: AspectRatio(aspectRatio: controller.value.aspectRatio, child: VideoPlayer(controller)),
                ),
              ),
            ),
            SafeArea(
              child: VideoProgressIndicator(controller, allowScrubbing: true, padding: const EdgeInsets.all(16)),
            ),
          ],
        ),
      ),
    ));
  }

  String _formatDuration(Duration duration) {
    String twoDigits(int n) => n.toString().padLeft(2, '0');
    final minutes = twoDigits(duration.inMinutes.remainder(60));
    final seconds = twoDigits(duration.inSeconds.remainder(60));
    return "$minutes:$seconds";
  }

  @override
  Widget build(BuildContext context) {
    if (_hasError) {
      return Container(
        height: 240,
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.darkBorder),
        ),
        padding: const EdgeInsets.all(16),
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.error_outline_rounded, color: Colors.amberAccent, size: 40),
              const SizedBox(height: 8),
              const Text(
                "This video cannot be played here",
                style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
              ),
              const SizedBox(height: 4),
              Text(
                widget.fileName,
                style: const TextStyle(color: AppColors.textMuted, fontSize: 11),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              if (_errorMessage != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                  child: Text(
                    _errorMessage!,
                    style: const TextStyle(color: AppColors.textMuted, fontSize: 10),
                    maxLines: 2,
                    textAlign: TextAlign.center,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              const SizedBox(height: 12),
              const Text(
                "Download it to open it in another player.",
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }

    if (!_isInitialized || _controller == null) {
      return Container(
        height: 240,
        decoration: BoxDecoration(
          color: Colors.black,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.darkBorder),
        ),
        clipBehavior: Clip.antiAlias,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (widget.poster != null)
              Image.memory(widget.poster!, fit: BoxFit.contain, errorBuilder: (_, __, ___) => const SizedBox()),
            const Center(child: CircularProgressIndicator(color: AppColors.primaryLight, strokeWidth: 2.5)),
          ],
        ),
      );
    }

    return ValueListenableBuilder(
      valueListenable: _controller!,
      builder: (context, value, _) => _buildPlayer(value),
    );
  }

  Widget _buildPlayer(VideoPlayerValue value) {
    final isPlaying = value.isPlaying;
    final duration = value.duration;
    final position = value.position;

    return Container(
      decoration: BoxDecoration(
        color: Colors.black,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.darkBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: AspectRatio(
        aspectRatio: _controller!.value.aspectRatio > 0 ? _controller!.value.aspectRatio : (16 / 9),
        child: Stack(
          alignment: Alignment.bottomCenter,
          children: [
            GestureDetector(
              onTap: () {
                setState(() {
                  _showControls = !_showControls;
                });
              },
              child: Center(
                child: VideoPlayer(_controller!),
              ),
            ),
            if (value.isBuffering)
              const Center(child: CircularProgressIndicator(color: Colors.white70, strokeWidth: 2.5)),
            if (_showControls) ...[
              // Center Play/Pause button
              if (!value.isBuffering) Center(
                child: IconButton(
                  iconSize: 56,
                  icon: Icon(
                    isPlaying ? Icons.pause_circle_filled_rounded : Icons.play_circle_fill_rounded,
                    color: Colors.white.withValues(alpha: 0.85),
                  ),
                  onPressed: () {
                    setState(() {
                      isPlaying ? _controller!.pause() : _controller!.play();
                    });
                  },
                ),
              ),
              // Bottom Progress Bar & Timers
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Colors.transparent, Colors.black87],
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    VideoProgressIndicator(
                      _controller!,
                      allowScrubbing: true,
                      colors: const VideoProgressColors(
                        playedColor: AppColors.primaryLight,
                        bufferedColor: Colors.white24,
                        backgroundColor: Colors.white10,
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 4),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          "${_formatDuration(position)} / ${_formatDuration(duration)}",
                          style: const TextStyle(color: Colors.white70, fontSize: 11, fontWeight: FontWeight.w600),
                        ),
                        Row(
                          children: [
                            IconButton(
                              icon: Icon(
                                _controller!.value.volume == 0 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                                color: Colors.white70,
                                size: 18,
                              ),
                              onPressed: () {
                                setState(() {
                                  _controller!.setVolume(_controller!.value.volume == 0 ? 1.0 : 0.0);
                                });
                              },
                            ),
                            InkWell(
                              onTap: _openFullscreen,
                              child: Container(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                decoration: BoxDecoration(
                                  color: AppColors.primary.withValues(alpha: 0.3),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: const Row(
                                  children: [
                                    Icon(Icons.fullscreen_rounded, size: 14, color: AppColors.primaryLight),
                                    SizedBox(width: 4),
                                    Text("Full screen", style: TextStyle(color: AppColors.primaryLight, fontSize: 10, fontWeight: FontWeight.bold)),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
