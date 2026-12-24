import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unbounddrive/core/security/secure_vault_manifest.dart';
import 'package:unbounddrive/core/security/zero_knowledge_crypto.dart';
import 'package:unbounddrive/core/telegram/http_bridge_backend.dart';
import 'package:unbounddrive/core/telegram/vault_messages.dart';
import 'package:unbounddrive/core/transfers/resumable_transfer_manager.dart';
import 'package:unbounddrive/features/drive/data/vault_storage_service.dart';
import 'package:unbounddrive/features/drive/domain/models/drive_item.dart';
import 'package:unbounddrive/features/drive/presentation/controllers/drive_controller.dart';

const vault = -1001234567890;
const saved = 777;
final hashA = 'a' * 64;

VaultMessage msg(int id, String caption, {int chat = vault, int minute = 0, String fileName = ''}) =>
    VaultMessage(
      messageId: id,
      chatId: chat,
      caption: caption,
      fileName: fileName,
      size: 100,
      date: DateTime(2026, 1, 1).add(Duration(minutes: minute)),
    );

DriveItem file(String id, String name, List<ChunkRecord> chunks, {String? folder}) => DriveItem(
      id: id,
      name: name,
      size: 50,
      extension: 'jpg',
      uploadDate: DateTime(2026, 1, 1),
      telegramMessageId: chunks.first.telegramMessageId,
      parentFolderId: folder,
      chunks: chunks,
    );

ChunkRecord chunk(int id, {int index = 0, int? chat = vault, String hash = 'tg_verified'}) =>
    ChunkRecord(index: index, telegramMessageId: id, chatId: chat, sha256Hash: hash, byteLength: 50);

List<int> ids(DriveItem item) => item.chunks!.map((c) => c.telegramMessageId).toList();

/// Records what the controller asks for instead of talking to Telegram.
class FakeBackend extends HttpBridgeBackend {
  List<VaultMessage> remote = [];
  List<VaultMessageRef> deleted = [];
  Map<int, Uint8List> stored = {};

  @override
  Future<VaultScan> scanVault({String? userPhone}) async => VaultScan(messages: remote);

  @override
  Future<bool> deleteMessages({required List<VaultMessageRef> messages, String? userPhone}) async {
    deleted = messages;
    return true;
  }

  @override
  Future<Uint8List> downloadChunk({
    required VaultMessageRef message,
    String? userPhone,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async =>
      stored[message.messageId]!;
}

void main() {
  group('Grouping messages into files', () {
    test('a newer shorter version does not pick up parts of the older one', () {
      final files = groupVaultMessages([
        for (int i = 0; i < 5; i++) msg(10 + i, '#unbound_chunk v.mp4 [part ${i + 1}/5]', minute: i),
        for (int i = 0; i < 3; i++) msg(20 + i, '#unbound_chunk v.mp4 [part ${i + 1}/3]', minute: 60 + i),
      ]);
      expect(files.map(ids), [
        [20, 21, 22],
        [10, 11, 12, 13, 14],
      ]);
    });

    test('a single-file version does not pick up parts of an older one', () {
      final files = groupVaultMessages([
        msg(10, '#unbound_chunk v.mp4 [part 1/2]'),
        msg(11, '#unbound_chunk v.mp4 [part 2/2]', minute: 1),
        msg(20, '#unbound_vault v.mp4', minute: 60),
      ]);
      expect(files.map(ids), [
        [20],
        [10, 11],
      ]);
    });

    test('upload IDs separate interleaved uploads of the same name and size', () {
      String cap(int part, String uid) =>
          buildVaultCaption(fileName: 'v.mp4', chunkIndex: part, totalChunks: 2, uploadId: uid);
      final files = groupVaultMessages([
        msg(1, cap(0, 'aa')),
        msg(2, cap(1, 'bb'), minute: 1),
        msg(3, cap(0, 'bb'), minute: 2),
        msg(4, cap(1, 'aa'), minute: 3),
      ]);
      expect(files.map(ids), unorderedEquals([
        [1, 4],
        [3, 2],
      ]));
    });

    test('parts are ordered by part number, not by arrival', () {
      final files = groupVaultMessages([
        msg(1, '#unbound_chunk v.mp4 [part 3/3]'),
        msg(2, '#unbound_chunk v.mp4 [part 1/3]', minute: 1),
        msg(3, '#unbound_chunk v.mp4 [part 2/3]', minute: 2),
      ]);
      expect(ids(files.single), [2, 3, 1]);
    });

    test('an upload with missing parts is not offered as a file', () {
      expect(
        groupVaultMessages([
          msg(1, '#unbound_chunk v.mp4 [part 1/3]'),
          msg(3, '#unbound_chunk v.mp4 [part 3/3]', minute: 1),
        ]),
        isEmpty,
      );
    });

    test('a part sent twice by a retry still gives one complete file', () {
      final files = groupVaultMessages([
        msg(1, '#unbound_chunk v.mp4 [part 1/3]'),
        msg(2, '#unbound_chunk v.mp4 [part 2/3]', minute: 1),
        msg(3, '#unbound_chunk v.mp4 [part 2/3]', minute: 2),
        msg(4, '#unbound_chunk v.mp4 [part 3/3]', minute: 3),
      ]);
      expect(ids(files.single), [1, 3, 4]);
    });

    test('parts that fell back to Saved Messages stay with their upload', () {
      final files = groupVaultMessages([
        msg(1, '#unbound_chunk v.mp4 [part 1/2] #uid_x1'),
        msg(900, '#unbound_chunk v.mp4 [part 2/2] #uid_x1', chat: saved, minute: 1),
      ]);
      expect(files.single.chunks!.map((c) => c.chatId), [vault, saved]);
    });

    test('manifest and share copies are not files', () {
      expect(
        groupVaultMessages([
          msg(1, '#unbound_manifest_v1', fileName: 'vault_ledger.ubd'),
          msg(2, '#unbound_share abc a.pdf [part 1/1]'),
        ]),
        isEmpty,
      );
    });

    test('names that look like a part marker are kept', () {
      final caption = buildVaultCaption(
          fileName: 'talk [part 1/2].mp4', chunkIndex: 0, totalChunks: 1, uploadId: 'a');
      expect(groupVaultMessages([msg(1, caption)]).single.name, 'talk [part 1/2].mp4');
    });
  });

  group('Recognising a message', () {
    test('the same ID in another chat is not the file', () {
      const ref = VaultMessageRef(messageId: 25, chatId: vault, fileName: 'a.pdf');
      expect(msg(25, '#unbound_vault a.pdf').matches(ref), isTrue);
      expect(msg(25, '#unbound_vault a.pdf', chat: saved).matches(ref), isFalse);
    });

    test('without a known chat the file name has to match', () {
      const ref = VaultMessageRef(messageId: 25, chatId: null, fileName: 'a.pdf');
      expect(msg(25, '#unbound_vault a.pdf').matches(ref), isTrue);
      expect(msg(25, 'family photo', chat: saved, fileName: 'x.jpg').matches(ref), isFalse);
      expect(msg(25, '#unbound_vault b.pdf').matches(ref), isFalse);
    });

    test('a file saved with too few parts is refused', () {
      final part = msg(1, '#unbound_chunk v.mp4 [part 1/3]');
      VaultMessageRef ref(int parts) =>
          VaultMessageRef(messageId: 1, chatId: vault, fileName: 'v.mp4', partCount: parts);
      expect(part.matches(ref(2)), isFalse);
      expect(part.matches(ref(3)), isTrue);
    });

    test('TDLib and bridge IDs refer to the same message', () {
      expect(toServerMessageId(25 * 1048576), 25);
      expect(toServerMessageId(25), 25);
      expect(toTdlibMessageId(25), 25 * 1048576);
      expect(toTdlibMessageId(25 * 1048576), 25 * 1048576);
    });
  });

  group('Merging a sync into known files', () {
    test('same-named files in different folders both survive', () {
      final current = [
        file('a', 'photo.jpg', [chunk(1, hash: hashA)], folder: 'X'),
        file('b', 'photo.jpg', [chunk(2, hash: hashA)], folder: 'Y'),
      ];
      final synced = groupVaultMessages([
        msg(1, '#unbound_vault photo.jpg'),
        msg(2, '#unbound_vault photo.jpg', minute: 1),
      ]);
      final merged = mergeSyncedItems(current, synced);
      expect(merged.map((i) => (i.id, i.parentFolderId, ids(i).single)), [('a', 'X', 1), ('b', 'Y', 2)]);
      expect(merged.every((i) => i.chunks!.single.hasRealHash), isTrue);
    });

    test('a folder with the same name does not hide a file', () {
      final folder = DriveItem(
          id: 'f', name: 'notes', size: 0, extension: '', isFolder: true, uploadDate: DateTime(2026));
      final merged = mergeSyncedItems([folder], groupVaultMessages([msg(1, '#unbound_vault notes')]));
      expect(merged.length, 2);
    });

    test('files missing from the sync are kept', () {
      final current = [file('a', 'old.jpg', [chunk(1)])];
      expect(mergeSyncedItems(current, groupVaultMessages([msg(2, '#unbound_vault new.jpg')])).length, 2);
    });

    test('records from older versions are recognised and get their chat', () {
      final current = [
        file('web', 'my__file.jpg', [chunk(5, chat: null)]),
        file('phone', 'b.jpg', [chunk(6 * 1048576, chat: null, hash: hashA)]),
      ];
      final merged = mergeSyncedItems(current, groupVaultMessages([
        msg(5, '#unbound_vault myfile.jpg'),
        msg(6, '#unbound_vault b.jpg', minute: 1),
      ]));
      expect(merged.map((i) => i.id), ['web', 'phone']);
      expect(merged.every((i) => i.chunks!.single.chatId == vault), isTrue);
    });

    test('parts mixed up by an older sync are repaired', () {
      final current = [
        file('a', 'v.mp4', [
          for (final (i, id) in [20, 21, 22, 13, 14].indexed) chunk(id, index: i, chat: null),
        ], folder: 'X').copyWith(rawBytes: Uint8List(3)),
      ];
      final merged = mergeSyncedItems(current, groupVaultMessages([
        for (int i = 0; i < 5; i++) msg(10 + i, '#unbound_chunk v.mp4 [part ${i + 1}/5]', minute: i),
        for (int i = 0; i < 3; i++) msg(20 + i, '#unbound_chunk v.mp4 [part ${i + 1}/3]', minute: 60 + i),
      ]));
      expect(merged.map(ids), [
        [20, 21, 22],
        [10, 11, 12, 13, 14],
      ]);
      expect(merged.first.parentFolderId, 'X');
      expect(merged.first.rawBytes, isNull);
    });

    test('one upload listed by both sync and manifest becomes one entry', () {
      final merged = mergeSyncedItems([
        file('tg_file_5', 'a.jpg', [chunk(5, chat: null)]),
        file('file_123', 'a.jpg', [chunk(5, hash: hashA)], folder: 'X'),
      ], const []);
      expect(merged.single.id, 'file_123');
      expect(merged.single.parentFolderId, 'X');
    });

    test('the cloud manifest keeps folders but not photo bytes', () {
      final key = enc.Key(Uint8List(32));
      final photo = file('a', 'photo.jpg', [chunk(1, hash: hashA)], folder: 'X')
          .copyWith(thumbnailBytes: Uint8List(1024 * 1024));
      final envelope = SecureVaultManifest(lastUpdated: DateTime(2026), channelId: vault, items: [photo])
          .exportEncryptedManifest(key);
      expect(envelope.length, lessThan(2000));
      final restored =
          SecureVaultManifest.importEncryptedManifest(envelopeBytes: envelope, masterKey: key).items.single;
      expect((restored.parentFolderId, restored.chunks!.single.chatId), ('X', vault));
    });

    test('chat IDs survive saving and loading', () {
      expect(ChunkRecord.fromJson(chunk(5).toJson()).chatId, vault);
    });
  });

  group('Through the app', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
    });
    TestWidgetsFlutterBinding.ensureInitialized();

    test('delete names the exact chat and file of every part', () async {
      final backend = FakeBackend()
        ..remote = [
          msg(1, '#unbound_chunk v.mp4 [part 1/2] #uid_x1'),
          msg(900, '#unbound_chunk v.mp4 [part 2/2] #uid_x1', chat: saved, minute: 1),
          msg(2, '#unbound_vault other.pdf', minute: 2),
        ];
      final container = ProviderContainer(overrides: [
        vaultStorageServiceProvider.overrideWithValue(VaultStorageService(backend: backend)),
      ]);
      addTearDown(container.dispose);
      final controller = container.read(driveControllerProvider.notifier);
      await controller.loadAccountFiles('+100');
      final target = container.read(driveControllerProvider).firstWhere((i) => i.name == 'v.mp4');
      await controller.deleteItem(target.id, userPhone: '+100');
      expect(backend.deleted.map((r) => (r.chatId, r.messageId, r.fileName)),
          [(vault, 1, 'v.mp4'), (saved, 900, 'v.mp4')]);
      expect(container.read(driveControllerProvider).map((i) => i.name), ['other.pdf']);
    });

    test('a file with a missing part gives an error, not a broken file', () async {
      final key = enc.Key(Uint8List(32));
      final backend = FakeBackend();
      for (final id in [1, 2, 3]) {
        backend.stored[id] = ZeroKnowledgeCrypto.sealEnvelope(payload: Uint8List.fromList([id]), key: key);
      }
      final service = VaultStorageService(backend: backend);
      final whole = file('a', 'v.mp4', [chunk(3, index: 2), chunk(1), chunk(2, index: 1)]);
      expect(await service.downloadFile(item: whole, masterKey: key), [1, 2, 3]);

      final broken = file('b', 'v.mp4', [chunk(1), chunk(3, index: 2)]);
      await expectLater(service.downloadFile(item: broken, masterKey: key), throwsStateError);
    });
  });
}
