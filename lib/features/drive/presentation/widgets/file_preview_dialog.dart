import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/utils/file_utils.dart';
import '../../../auth/presentation/controllers/auth_controller.dart';
import '../../domain/models/drive_item.dart';
import '../controllers/drive_controller.dart';
import 'audio_player.dart';
import 'pdf_view.dart';
import 'require_passphrase.dart';
import 'vault_passphrase_dialog.dart';
import 'video_player/real_video_player.dart';

enum _Preview { image, video, audio, pdf, text, tooLarge, none }

class FilePreviewDialog extends ConsumerStatefulWidget {
  final DriveItem item;
  final VoidCallback? onShare;
  final VoidCallback? onDownload;
  final VoidCallback? onDelete;

  const FilePreviewDialog({
    super.key,
    required this.item,
    this.onShare,
    this.onDownload,
    this.onDelete,
  });

  @override
  ConsumerState<FilePreviewDialog> createState() => _FilePreviewDialogState();
}

class _FilePreviewDialogState extends ConsumerState<FilePreviewDialog> {
  Uint8List? _loadedBytes;
  bool _isLoadingContent = false;
  String? _contentError;

  /// Previews are held in memory.
  static const int _maxPreviewSize = 150 * 1024 * 1024;

  late final _Preview _preview = _previewFor(widget.item);

  static _Preview _previewFor(DriveItem item) {
    final kind = switch (item.extension.toLowerCase()) {
      "jpg" || "jpeg" || "png" || "gif" || "webp" || "heic" => _Preview.image,
      "mp4" || "mov" || "mkv" || "webm" || "avi" || "m4v" => _Preview.video,
      "mp3" || "wav" || "m4a" || "aac" || "flac" || "ogg" => _Preview.audio,
      "pdf" => _Preview.pdf,
      "txt" || "md" || "json" || "csv" || "log" || "xml" || "html" || "js" || "py" || "dart" => _Preview.text,
      _ => _Preview.none,
    };
    return kind != _Preview.none && item.size > _maxPreviewSize ? _Preview.tooLarge : kind;
  }

  @override
  void initState() {
    super.initState();
    _loadedBytes = widget.item.rawBytes;
    // Do not download a whole archive just to show its name
    final needsContent = _preview != _Preview.none && _preview != _Preview.tooLarge;
    if (needsContent && (_loadedBytes == null || _loadedBytes!.isEmpty)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _fetchFileContent();
      });
    }
  }

  Future<void> _fetchFileContent({bool forcePrompt = false}) async {
    if (!mounted) return;
    final driveCtrl = ref.read(driveControllerProvider.notifier);
    final auth = ref.read(authControllerProvider);
    driveCtrl.resetCircuitBreaker();

    // Older versions accepted mistyped passphrases. For a file encrypted with one,
    // another passphrase can be tried here. It is used for this file only.
    final pass = forcePrompt
        ? await VaultPassphraseDialog.prompt(
            context,
            title: "Try another passphrase",
            subtitle: "${widget.item.name} was encrypted with a different passphrase. "
                "It is only used for this file and not saved.",
          )
        : await requirePassphrase(
            context,
            ref,
            subtitle: "Enter your Vault Passphrase to decrypt ${widget.item.name}.",
          );
    if (pass == null) {
      if (mounted) {
        setState(() {
          _isLoadingContent = false;
          _contentError ??= "Vault Passphrase required to decrypt this file.";
        });
      }
      return;
    }

    if (!mounted) return;
    setState(() {
      _isLoadingContent = true;
      _contentError = null;
    });

    try {
      final bytes = await driveCtrl.downloadItem(
        widget.item,
        masterPassword: pass,
        userPhone: auth.phoneNumber,
      );

      if (mounted) {
        setState(() {
          _loadedBytes = bytes;
          _isLoadingContent = false;
        });
      }
    } catch (e) {
      if (mounted) {
        String msg = e.toString();
        if (msg.contains("Decryption failed")) {
          msg = "This file was encrypted with another Passphrase. Tap Retry to try one for this file.";
        } else if (msg.contains("404") || msg.contains("not found")) {
          msg = "This file was not found on Telegram Cloud (the upload may not have finished). Please re-upload this file.";
        } else if (msg.contains("CircuitBreakerOpenException")) {
          msg = "Network connection is recovering. Please tap Retry in a few seconds.";
        }
        setState(() {
          _isLoadingContent = false;
          _contentError = msg;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;

    return Dialog(
      backgroundColor: AppColors.darkSurface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: AppColors.darkBorder),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 550,
          maxHeight: MediaQuery.of(context).size.height * 0.88,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Top Bar
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: FileUtils.getFileColor(item.extension).withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      FileUtils.getFileIcon(item.extension),
                      color: FileUtils.getFileColor(item.extension),
                      size: 22,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.name,
                          style: const TextStyle(
                            color: AppColors.textLight,
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          "${FileUtils.formatBytes(item.size)} • ${FileUtils.formatDate(item.uploadDate)}",
                          style: const TextStyle(color: AppColors.textMuted, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  if (widget.onDelete != null)
                    IconButton(
                      icon: const Icon(Icons.delete_outline_rounded, color: Colors.redAccent),
                      tooltip: "Delete File",
                      onPressed: () {
                        Navigator.of(context).pop();
                        widget.onDelete?.call();
                      },
                    ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, color: AppColors.textMuted),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),

            const Divider(height: 1, color: AppColors.darkBorder),

            // Main Preview Area
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Dynamic Content Previewer
                    ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: Container(
                        decoration: BoxDecoration(
                          color: AppColors.darkCard,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: AppColors.darkBorder),
                        ),
                        child: _buildPreviewContent(),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // Details
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: AppColors.darkCard.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: AppColors.darkBorder),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Icon(
                                item.isEncrypted ? Icons.lock_rounded : Icons.lock_open_rounded,
                                color: item.isEncrypted ? AppColors.accent : Colors.amber,
                                size: 16,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  item.isEncrypted
                                      ? "Encrypted with your passphrase"
                                      : "Not encrypted: added with a normal Telegram app",
                                  style: const TextStyle(
                                    color: AppColors.textLight,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          _buildMetaRow("Size", FileUtils.formatBytes(item.size)),
                          _buildMetaRow("Uploaded", item.uploadDate.toLocal().toString().substring(0, 16)),
                          if ((item.chunks?.length ?? 0) > 1) _buildMetaRow("Stored in", "${item.chunks!.length} parts"),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),

            const Divider(height: 1, color: AppColors.darkBorder),

            // Action Buttons
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.accent,
                        side: const BorderSide(color: AppColors.accent),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () {
                        Navigator.of(context).pop();
                        widget.onShare?.call();
                      },
                      icon: const Icon(Icons.share_rounded, size: 18),
                      label: const Text("Share & Link"),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primary,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () {
                        Navigator.of(context).pop();
                        widget.onDownload?.call();
                      },
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: const Text("Download"),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPreviewContent() {
    if (_isLoadingContent) {
      return Container(
        height: 260,
        color: const Color(0xFF151922),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 36,
                height: 36,
                child: CircularProgressIndicator(strokeWidth: 3, color: AppColors.accent),
              ),
              const SizedBox(height: 16),
              const Text(
                "Downloading and decrypting...",
                style: TextStyle(color: AppColors.textLight, fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              Text(
                FileUtils.formatBytes(widget.item.size),
                style: const TextStyle(color: AppColors.textMuted, fontSize: 11),
              ),
            ],
          ),
        ),
      );
    }

    if (_contentError != null && (_loadedBytes == null || _loadedBytes!.isEmpty)) {
      return Container(
        height: 220,
        color: const Color(0xFF151922),
        padding: const EdgeInsets.all(20),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cloud_off_rounded, color: AppColors.error, size: 40),
              const SizedBox(height: 10),
              Text(
                _contentError!,
                style: const TextStyle(color: AppColors.textMuted, fontSize: 12),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => _fetchFileContent(
                  forcePrompt: _contentError != null && _contentError!.contains("Passphrase"),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(
                  _contentError != null && _contentError!.contains("Passphrase")
                      ? "Enter Passphrase"
                      : "Retry Download",
                ),
                style: OutlinedButton.styleFrom(foregroundColor: AppColors.accent),
              ),
            ],
          ),
        ),
      );
    }

    final bytes = _loadedBytes;

    if (_preview == _Preview.image) {
      if (bytes != null && bytes.isNotEmpty) {
        return InteractiveViewer(
          maxScale: 4.0,
          child: Image.memory(
            bytes,
            fit: BoxFit.contain,
            height: 260,
            width: double.infinity,
          ),
        );
      } else {
        return Container(
          height: 260,
          color: const Color(0xFF151922),
          child: const Center(
            child: Icon(Icons.image_rounded, size: 64, color: AppColors.accent),
          ),
        );
      }
    } else if (_preview == _Preview.video) {
      return RealVideoPlayerWidget(
        videoId: widget.item.id,
        videoBytes: bytes,
        fileName: widget.item.name,
        extension: widget.item.extension,
      );
    } else if (_preview == _Preview.audio && bytes != null) {
      return AudioPlayer(bytes: bytes, name: widget.item.name, extension: widget.item.extension);
    } else if (_preview == _Preview.pdf && bytes != null) {
      return PdfView(bytes: bytes);
    } else if (_preview == _Preview.text) {
      String docText = "";
      if (bytes != null && bytes.isNotEmpty) {
        try {
          docText = utf8.decode(bytes);
        } catch (_) {
          docText = widget.item.previewText ?? "This file is not plain text. Download it to open it in another app.";
        }
      } else {
        docText = widget.item.previewText ?? "[Document not loaded yet — tap Retry or Download]";
      }

      return Container(
        height: 260,
        padding: const EdgeInsets.all(16),
        color: const Color(0xFF151922),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.article_rounded, size: 16, color: AppColors.primaryLight),
                  const SizedBox(width: 6),
                  const Text("Document Reader", style: TextStyle(color: AppColors.textMuted, fontSize: 11)),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.copy_rounded, size: 16, color: AppColors.textMuted),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: docText));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text("Document text copied to clipboard")),
                      );
                    },
                  ),
                ],
              ),
              const Divider(color: AppColors.darkBorder),
              SelectableText(
                docText,
                style: const TextStyle(
                  fontFamily: "monospace",
                  color: AppColors.textLight,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      );
    } else {
      return Container(
        height: 220,
        color: const Color(0xFF151922),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                FileUtils.getFileIcon(widget.item.extension),
                size: 56,
                color: FileUtils.getFileColor(widget.item.extension),
              ),
              const SizedBox(height: 12),
              Text(
                widget.item.name,
                style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                _preview == _Preview.tooLarge
                    ? "${FileUtils.formatBytes(widget.item.size)} is too large for a preview. Download it instead."
                    : "${FileUtils.formatBytes(widget.item.size)}. No preview for this type of file.",
                style: const TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }
  }

  Widget _buildMetaRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(color: AppColors.textMuted, fontSize: 11)),
          Text(
            value,
            style: const TextStyle(
              color: AppColors.textLight,
              fontSize: 11,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}
