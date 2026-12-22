import 'dart:convert';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/core/network/circuit_breaker.dart';
import 'package:unbounddrive/core/network/load_balanced_transfer_pool.dart';
import 'package:unbounddrive/core/security/hardware_security_manager.dart';
import 'package:unbounddrive/core/security/isolate_crypto_worker.dart';
import 'package:unbounddrive/core/security/secure_vault_manifest.dart';
import 'package:unbounddrive/core/security/zero_knowledge_crypto.dart';
import 'package:unbounddrive/core/transfers/resumable_transfer_manager.dart';
import 'package:unbounddrive/core/transfers/upload_journal.dart';
import 'package:unbounddrive/features/drive/domain/models/drive_item.dart';

void main() {
  group('Security & Cryptography Engine Tests', () {
    test('Argon2id derivation produces 256-bit key', () async {
      final salt = ZeroKnowledgeCrypto.generateSecureSalt(32);
      expect(salt.length, equals(32));

      final keyBytes = await IsolateCryptoWorker.deriveKeyArgon2id(
        passphrase: "TopSecretPassword123!",
        salt: salt,
        memoryCostKb: 256, // small cost for fast test
        timeCost: 1,
      );

      expect(keyBytes.length, equals(32));
    });

    test('ZeroKnowledgeCrypto tamper detection rejects manipulated envelopes', () {
      final salt = ZeroKnowledgeCrypto.generateSecureSalt();
      final key = ZeroKnowledgeCrypto.deriveMasterKey(
        masterPassphrase: "MyVaultPassword!",
        salt: salt,
      );

      final originalData = utf8.encode("Sensitive User Document Confidential");
      final envelope = ZeroKnowledgeCrypto.sealEnvelope(
        payload: Uint8List.fromList(originalData),
        key: key,
      );

      expect(envelope.length, greaterThan(52));
      // First 4 bytes are magic 'UBD1'
      expect(utf8.decode(envelope.sublist(0, 4)), equals("UBD1"));

      // Decrypt authentic envelope -> should match original
      final decrypted = ZeroKnowledgeCrypto.openEnvelope(
        envelopeBytes: envelope,
        key: key,
      );
      expect(utf8.decode(decrypted), equals("Sensitive User Document Confidential"));

      // Tamper with 1 byte in the ciphertext
      final tampered = Uint8List.fromList(envelope);
      tampered[tampered.length - 1] ^= 0xFF;

      // Must throw SecurityException due to HMAC-SHA256 integrity check
      expect(
        () => ZeroKnowledgeCrypto.openEnvelope(envelopeBytes: tampered, key: key),
        throwsA(isA<SecurityException>()),
      );
    });

    test('SecureVaultManifest serializes and deserializes chunk records', () {
      final salt = ZeroKnowledgeCrypto.generateSecureSalt();
      final key = ZeroKnowledgeCrypto.deriveMasterKey(
        masterPassphrase: "VaultMasterKey123",
        salt: salt,
      );

      final originalManifest = SecureVaultManifest(
        lastUpdated: DateTime.now(),
        channelId: -1001234567,
        items: [
          DriveItem(
            id: "file_test_1",
            name: "database_backup.tar.gz",
            size: 104857600,
            extension: "gz",
            uploadDate: DateTime.now(),
            isEncrypted: true,
            chunks: const [
              ChunkRecord(index: 0, telegramMessageId: 101, sha256Hash: "hash_0", byteLength: 52428800),
              ChunkRecord(index: 1, telegramMessageId: 102, sha256Hash: "hash_1", byteLength: 52428800),
            ],
          )
        ],
      );

      final encryptedEnvelope = originalManifest.exportEncryptedManifest(key);
      expect(encryptedEnvelope.isNotEmpty, isTrue);

      final restored = SecureVaultManifest.importEncryptedManifest(
        envelopeBytes: encryptedEnvelope,
        masterKey: key,
      );

      expect(restored.items.length, equals(1));
      expect(restored.items.first.name, equals("database_backup.tar.gz"));
      expect(restored.items.first.chunks?.length, equals(2));
      expect(restored.items.first.chunks?.first.telegramMessageId, equals(101));
    });
  });

  group('Fault Tolerance & Circuit Breaker Tests', () {
    test('Circuit breaker trips to open after consecutive failures', () async {
      final breaker = CircuitBreaker(
        serviceName: "TestService",
        failureThreshold: 2,
        resetTimeout: const Duration(seconds: 1),
      );

      expect(breaker.state, equals(CircuitState.closed));

      // 1st failure
      try {
        await breaker.execute(() async => throw Exception("Network timeout"));
      } catch (_) {}
      expect(breaker.state, equals(CircuitState.closed));

      // 2nd failure -> trips open!
      try {
        await breaker.execute(() async => throw Exception("Connection refused"));
      } catch (_) {}
      expect(breaker.state, equals(CircuitState.open));

      // Next call fails fast without hitting network
      expect(
        () => breaker.execute(() async => "Should not run"),
        throwsA(isA<CircuitBreakerOpenException>()),
      );
    });

    test('Circuit breaker parses Telegram FloodWait and applies backoff', () async {
      final breaker = CircuitBreaker(serviceName: "FloodWaitBreaker");

      try {
        await breaker.execute(() async {
          throw Exception("Telegram rate limit: Wait 5 seconds.");
        });
      } catch (_) {}

      expect(breaker.state, equals(CircuitState.open));
      expect(breaker.isOpen, isTrue);
    });
  });

  group('Scalability & Load Balancing Pool Tests', () {
    test('LoadBalancedTransferPool processes chunks with concurrency limit', () async {
      final pool = LoadBalancedTransferPool(maxConcurrentWorkers: 2, enableAdaptiveTuning: false);
      final dummyChunks = List<Uint8List>.generate(4, (i) => Uint8List.fromList([i]));

      int activeAtPeak = 0;
      int currentActive = 0;

      final results = await pool.processChunks<int>(
        chunks: dummyChunks,
        task: (index, data) async {
          currentActive++;
          if (currentActive > activeAtPeak) {
            activeAtPeak = currentActive;
          }
          await Future.delayed(const Duration(milliseconds: 30));
          currentActive--;
          return index * 10;
        },
      );

      expect(results, equals([0, 10, 20, 30]));
      expect(activeAtPeak, lessThanOrEqualTo(2));
    });

    test('PendingUpload tracks progress and survives saving', () {
      final upload = PendingUpload(
        fileName: "archive.zip",
        totalBytes: 1000,
        chunkSize: 500,
        sha256: "abc",
        uploadId: "u1",
        startedAt: DateTime(2026),
      );
      expect(upload.progress, equals(0.0));

      final half = upload.withCompleted(const {
        1: ChunkRecord(index: 1, telegramMessageId: 50, chatId: -1, sha256Hash: "hash1", byteLength: 500),
      });
      expect(half.progress, equals(0.5));

      final restored = PendingUpload.fromJson(jsonDecode(jsonEncode(half.toJson())) as Map<String, dynamic>);
      expect(restored.key, equals(upload.key));
      expect(restored.uploadId, equals("u1"));
      expect(restored.completed[1]?.telegramMessageId, equals(50));
      expect(restored.completed[1]?.chatId, equals(-1));
    });

    test('SecureVaultManifest serializes all rich metadata (thumbnail, sha256, folder, preview)', () {
      final sampleThumb = Uint8List.fromList([1, 2, 3, 4, 5]);
      final item = DriveItem(
        id: "test_item_1",
        name: "document.pdf",
        size: 1024,
        extension: "pdf",
        uploadDate: DateTime(2026, 1, 1),
        parentFolderId: "folder_123",
        sha256Checksum: "abcd1234efgh",
        previewText: "Sample preview content",
        thumbnailBytes: sampleThumb,
      );

      final manifest = SecureVaultManifest(
        lastUpdated: DateTime(2026, 1, 1),
        channelId: -100123456789,
        items: [item],
      );

      final json = manifest.toJson();
      final restored = SecureVaultManifest.fromJson(json);

      expect(restored.items.length, equals(1));
      final rItem = restored.items.first;
      expect(rItem.id, equals("test_item_1"));
      expect(rItem.parentFolderId, equals("folder_123"));
      expect(rItem.sha256Checksum, equals("abcd1234efgh"));
      expect(rItem.previewText, equals("Sample preview content"));
      expect(rItem.thumbnailBytes, equals(sampleThumb));
    });

    test('Files encrypted by the Raspberry Pi gateway open in the app', () async {
      // The same key is checked in embedded/test_gateway.py. Changing the derivation
      // on one side only would make uploaded files unreadable.
      final key = await IsolateCryptoWorker.deriveKeyArgon2id(
        passphrase: 'গোপন passphrase',
        salt: HardwareSecurityManager.getAccountSalt('+1 (555) 0100'),
      );
      String hex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      expect(hex(key), '09e1110f0a4c2f7598bd135f7dcaf4bb539304d5bb43a5dd3f545717203b3590');

      const envelope = '5542443150b27b8d12e3ec7a130488f8cd72a5fb9fd69c90c38734ceb83043f33b4ef6ef397b7db10a6f1066c2'
          '972fe886e4250d105b458588e29e9823d35680ce7445f3ef7c7b32588238c1dcb7c217552f6f1f';
      final plaintext = ZeroKnowledgeCrypto.openEnvelope(
        envelopeBytes: Uint8List.fromList([
          for (int i = 0; i < envelope.length; i += 2) int.parse(envelope.substring(i, i + 2), radix: 16),
        ]),
        key: enc.Key(key),
      );
      expect(utf8.decode(plaintext), 'পাই থেকে');
    });

    test('Deterministic account salt matches regardless of + prefix', () {
      final s1 = HardwareSecurityManager.getAccountSalt("+15555550100");
      final s2 = HardwareSecurityManager.getAccountSalt("15555550100");
      expect(s1.length, equals(32));
      expect(s1, equals(s2));
    });

    test('ResumableTransferManager decrypts tg_verified chunk & throws on wrong key', () async {
      final salt = HardwareSecurityManager.getAccountSalt("+15555550100");
      final rightKeyBytes = await IsolateCryptoWorker.deriveKeyArgon2id(
        passphrase: "RightPassphrase123",
        salt: salt,
        memoryCostKb: 256,
        timeCost: 1,
      );
      final wrongKeyBytes = await IsolateCryptoWorker.deriveKeyArgon2id(
        passphrase: "WrongPassphrase999",
        salt: salt,
        memoryCostKb: 256,
        timeCost: 1,
      );

      final plaintext = Uint8List.fromList(utf8.encode("Real MP4 Binary Payload Check"));
      final envelope = await IsolateCryptoWorker.sealEnvelope(
        payload: plaintext,
        keyBytes: rightKeyBytes,
      );

      final mgr = ResumableTransferManager();
      const records = [
        ChunkRecord(
          index: 0,
          telegramMessageId: 42,
          sha256Hash: "tg_verified",
          byteLength: 100,
        ),
      ];

      final decrypted = await mgr.executeResumableDownload(
        chunkRecords: records,
        masterKey: enc.Key(rightKeyBytes),
        downloadFn: (_) async => envelope,
      );
      expect(decrypted, equals(plaintext));

      await expectLater(
        () => mgr.executeResumableDownload(
          chunkRecords: records,
          masterKey: enc.Key(wrongKeyBytes),
          downloadFn: (_) async => envelope,
        ),
        throwsA(isA<StateError>()),
      );
    });
  });
}
