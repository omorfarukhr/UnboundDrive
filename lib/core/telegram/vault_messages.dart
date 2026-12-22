import '../../features/drive/domain/models/drive_item.dart';
import '../transfers/resumable_transfer_manager.dart';

/// Rules for how vault files map onto Telegram messages. Kept free of any
/// Telegram library so both backends share it and it can be unit tested.

const int _tdlibIdFactor = 1048576; // 2^20

/// TDLib reports a message as `serverId << 20`, the bridge reports `serverId`.
/// The app stores server IDs everywhere, so a vault opened on the web and on a
/// phone refers to the same message by the same number. Also accepts TDLib IDs
/// saved by older versions. (No bit shifts: they are 32-bit on the web.)
int toServerMessageId(int id) =>
    (id >= _tdlibIdFactor && id % _tdlibIdFactor == 0) ? id ~/ _tdlibIdFactor : id;

int toTdlibMessageId(int id) => toServerMessageId(id) * _tdlibIdFactor;

/// Compares file names the way they survive a round trip through a caption:
/// older bridge uploads lost Markdown characters (`my__file` became `myfile`).
bool vaultNamesMatch(String a, String b) => _looseName(a) == _looseName(b);

String _looseName(String name) => name.replaceAll(RegExp(r'[\s*_`~]+'), '').toLowerCase();

/// Points at one Telegram message of a vault file. Message IDs are only unique
/// within a chat, so [fileName] is always needed to recognise the message when
/// [chatId] is unknown (files saved by older versions).
class VaultMessageRef {
  final int messageId;
  final int? chatId;
  final String fileName;

  /// How many parts the app has for this file. Set it to refuse a message whose
  /// upload had a different number of parts, i.e. when some are missing.
  final int? partCount;

  const VaultMessageRef({
    required this.messageId,
    required this.chatId,
    required this.fileName,
    this.partCount,
  });
}

/// A Telegram message with a file attached, as reported by a backend.
class VaultMessage {
  final int messageId;
  final int chatId;
  final String caption;
  final String fileName;
  final int size;
  final DateTime date;
  final bool isPhoto;

  const VaultMessage({
    required this.messageId,
    required this.chatId,
    required this.caption,
    required this.fileName,
    required this.size,
    required this.date,
    this.isPhoto = false,
  });

  /// Whether this is the message [ref] points at. If the chat is unknown, the
  /// message has to hold the named file; a matching ID alone proves nothing.
  bool matches(VaultMessageRef ref) {
    final parsed = parseVaultMessage(this);
    if (parsed == null || messageId != toServerMessageId(ref.messageId)) return false;
    if (ref.partCount != null && ref.partCount != parsed.totalParts) return false;
    if (ref.chatId != null) return ref.chatId == chatId;
    return vaultNamesMatch(parsed.name, ref.fileName) ||
        (fileName.isNotEmpty && vaultNamesMatch(fileName, ref.fileName));
  }
}

/// What a scan saw in one chat.
class ChatScan {
  final int chatId;

  /// Every message seen, whether it is a vault file or not.
  final Set<int> messageIds;

  /// False if the scan stopped before the beginning of the chat.
  final bool complete;

  const ChatScan({required this.chatId, required this.messageIds, required this.complete});
}

class VaultScan {
  final List<VaultMessage> messages;
  final List<ChatScan> chats;

  const VaultScan({this.messages = const [], this.chats = const []});
}

/// Files whose messages should have been in the scan but were not, so they were
/// probably deleted elsewhere. Callers have to confirm that before acting on it.
List<DriveItem> missingFiles(List<DriveItem> items, VaultScan scan) {
  final chats = {for (final c in scan.chats) c.chatId: c};
  bool isMissing(ChunkRecord part) {
    final chat = chats[part.chatId];
    if (chat == null || !chat.complete || chat.messageIds.isEmpty) return false;
    final id = toServerMessageId(part.telegramMessageId);
    // Newer than everything in the scan: uploaded while it was running
    final newest = chat.messageIds.reduce((a, b) => a > b ? a : b);
    return id <= newest && !chat.messageIds.contains(id);
  }

  return items.where((i) {
    final parts = _locationsOf(i);
    return parts.isNotEmpty && parts.every(isMissing);
  }).toList();
}

class ParsedVaultMessage {
  final String name;
  final int partIndex;
  final int totalParts;
  final String? uploadId;

  /// False for files put into the chat with a normal Telegram app.
  final bool isEncrypted;

  const ParsedVaultMessage({
    required this.name,
    this.partIndex = 0,
    this.totalParts = 1,
    this.uploadId,
    this.isEncrypted = true,
  });
}

String buildVaultCaption({
  required String fileName,
  required int chunkIndex,
  required int totalChunks,
  required String uploadId,
}) {
  if (totalChunks == 1) return "#unbound_vault $fileName";
  return "#unbound_chunk $fileName [part ${chunkIndex + 1}/$totalChunks] #uid_$uploadId";
}

final RegExp _vaultTag = RegExp(r'#unbound_vault\s+(.+)$', dotAll: true);
final RegExp _chunkTag = RegExp(
  r'#unbound_chunk\s+(.+?)\s*\[part\s+(\d+)\s*/\s*(\d+)\](?:\s+#uid_([0-9a-z]+))?\s*$',
  dotAll: true,
);

/// Returns null for messages that are not user files (manifest, share copies).
ParsedVaultMessage? parseVaultMessage(VaultMessage msg) {
  final caption = msg.caption.trim();
  if (caption.contains("#unbound_manifest_v1") || caption.contains("#unbound_share")) return null;

  final chunk = _chunkTag.firstMatch(caption);
  if (chunk != null) {
    final part = int.parse(chunk.group(2)!);
    final total = int.parse(chunk.group(3)!);
    if (part < 1 || part > total) return null;
    return ParsedVaultMessage(
      name: chunk.group(1)!.trim(),
      partIndex: part - 1,
      totalParts: total,
      uploadId: chunk.group(4),
    );
  }

  String name = "";
  final vault = _vaultTag.firstMatch(caption);
  if (vault != null) {
    name = vault.group(1)!.trim();
  } else if (msg.fileName.isNotEmpty) {
    name = msg.fileName.replaceAll(".ubd", "");
  } else if (caption.isNotEmpty) {
    name = caption.split('\n').first.trim();
  } else if (msg.isPhoto) {
    name = "Photo_${msg.messageId}.jpg";
  }

  if (name.isEmpty || name == "vault_ledger" || name.startsWith("Telegram_File_")) return null;
  return ParsedVaultMessage(name: name, isEncrypted: vault != null);
}

/// A gap this long between two parts means they came from different uploads.
const Duration _maxPartGap = Duration(hours: 6);

class _UploadGroup {
  final String name;
  final int totalParts;
  final bool isEncrypted;
  final Map<int, VaultMessage> parts = {};
  DateTime lastDate;

  _UploadGroup(this.name, this.totalParts, this.lastDate, {this.isEncrypted = true});

  bool get isComplete => parts.length == totalParts;
}

/// Turns Telegram messages into files, newest first.
///
/// Every upload becomes its own file, even when names repeat. Uploads with
/// missing parts are left out: showing them would let the user download a
/// silently truncated file.
List<DriveItem> groupVaultMessages(Iterable<VaultMessage> messages) {
  final sorted = messages.toList()
    ..sort((a, b) {
      final byDate = a.date.compareTo(b.date);
      return byDate != 0 ? byDate : a.messageId.compareTo(b.messageId);
    });

  final groups = <_UploadGroup>[];
  final open = <String, _UploadGroup>{};

  for (final msg in sorted) {
    final parsed = parseVaultMessage(msg);
    if (parsed == null) continue;

    if (parsed.totalParts == 1) {
      groups.add(_UploadGroup(parsed.name, 1, msg.date, isEncrypted: parsed.isEncrypted)..parts[0] = msg);
      continue;
    }

    // Uploads made before upload IDs existed can only be told apart by order:
    // walking oldest to newest, a group is closed as soon as it is complete.
    final hasId = parsed.uploadId != null;
    final key = hasId
        ? "id:${parsed.uploadId}:${parsed.totalParts}"
        : "legacy:${parsed.totalParts}:${parsed.name}";

    var group = open[key];
    if (group == null || (!hasId && msg.date.difference(group.lastDate) > _maxPartGap)) {
      group = _UploadGroup(parsed.name, parsed.totalParts, msg.date);
      groups.add(group);
      open[key] = group;
    }
    group.parts[parsed.partIndex] = msg; // a repeated part is a retry
    group.lastDate = msg.date;
    if (!hasId && group.isComplete) open.remove(key);
  }

  return [
    for (final group in groups.reversed)
      if (group.isComplete) _toDriveItem(group),
  ];
}

DriveItem _toDriveItem(_UploadGroup group) {
  final chunks = [
    for (int i = 0; i < group.totalParts; i++)
      ChunkRecord(
        index: i,
        telegramMessageId: group.parts[i]!.messageId,
        chatId: group.parts[i]!.chatId,
        sha256Hash: "tg_verified",
        byteLength: group.parts[i]!.size,
      ),
  ];
  final first = chunks.first;
  return DriveItem(
    id: "tg_file_${first.chatId}_${first.telegramMessageId}",
    name: group.name,
    size: chunks.fold(0, (sum, c) => sum + c.byteLength),
    extension: group.name.contains(".") ? group.name.split(".").last.toLowerCase() : "",
    isEncrypted: group.isEncrypted,
    uploadDate: group.lastDate,
    telegramMessageId: first.telegramMessageId,
    chunks: chunks,
  );
}

/// Merges what Telegram reports into the files the app already knows.
///
/// Files are matched by the messages they are stored in, never by name, so two
/// files called `photo.jpg` in different folders both survive a sync. Nothing
/// in [current] is ever dropped, except an entry pointing at exactly the same
/// messages as another one.
List<DriveItem> mergeSyncedItems(List<DriveItem> current, List<DriveItem> synced) {
  final result = _withoutDuplicateEntries(current);

  final byMessageId = <int, Set<int>>{};
  for (int i = 0; i < result.length; i++) {
    for (final c in _locationsOf(result[i])) {
      byMessageId.putIfAbsent(toServerMessageId(c.telegramMessageId), () => {}).add(i);
    }
  }

  final claimed = <int>{};
  for (final item in synced) {
    final overlap = <int, int>{};
    for (final c in _locationsOf(item)) {
      for (final i in byMessageId[toServerMessageId(c.telegramMessageId)] ?? const <int>{}) {
        if (claimed.contains(i)) continue;
        if (_locationsOf(result[i]).any((e) => _sameMessage(e, result[i].storedName, c, item.storedName))) {
          overlap[i] = (overlap[i] ?? 0) + 1;
        }
      }
    }
    if (overlap.isEmpty) {
      result.add(item);
      continue;
    }
    final best = overlap.entries.reduce((a, b) => b.value > a.value ? b : a).key;
    claimed.add(best);
    result[best] = _updateFromSync(result[best], item);
  }
  return result;
}

List<ChunkRecord> _locationsOf(DriveItem item) {
  if (item.isFolder) return const [];
  final chunks = item.chunks;
  if (chunks != null && chunks.isNotEmpty) return chunks;
  final id = item.telegramMessageId;
  if (id == null) return const [];
  return [
    ChunkRecord(index: 0, telegramMessageId: id, sha256Hash: "tg_verified", byteLength: item.size),
  ];
}

bool _sameMessage(ChunkRecord a, String aName, ChunkRecord b, String bName) {
  if (toServerMessageId(a.telegramMessageId) != toServerMessageId(b.telegramMessageId)) {
    return false;
  }
  if (a.chatId != null && b.chatId != null) return a.chatId == b.chatId;
  return vaultNamesMatch(aName, bName);
}

bool _sameMessages(DriveItem a, DriveItem b) {
  final aLoc = _locationsOf(a);
  final bLoc = _locationsOf(b);
  return aLoc.isNotEmpty &&
      aLoc.length == bLoc.length &&
      aLoc.every((x) => bLoc.any((y) => _sameMessage(x, a.storedName, y, b.storedName)));
}

DriveItem _updateFromSync(DriveItem existing, DriveItem synced) {
  final known = _locationsOf(existing);
  final sameMessages = _sameMessages(existing, synced);

  // Records made while uploading carry real checksums, so they are the truth.
  if (sameMessages || known.every((c) => c.hasRealHash)) {
    final chatIds = {
      for (final c in synced.chunks!) toServerMessageId(c.telegramMessageId): c.chatId,
    };
    return existing.copyWith(
      isEncrypted: synced.isEncrypted,
      size: existing.size > 0 ? existing.size : synced.size,
      chunks: [
        for (final c in known)
          c.withChatId(c.chatId ?? chatIds[toServerMessageId(c.telegramMessageId)]),
      ],
    );
  }

  // An older sync recorded wrong or missing parts. Take the corrected parts and
  // drop bytes cached from the bad ones, but keep where the user filed it.
  return synced
      .copyWith(
        id: existing.id,
        privacy: existing.privacy,
        isLinkActive: existing.isLinkActive,
        directShareUrl: existing.directShareUrl,
        thumbnailBytes: existing.thumbnailBytes,
        previewText: existing.previewText,
      )
      .withPlaceOf(existing);
}

/// The same upload can be listed twice: once from a sync, once from the
/// restored manifest. Keeps the entry that knows more.
List<DriveItem> _withoutDuplicateEntries(List<DriveItem> items) {
  final result = <DriveItem>[];
  final byFirstMessage = <int, List<int>>{};
  for (final item in items) {
    final locations = _locationsOf(item);
    if (locations.isEmpty) {
      result.add(item);
      continue;
    }
    final slot = byFirstMessage.putIfAbsent(
      locations.map((c) => toServerMessageId(c.telegramMessageId)).reduce((a, b) => a < b ? a : b),
      () => [],
    );
    final i = slot.where((i) => _sameMessages(result[i], item)).firstOrNull;
    if (i == null) {
      slot.add(result.length);
      result.add(item);
      continue;
    }
    final other = result[i];
    final keepNew = other.id.startsWith("tg_file_") && !item.id.startsWith("tg_file_");
    final keep = keepNew ? item : other;
    final drop = keepNew ? other : item;
    result[i] = (drop.isNewerThan(keep) ? keep.withPlaceOf(drop) : keep).copyWith(
      rawBytes: keep.rawBytes ?? drop.rawBytes,
      thumbnailBytes: keep.thumbnailBytes ?? drop.thumbnailBytes,
      previewText: keep.previewText ?? drop.previewText,
    );
  }
  return result;
}
