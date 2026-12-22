import 'dart:typed_data';
import '../../../../core/transfers/resumable_transfer_manager.dart';

enum FilePrivacy {
  privateOnly,
  publicWithLink,
}

class DriveItem {
  final String id;
  final String name;
  final int size; // In bytes
  final String extension;
  final DateTime uploadDate;
  final bool isFolder;
  final bool isEncrypted;
  final int? telegramMessageId;
  final String? directShareUrl;
  final String? localCachedPath;
  final FilePrivacy privacy;
  final bool isLinkActive;
  final int downloadCount;
  final List<ChunkRecord>? chunks;
  final Uint8List? rawBytes;
  final String? previewText;
  final String? parentFolderId;
  final String? sha256Checksum;
  final Uint8List? thumbnailBytes;

  /// The name in the Telegram messages, set once the user renames the file.
  /// Renaming only changes the encrypted file list, never the messages.
  final String? telegramName;

  /// Last rename, move or share change. Decides which device's version wins.
  final DateTime? modifiedAt;

  const DriveItem({
    required this.id,
    required this.name,
    required this.size,
    required this.extension,
    required this.uploadDate,
    this.isFolder = false,
    this.isEncrypted = false,
    this.telegramMessageId,
    this.directShareUrl,
    this.localCachedPath,
    this.privacy = FilePrivacy.privateOnly,
    this.isLinkActive = false,
    this.downloadCount = 0,
    this.chunks,
    this.rawBytes,
    this.previewText,
    this.parentFolderId,
    this.sha256Checksum,
    this.thumbnailBytes,
    this.telegramName,
    this.modifiedAt,
  });

  /// Name to look for in Telegram, which may differ from what the user sees.
  String get storedName => telegramName ?? name;

  bool isNewerThan(DriveItem other) =>
      modifiedAt != null && (other.modifiedAt == null || modifiedAt!.isAfter(other.modifiedAt!));

  bool get isPublic => privacy == FilePrivacy.publicWithLink && isLinkActive;

  DriveItem copyWith({
    String? id,
    String? name,
    int? size,
    String? extension,
    DateTime? uploadDate,
    bool? isFolder,
    bool? isEncrypted,
    int? telegramMessageId,
    String? directShareUrl,
    String? localCachedPath,
    FilePrivacy? privacy,
    bool? isLinkActive,
    int? downloadCount,
    List<ChunkRecord>? chunks,
    Uint8List? rawBytes,
    String? previewText,
    String? parentFolderId,
    String? sha256Checksum,
    Uint8List? thumbnailBytes,
    String? telegramName,
    DateTime? modifiedAt,
    bool dropBytes = false,
  }) {
    return DriveItem(
      id: id ?? this.id,
      name: name ?? this.name,
      size: size ?? this.size,
      extension: extension ?? this.extension,
      uploadDate: uploadDate ?? this.uploadDate,
      isFolder: isFolder ?? this.isFolder,
      isEncrypted: isEncrypted ?? this.isEncrypted,
      telegramMessageId: telegramMessageId ?? this.telegramMessageId,
      directShareUrl: directShareUrl ?? this.directShareUrl,
      localCachedPath: localCachedPath ?? this.localCachedPath,
      privacy: privacy ?? this.privacy,
      isLinkActive: isLinkActive ?? this.isLinkActive,
      downloadCount: downloadCount ?? this.downloadCount,
      chunks: chunks ?? this.chunks,
      rawBytes: dropBytes ? null : rawBytes ?? this.rawBytes,
      previewText: previewText ?? this.previewText,
      parentFolderId: parentFolderId ?? this.parentFolderId,
      sha256Checksum: sha256Checksum ?? this.sha256Checksum,
      thumbnailBytes: thumbnailBytes ?? this.thumbnailBytes,
      telegramName: telegramName ?? this.telegramName,
      modifiedAt: modifiedAt ?? this.modifiedAt,
    );
  }

  /// Takes over what the user chose for [other]: its name and its folder.
  /// Unlike [copyWith] this can also move an item back to the top level.
  DriveItem withPlaceOf(DriveItem other) => DriveItem(
        id: id,
        name: other.name,
        size: size,
        extension: other.extension,
        uploadDate: uploadDate,
        isFolder: isFolder,
        isEncrypted: isEncrypted,
        telegramMessageId: telegramMessageId,
        directShareUrl: directShareUrl,
        localCachedPath: localCachedPath,
        privacy: privacy,
        isLinkActive: isLinkActive,
        downloadCount: downloadCount,
        chunks: chunks,
        rawBytes: rawBytes,
        previewText: previewText,
        parentFolderId: other.parentFolderId,
        sha256Checksum: sha256Checksum,
        thumbnailBytes: thumbnailBytes,
        telegramName: other.telegramName ?? (other.name == storedName ? null : storedName),
        modifiedAt: other.modifiedAt,
      );

  DriveItem renamed(String newName, DateTime now) => copyWith(
        name: newName,
        extension: isFolder || !newName.contains('.') ? '' : newName.split('.').last,
        telegramName: isFolder ? null : storedName,
        modifiedAt: now,
      );

  DriveItem movedTo(String? folderId, DateTime now) => withPlaceOf(DriveItem(
        id: id,
        name: name,
        size: size,
        extension: extension,
        uploadDate: uploadDate,
        telegramName: telegramName,
        parentFolderId: folderId,
        modifiedAt: now,
      ));
}
