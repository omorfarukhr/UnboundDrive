// Runs on an Android device or emulator:
//   flutter test integration_test/native_crypto_test.dart
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:unbounddrive/core/platform/native_crypto.dart';
import 'package:unbounddrive/core/security/isolate_crypto_worker.dart';
import 'package:unbounddrive/core/security/zero_knowledge_crypto.dart';
import 'package:unbounddrive/core/transfers/upload_source.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final key = Uint8List.fromList(List.generate(32, (i) => i * 7));
  Uint8List bytes(int length) => Uint8List.fromList(List.generate(length, (i) => (i * 31 + i ~/ 999) & 255));
  late Directory folder;

  setUpAll(() async => folder = await (await getTemporaryDirectory()).createTemp('crypto_test'));
  tearDownAll(() => folder.delete(recursive: true));

  testWidgets('blocks from the middle can be decrypted, and changes are noticed', (tester) async {
    final data = bytes(100000);
    final part = await (await FileSource.open((await File('${folder.path}/plain').writeAsBytes(data)).path)).seal(0, 100000, key);
    final sealed = await part.bytes();
    const header = 52;
    expect(
      await NativeCrypto.decryptBlocks(
        Uint8List.sublistView(sealed, header + 1600, header + 4800),
        key: key,
        iv: Uint8List.sublistView(sealed, header + 1584, header + 1600),
      ),
      data.sublist(1600, 4800),
    );
    expect(await NativeCrypto.verify(path: part.path!, key: key), isTrue);
    expect(await NativeCrypto.verify(path: part.path!, key: Uint8List(32)), isFalse);
    sealed[70000] ^= 1;
    await File(part.path!).writeAsBytes(sealed);
    expect(await NativeCrypto.verify(path: part.path!, key: key), isFalse);
    await part.dispose();
  });

  Future<FileSource> source(Uint8List data) async =>
      FileSource.open((await File('${folder.path}/source').writeAsBytes(data)).path);

  testWidgets('the envelope is the same as the one made in Dart', (tester) async {
    for (final length in [1, 15, 16, 17, 1 << 18, (1 << 18) + 1, 3000000]) {
      final data = bytes(length);
      final file = await source(data);
      expect(await file.sha256(), sha256.convert(data).toString());
      final part = await file.seal(0, length, key);
      expect(part.path, isNotNull);
      expect(part.sha256, sha256.convert(data).toString());
      final envelope = await part.bytes();
      expect(ZeroKnowledgeCrypto.openEnvelope(envelopeBytes: envelope, key: enc.Key(key)), data);
      expect(await NativeCrypto.open(envelope: envelope, key: key), data);
      expect(
        await NativeCrypto.open(envelope: ZeroKnowledgeCrypto.sealEnvelope(payload: data, key: enc.Key(key)), key: key),
        data,
      );
      await part.dispose();
      expect(File(part.path!).existsSync(), isFalse);
    }
  });

  testWidgets('a part from the middle of a file', (tester) async {
    final data = bytes(1000000);
    final part = await (await source(data)).seal(400001, 900000, key);
    final middle = data.sublist(400001, 900000);
    expect(part.sha256, sha256.convert(middle).toString());
    expect(await NativeCrypto.open(envelope: await part.bytes(), key: key), middle);
    await part.dispose();
  });

  testWidgets('wrong keys, changed data and files that got shorter are noticed', (tester) async {
    final data = bytes(2000000);
    final file = await source(data);
    final part = await file.seal(0, data.length, key);
    final envelope = await part.bytes();
    await part.dispose();
    await expectLater(IsolateCryptoWorker.openEnvelope(envelopeBytes: envelope, keyBytes: Uint8List(32)),
        throwsA(isA<SecurityException>()));
    envelope[1500000] ^= 1;
    await expectLater(
        IsolateCryptoWorker.openEnvelope(envelopeBytes: envelope, keyBytes: key), throwsA(isA<SecurityException>()));
    await File(file.path!).writeAsBytes(bytes(1000));
    await expectLater(file.seal(0, data.length, key), throwsA(anything));

    final left = (await getTemporaryDirectory()).listSync().where((f) => f.path.contains('/ubd_'));
    expect(left, isEmpty);
  });

  testWidgets('speed', (tester) async {
    const mb = 20;
    final file = await source(bytes(mb << 20));
    String speed(Stopwatch watch) => '${(mb * 1000 / watch.elapsedMilliseconds).round()} MB/s';

    final native = Stopwatch()..start();
    final part = await file.seal(0, file.length, key);
    native.stop();
    final envelope = await part.bytes();
    await part.dispose();
    final opening = Stopwatch()..start();
    await NativeCrypto.open(envelope: envelope, key: key);
    opening.stop();
    // ignore: avoid_print
    print('SPEED encrypt ${speed(native)}, decrypt ${speed(opening)}');
    expect(native.elapsed, lessThan(const Duration(seconds: 5)));
  });
}
