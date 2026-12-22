import 'dart:io' as io;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/platform/temporary_media.dart';

class AudioPlayer extends StatefulWidget {
  final Uint8List bytes;
  final String name;
  final String extension;

  const AudioPlayer({super.key, required this.bytes, required this.name, required this.extension});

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
      final extension = widget.extension.toLowerCase();
      final media = await TemporaryMedia.create(
        widget.bytes,
        extension: extension,
        mimeType: _mimeTypes[extension] ?? 'audio/mpeg',
      );
      if (!mounted) return await media.dispose();
      _media = media;
      final path = media.path;
      final player =
          path == null ? VideoPlayerController.networkUrl(media.uri) : VideoPlayerController.file(io.File(path));
      _player = player;
      await player.initialize();
      if (mounted) setState(() {});
      await player.play();
    } catch (_) {
      if (mounted) setState(() => _error = "This audio format cannot be played here. Download it instead.");
    }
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
