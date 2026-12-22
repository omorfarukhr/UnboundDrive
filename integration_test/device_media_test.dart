// Runs on an Android device or emulator:
//   flutter test integration_test/device_media_test.dart
//
// The camera test needs cam_test.jpg and cam_test.mp4 in DCIM/Camera,
// other_test.jpg in Pictures and access to photos. It is skipped otherwise.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:unbounddrive/core/platform/device_media.dart';
import 'package:unbounddrive/core/platform/file_saver_io.dart' as saver;
import 'package:unbounddrive/core/utils/thumbnail/thumbnail_helper.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/audio_player.dart';
import 'package:unbounddrive/features/drive/presentation/widgets/pdf_view.dart';

Uint8List pdf(int pages) {
  final out = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  void object(String body) {
    offsets.add(out.length);
    out.write('${offsets.length} 0 obj\n$body\nendobj\n');
  }

  object('<< /Type /Catalog /Pages 2 0 R >>');
  object('<< /Type /Pages /Count $pages /Kids [${[for (int i = 0; i < pages; i++) '${3 + 2 * i} 0 R'].join(' ')}] >>');
  for (int i = 0; i < pages; i++) {
    const drawing = '1 0 0 rg 20 20 100 100 re f';
    object('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 300] /Contents ${4 + 2 * i} 0 R >>');
    object('<< /Length ${drawing.length} >>\nstream\n$drawing\nendstream');
  }
  final xref = out.length;
  out.write('xref\n0 ${offsets.length + 1}\n0000000000 65535 f \n');
  for (final o in offsets) {
    out.write('${o.toString().padLeft(10, '0')} 00000 n \n');
  }
  out.write('trailer << /Size ${offsets.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF');
  return ascii.encode(out.toString());
}

Uint8List tone(int seconds) {
  const rate = 8000;
  final samples = Int16List.fromList([for (int i = 0; i < rate * seconds; i++) (sin(i / 5) * 8000).round()]);
  final header = ByteData(44);
  void text(int at, String s) => ascii.encode(s).asMap().forEach((i, c) => header.setUint8(at + i, c));
  text(0, 'RIFF');
  header.setUint32(4, 36 + samples.lengthInBytes, Endian.little);
  text(8, 'WAVEfmt ');
  header
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little);
  text(36, 'data');
  header.setUint32(40, samples.lengthInBytes, Endian.little);
  return Uint8List.fromList([...header.buffer.asUint8List(), ...samples.buffer.asUint8List()]);
}

Future<ui.Image> decode(Uint8List bytes) async =>
    (await (await ui.instantiateImageCodec(bytes)).getNextFrame()).image;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const media = DeviceMedia();

  Future<void> pumpUntil(WidgetTester tester, Finder finder) async {
    for (int i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(finder, findsWidgets);
  }

  testWidgets('files are saved in Downloads and nothing stays behind', (tester) async {
    final cache = await getTemporaryDirectory();
    final source = File('${cache.path}/source')..writeAsStringSync('ছবি');
    final uris = [for (int i = 0; i < 2; i++) await media.saveToDownloads(source.path, 'ubd test.txt')];
    expect(uris.toSet().length, 2, reason: 'the first file is not overwritten');
    await media.copyMedia(uris.first, '${cache.path}/copy');
    expect(File('${cache.path}/copy').readAsStringSync(), 'ছবি');

    final saved = await saver.saveFile('ubd parts.bin', Stream.fromIterable([Uint8List(1000), Uint8List(24)]));
    expect(saved.place, 'Downloads');
    expect(Directory('${cache.path}/saving').listSync(), isEmpty);
    await expectLater(media.saveToDownloads('${cache.path}/missing', 'x.txt'), throwsException);
  });

  testWidgets('PDF pages are drawn', (tester) async {
    final file = File('${(await getTemporaryDirectory()).path}/t.pdf')..writeAsBytesSync(pdf(3));
    expect(await media.pdfPageCount(file.path), 3);
    final page = await decode(await media.pdfPage(file.path, 2, width: 400));
    expect((page.width, page.height), (400, 600));
    final pixels = (await page.toByteData())!;
    int red(int x, int y) => pixels.getUint8((y * page.width + x) * 4);
    int green(int x, int y) => pixels.getUint8((y * page.width + x) * 4 + 1);
    expect((red(100, 500) > 200, green(100, 500) < 60), (true, true), reason: 'the red square');
    expect((red(350, 50) > 240, green(350, 50) > 240), (true, true), reason: 'white paper');

    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PdfView(bytes: pdf(2)))));
    await pumpUntil(tester, find.byType(Image));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PdfView(bytes: Uint8List(10)))));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PdfView(key: UniqueKey(), bytes: Uint8List(10)))));
    await pumpUntil(tester, find.textContaining('cannot be shown'));
  });

  testWidgets('audio really plays', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AudioPlayer(bytes: tone(4), name: 'tone', extension: 'wav')),
    ));
    await pumpUntil(tester, find.byType(Slider));
    double position() => tester.widget<Slider>(find.byType(Slider)).value;
    expect(tester.widget<Slider>(find.byType(Slider)).max, closeTo(4000, 100));
    for (int i = 0; i < 30 && position() < 500; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(position(), greaterThanOrEqualTo(500));
    await tester.tap(find.byTooltip('Pause'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byTooltip('Play'), findsOneWidget);
  });

  testWidgets('camera pictures are found, others are not', (tester) async {
    for (int i = 0; i < 40 && !await Permission.photos.isGranted; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    final found = await media.newMedia(since: 0, images: true, videos: true);
    final names = found.map((m) => m.name).toList();
    if (!names.contains('cam_test.jpg')) {
      markTestSkipped('no test pictures on this device');
      return;
    }
    expect(names, isNot(contains('other_test.jpg')));
    final onlyPictures = await media.newMedia(since: 0, images: true, videos: false);
    expect(onlyPictures.map((m) => m.name), isNot(contains('cam_test.mp4')));
    final newest = found.map((m) => m.added).reduce(max);
    expect(await media.newMedia(since: newest, images: true, videos: true), isEmpty);

    final cache = await getTemporaryDirectory();
    for (final item in found.where((m) => m.name.startsWith('cam_test'))) {
      final copy = File('${cache.path}/${item.name}');
      await media.copyMedia(item.uri, copy.path);
      expect(copy.lengthSync(), item.size);
      if (item.name.endsWith('mp4')) {
        final frame = await ThumbnailHelper.generateVideoThumbnail(Uint8List(0), 'mp4', filePath: copy.path);
        expect((await decode(frame!)).width, 320);
      }
    }
    expect((await media.conditions()).sdk, greaterThan(23));
  });
}
