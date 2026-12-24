import 'dart:io' as io;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/platform/temporary_media.dart';

class AudioPlayer extends StatefulWidget {
  /// The sound itself, or [uri] where it can be read.
  final Uint8List? bytes;
  final Uri? uri;
  final String name;
  final String extension;

  /// Called once if it cannot be played. Without it the player says so itself.
  final void Function()? onError;

  const AudioPlayer({super.key, this.bytes, this.uri, required this.name, required this.extension, this.onError})
      : assert(bytes != null || uri != null);

  static String mimeTypeOf(String extension) =>
      _AudioPlayerState._mimeTypes[extension.toLowerCase()] ?? 'audio/mpeg';

  @override
  State<AudioPlayer> createState() => _AudioPlayerState();
}

class _AudioPlayerState extends State<AudioPlayer> {
  static const _mimeTypes = {
    'mp3': 'audio/mpeg',
    'wav': 'audio/wav',
    'm4a': 'audio/mp4',
    'aac': 'audio/aac',
    'flac': 'audio/flac',
    'ogg': 'audio/ogg',
  };

  TemporaryMedia? _media;
  VideoPlayerController? _player; // plays sound just as well
  String? _error;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      final player = widget.uri != null ? VideoPlayerController.networkUrl(widget.uri!) : await _playerForBytes();
      if (player == null) return;
      _player = player;
      player.addListener(() {
        if (player.value.hasError) _fail();
      });
      await player.initialize();
      if (mounted) setState(() {});
      await player.play();
    } catch (_) {
      _fail();
    }
  }

  void _fail() {
    if (!mounted || _error != null) return;
    setState(() => _error = "This audio format cannot be played here. Download it instead.");
    widget.onError?.call();
  }

  Future<VideoPlayerController?> _playerForBytes() async {
    final media = await TemporaryMedia.create(
      widget.bytes!,
      extension: widget.extension.toLowerCase(),
      mimeType: AudioPlayer.mimeTypeOf(widget.extension),
    );
    if (!mounted) {
      await media.dispose();
      return null;
    }
    _media = media;
    final path = media.path;
    return path == null ? VideoPlayerController.networkUrl(media.uri) : VideoPlayerController.file(io.File(path));
  }

  @override
  void dispose() {
    final media = _media;
    final player = _player;
    if (player == null) {
      media?.dispose();
    } else {
      player.dispose().whenComplete(() => media?.dispose());
    }
    super.dispose();
  }

  static String _time(Duration d) =>
      "${d.inMinutes}:${d.inSeconds.remainder(60).toString().padLeft(2, '0')}";

  @override
  Widget build(BuildContext context) {
    final player = _player;
    return Container(
      height: 230,
      padding: const EdgeInsets.all(20),
      color: AppColors.darkCard,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CircleAvatar(
            radius: 32,
            backgroundColor: AppColors.primary,
            child: Icon(Icons.music_note_rounded, color: Colors.white, size: 36),
          ),
          const SizedBox(height: 12),
          Text(
            widget.name,
            style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),
          if (_error != null)
            Text(_error!, style: const TextStyle(color: AppColors.error, fontSize: 12), textAlign: TextAlign.center)
          else if (player == null || !player.value.isInitialized)
            const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator(strokeWidth: 3))
          else
            ValueListenableBuilder(
              valueListenable: player,
              builder: (context, value, _) {
                final length = value.duration.inMilliseconds.toDouble();
                final position = value.position.inMilliseconds.toDouble().clamp(0.0, length);
                return Row(
                  children: [
                    IconButton(
                      iconSize: 42,
                      tooltip: value.isPlaying ? "Pause" : "Play",
                      icon: Icon(
                        value.isPlaying ? Icons.pause_circle_filled : Icons.play_circle_filled,
                        color: AppColors.accent,
                      ),
                      onPressed: () async {
                        if (value.isPlaying) return player.pause();
                        if (value.position >= value.duration) await player.seekTo(Duration.zero);
                        await player.play();
                      },
                    ),
                    Expanded(
                      child: Slider(
                        max: length == 0 ? 1 : length,
                        value: position,
                        onChanged: (v) => player.seekTo(Duration(milliseconds: v.round())),
                      ),
                    ),
                    Text(
                      "${_time(value.position)} / ${_time(value.duration)}",
                      style: const TextStyle(color: AppColors.textMuted, fontSize: 11),
                    ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}
