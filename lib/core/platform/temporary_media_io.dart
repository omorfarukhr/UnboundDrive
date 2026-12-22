import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';
import 'temporary_media.dart';

class _TemporaryFile implements TemporaryMedia {
  final File _file;
  _TemporaryFile(this._file);

  @override
  Uri get uri => _file.uri;

  @override
  String get path => _file.path;

  @override
  Future<void> dispose() async {
    try {
      await _file.delete();
    } catch (_) {}
  }
}

bool _cleaned = false;

Future<TemporaryMedia> createTemporaryMedia(Uint8List bytes, String extension, String mimeType) async {
  final cache = await getTemporaryDirectory();
  final folder = Directory("${cache.path}/preview");
  if (!_cleaned) {
    _cleaned = true;
    // Left over if the app was killed during a preview, or by older versions
    if (await folder.exists()) await folder.delete(recursive: true);
    await for (final entry in cache.list()) {
      if (entry is File && entry.uri.pathSegments.last.startsWith("unbound_preview_")) await entry.delete();
    }
  }
  await folder.create(recursive: true);
  final file = File("${folder.path}/${DateTime.now().microsecondsSinceEpoch}.$extension");
  await file.writeAsBytes(bytes, flush: true);
  return _TemporaryFile(file);
}
