import 'package:flutter/material.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../core/utils/file_utils.dart';
import '../../domain/models/drive_item.dart';

class FileCard extends StatelessWidget {
  final DriveItem item;
  final bool isGrid;
  final VoidCallback? onTap;
  final VoidCallback? onShareDirect;
  final VoidCallback? onDownload;
  final VoidCallback? onRename;
  final VoidCallback? onMove;
  final VoidCallback? onDelete;

  const FileCard({
    super.key,
    required this.item,
    this.isGrid = true,
    this.onTap,
    this.onShareDirect,
    this.onDownload,
    this.onRename,
    this.onMove,
    this.onDelete,
  });

  Widget _buildMenu({double? iconSize}) {
    PopupMenuItem<VoidCallback> entry(
      String label,
      IconData icon,
      VoidCallback? action, {
      Color iconColor = AppColors.textLight,
      Color textColor = AppColors.textLight,
    }) =>
        PopupMenuItem(
          value: () => action?.call(),
          child: Row(
            children: [
              Icon(icon, color: iconColor, size: 18),
              const SizedBox(width: 8),
              Text(label, style: TextStyle(color: textColor)),
            ],
          ),
        );

    return PopupMenuButton<VoidCallback>(
      icon: Icon(Icons.more_vert_rounded, color: AppColors.textMuted, size: iconSize),
      color: AppColors.darkCard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: AppColors.darkBorder),
      ),
      onSelected: (action) => action(),
      itemBuilder: (context) => [
        entry("Open & Preview", Icons.visibility_rounded, onTap, iconColor: AppColors.primaryLight),
        if (!item.isFolder) ...[
          entry(
            "Share & Privacy",
            item.isPublic ? Icons.public_rounded : Icons.lock_outline_rounded,
            onShareDirect,
            iconColor: item.isPublic ? AppColors.success : AppColors.accent,
          ),
          entry("Download", Icons.download_rounded, onDownload),
        ],
        entry("Rename", Icons.edit_rounded, onRename),
        entry("Move to...", Icons.drive_file_move_rounded, onMove),
        entry(
          "Delete",
          Icons.delete_outline_rounded,
          onDelete,
          iconColor: Colors.redAccent,
          textColor: Colors.redAccent,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final ext = item.extension.toLowerCase();
    final isImage = ["jpg", "jpeg", "png", "webp", "gif", "heic"].contains(ext);
    final isVideo = ["mp4", "mkv", "avi", "mov", "webm", "m4v"].contains(ext);
    final hasRealImage = isImage && item.rawBytes != null && item.rawBytes!.isNotEmpty;
    final hasThumbnail = item.thumbnailBytes != null && item.thumbnailBytes!.isNotEmpty;

    if (isGrid) {
      return InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Container(
          decoration: BoxDecoration(
            color: AppColors.darkCard,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: item.isPublic
                  ? AppColors.success.withValues(alpha: 0.3)
                  : AppColors.darkBorder,
            ),
          ),
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: item.isFolder
                          ? AppColors.primary.withValues(alpha: 0.2)
                          : FileUtils.getFileColor(item.extension).withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      item.isFolder ? Icons.folder_rounded : FileUtils.getFileIcon(item.extension),
                      color: item.isFolder
                          ? AppColors.primaryLight
                          : FileUtils.getFileColor(item.extension),
                      size: 24,
                    ),
                  ),
                  _buildMenu(iconSize: 20),
                ],
              ),
              if (hasThumbnail || hasRealImage || isVideo) ...[
                const SizedBox(height: 8),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      width: double.infinity,
                      color: Colors.black,
                      child: hasThumbnail
                          ? Stack(
                              alignment: Alignment.center,
                              fit: StackFit.expand,
                              children: [
                                Image.memory(
                                  item.thumbnailBytes!,
                                  fit: BoxFit.cover,
                                ),
                                if (isVideo)
                                  Container(
                                    color: Colors.black38,
                                    child: const Center(
                                      child: Icon(Icons.play_circle_fill_rounded, color: Colors.white, size: 28),
                                    ),
                                  ),
                              ],
                            )
                          : hasRealImage
                              ? Image.memory(
                                  item.rawBytes!,
                                  fit: BoxFit.cover,
                                )
                              : Container(
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      colors: [
                                        Colors.purple.shade900.withValues(alpha: 0.6),
                                        Colors.blue.shade900.withValues(alpha: 0.4),
                                      ],
                                    ),
                                  ),
                                  child: const Center(
                                    child: Icon(Icons.play_circle_fill_rounded, color: AppColors.accent, size: 28),
                                  ),
                                ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ] else ...[
                const Spacer(),
              ],
              Text(
                item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: AppColors.textLight,
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      item.isFolder ? "Folder" : FileUtils.formatBytes(item.size),
                      style: const TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 11,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (item.isPublic)
                    const Icon(Icons.link_rounded, color: AppColors.success, size: 14)
                  else if (!item.isFolder)
                    const Icon(Icons.shield_rounded, color: AppColors.accent, size: 14),
                ],
              ),
            ],
          ),
        ),
      );
    }

    // List View
    return ListTile(
      onTap: onTap,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: (hasThumbnail || hasRealImage)
          ? ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox(
                width: 44,
                height: 44,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.memory(
                      hasThumbnail ? item.thumbnailBytes! : item.rawBytes!,
                      fit: BoxFit.cover,
                    ),
                    if (isVideo)
                      Container(
                        color: Colors.black38,
                        child: const Center(
                          child: Icon(Icons.play_arrow_rounded, color: Colors.white, size: 22),
                        ),
                      ),
                  ],
                ),
              ),
            )
          : Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: item.isFolder
                    ? AppColors.primary.withValues(alpha: 0.2)
                    : FileUtils.getFileColor(item.extension).withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                item.isFolder ? Icons.folder_rounded : FileUtils.getFileIcon(item.extension),
                color: item.isFolder ? AppColors.primaryLight : FileUtils.getFileColor(item.extension),
                size: 22,
              ),
            ),
      title: Text(
        item.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: AppColors.textLight, fontWeight: FontWeight.w600, fontSize: 14),
      ),
      subtitle: Text(
        item.isFolder ? "Folder" : "${FileUtils.formatBytes(item.size)} • ${FileUtils.formatDate(item.uploadDate)}",
        style: const TextStyle(color: AppColors.textMuted, fontSize: 11),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: item.isPublic
                  ? AppColors.success.withValues(alpha: 0.15)
                  : AppColors.accent.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  item.isPublic ? Icons.public_rounded : Icons.lock_rounded,
                  color: item.isPublic ? AppColors.success : AppColors.accent,
                  size: 11,
                ),
                const SizedBox(width: 3),
                Text(
                  item.isPublic ? "Public" : "Private",
                  style: TextStyle(
                    color: item.isPublic ? AppColors.success : AppColors.accent,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          _buildMenu(),
        ],
      ),
    );
  }
}
