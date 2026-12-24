import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:flutter_test/flutter_test.dart';
import 'package:unbounddrive/core/security/zero_knowledge_crypto.dart';
import 'package:unbounddrive/core/streaming/media_server.dart';
import 'package:unbounddrive/core/streaming/streamed_file.dart';
import 'fake_vault.dart';

void main() {
  final key = Uint8List.fromList(List.generate(32, (i) => i));
  final otherKey = Uint8List.fromList(List.generate(32, (i) => 99 - i));
  final random = Random(5);
  Uint8List content(int length) => Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
  FakePartReader sealed(Uint8List plain, [Uint8List? withKey]) =>
      FakePartReader(ZeroKnowledgeCrypto.sealEnvelope(payload: plain, key: enc.Key(withKey ?? key)));

  Future<StreamedFile> open(List<FakePartReader> parts, List<int> lengths, {List<Uint8List>? keys}) =>
      StreamedFile.open(partLengths: lengths, openPart: (i) async => parts[i], keys: keys ?? [key]);

  test('any place of a file can be read, also at the borders of blocks and parts', () async {
    for (final sizes in [
      [1],
      [15],
      [16],
      [17],
      [4096, 4096, 100],
    ]) {
      final parts = [for (final size in sizes) content(size)];
      final whole = parts.expand((p) => p).toList();
      final file = await open([for (final p in parts) sealed(p)], sizes);
      expect(file.length, whole.length);
      for (int i = 0; i < 60; i++) {
        final start = random.nextInt(whole.length);
        final end = start + 1 + random.nextInt(min(700, whole.length - start));
        final read = <int>[];
        while (start + read.length < end) {
          read.addAll(await file.read(start + read.length, end - start - read.length));
        }
        expect(read, whole.sublist(start, end), reason: '$start to $end of $sizes');
      }
      await expectLater(file.read(whole.length, 1), throwsRangeError);
    }
  });

  test('the beginning of a large file needs only the beginning', () async {
    final plain = content(3000000);
    final part = sealed(plain);
    final file = await open([part], [plain.length]);
    expect(await file.read(0, 64 * 1024), plain.sublist(0, 64 * 1024));
    expect(part.bytesRead, lessThan(70 * 1024));
    await file.close();
    expect(part.isClosed, isTrue);
  });

  test('of several keys the right one is found', () async {
    final video = Uint8List.fromList([0, 0, 0, 24, ...'ftypisom'.codeUnits, ...content(5000)]);
    final part = sealed(video);
    var file = await open([part], [video.length], keys: [otherKey, key]);
    expect(await file.read(0, 100), video.sublist(0, 100));
    expect(part.bytesRead, lessThan(300), reason: 'the start of a video is enough');

    final unknown = Uint8List.fromList([1, 2, 3, ...content(5000)]);
    file = await open([sealed(unknown)], [unknown.length], keys: [otherKey, key]);
    expect(await file.read(0, 100), unknown.sublist(0, 100));
    await expectLater(open([sealed(unknown)], [unknown.length], keys: [otherKey, Uint8List(32)]), throwsFormatException);
  });

  test('a file only known from the channel gets its real size', () async {
    final plain = content(1000);
    final part = sealed(plain);
    final file = await open([part], [part.length]);
    expect(file.length, 1000);
  });

  test('something else in its place is not opened', () async {
    await expectLater(open([FakePartReader(content(500))], [448]), throwsFormatException);
    await expectLater(open([sealed(content(500))], [900]), throwsFormatException);
  });

  test('a file that was changed in Telegram is noticed once it is there', () async {
    final folder = Directory.systemTemp.createTempSync('stream_test');
    addTearDown(() => folder.deleteSync(recursive: true));
    final plain = content(5000);

    final good = sealed(plain);
    final file = await open([good], [plain.length]);
    bool changed = false;
    file.changed.then((_) => changed = true);
    good.finish('${folder.path}/good');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(changed, isFalse);
    expect(await file.read(10, 10), plain.sublist(10, 20));

    final bad = sealed(plain);
    bad.bytes[2000] ^= 1;
    final other = await open([bad], [plain.length]);
    bad.finish('${folder.path}/bad');
    await other.changed.timeout(const Duration(seconds: 5));
    await expectLater(other.read(0, 10), throwsStateError);
  });

  group('The server for the player', () {
    final data = content(300000);
    late MediaServer server;
    final asked = <int>[];
    final client = HttpClient();

    setUp(() async {
      asked.clear();
      server = await MediaServer.start(
        length: data.length,
        extension: 'mp4',
        mimeType: 'video/mp4',
        read: (start, count, {isCurrent}) async {
          asked.add(start);
          return Uint8List.sublistView(data, start, min(start + min(count, 50000), data.length));
        },
      );
    });
    tearDown(() => server.close());

    Future<(HttpClientResponse, List<int>)> get(Uri uri, [String? range]) async {
      final request = await client.getUrl(uri);
      if (range != null) request.headers.set('range', range);
      final response = await request.close();
      return (response, await response.expand((b) => b).toList());
    }

    test('sends the whole file or the part the player wants', () async {
      final (all, bytes) = await get(server.uri);
      expect((all.statusCode, all.contentLength, all.headers.contentType?.mimeType), (200, 300000, 'video/mp4'));
      expect(bytes, data);

      asked.clear();
      final (part, some) = await get(server.uri, 'bytes=200000-');
      expect((part.statusCode, part.headers.value('content-range')), (206, 'bytes 200000-299999/300000'));
      expect(some, data.sublist(200000));
      expect(asked.first, 200000, reason: 'nothing before it is loaded');

      expect((await get(server.uri, 'bytes=5-9')).$2, data.sublist(5, 10));
      expect((await get(server.uri, 'bytes=-7')).$2, data.sublist(299993));
      expect((await get(server.uri, 'bytes=300000-')).$1.statusCode, 416);
    });

    test('other apps cannot find the file', () async {
      expect(server.uri.host, '127.0.0.1');
      expect(server.uri.pathSegments.first, hasLength(32));
      expect((await get(server.uri.replace(path: '/media.mp4'))).$1.statusCode, 404);
      expect((await get(server.uri.replace(path: '/'))).$1.statusCode, 404);
      expect(asked, isEmpty);
    });

    test('the player hears about a lost connection, and closing while it waits is no error', () async {
      final waiting = Completer<void>();
      final broken = await MediaServer.start(
        length: data.length,
        extension: 'mp4',
        mimeType: 'video/mp4',
        read: (start, count, {isCurrent}) async {
          if (start == 0) return Uint8List(count);
          if (start < 200000) throw TimeoutException('lost');
          await waiting.future;
          throw StateError('closed');
        },
      );
      await expectLater(get(broken.uri).timeout(const Duration(seconds: 5)), throwsA(isA<HttpException>()));
      final open = get(broken.uri, 'bytes=250000-').then((_) => 'done', onError: (_) => 'ended');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await broken.close();
      waiting.complete();
      expect(await open, 'ended');
      await Future<void>.delayed(const Duration(milliseconds: 100)); // an uncaught error would fail the test
    });

    test('after a jump the old connection no longer steers the download', () async {
      final waiting = Completer<void>();
      final steering = <int, bool Function()>{};
      final slow = await MediaServer.start(
        length: data.length,
        extension: 'mp4',
        mimeType: 'video/mp4',
        read: (start, count, {isCurrent}) async {
          steering[start] = isCurrent!;
          await waiting.future;
          return Uint8List(count);
        },
      );
      addTearDown(slow.close);
      final first = get(slow.uri);
      while (!steering.containsKey(0)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(steering[0]!(), isTrue);
      final second = get(slow.uri, 'bytes=250000-');
      while (!steering.containsKey(250000)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(steering[0]!(), isFalse);
      expect(steering[250000]!(), isTrue);
      waiting.complete();
      await Future.wait([first, second]);
    });
  });
}
