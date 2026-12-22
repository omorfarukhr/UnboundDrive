import 'dart:io';
import 'dart:typed_data';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'device_media.dart';
import 'file_saver.dart' show SavedFile;

Future<SavedFile> saveFile(String name, Stream<Uint8List> parts) async {
  final folder = await Directory("${(await getTemporaryDirectory()).path}/saving").create(recursive: true);
  final temporary = File("${folder.path}/${DateTime.now().microsecondsSinceEpoch}");
  try {
    final sink = temporary.openWrite();
    try {
      await sink.addStream(parts);
    } finally {
      await sink.close();
    }

    if (DeviceMedia.isSupported) {
      const media = DeviceMedia();
      if ((await media.conditions()).sdk < 29 && !await Permission.storage.request().isGranted) {
        throw Exception("Please allow storage access to save files.");
      }
      final location = await media.saveToDownloads(temporary.path, name);
      return SavedFile(
        place: "Downloads",
        open: () async {
          if (location.startsWith("content:")) return media.open(location, name);
          return (await OpenFilex.open(location)).type == ResultType.done;
        },
      );
    }

    Directory? downloads;
    try {
      downloads = await getDownloadsDirectory();
    } on UnsupportedError {
      // Not every system has one
    }
    downloads ??= await getApplicationDocumentsDirectory();
    final target = await _unusedName(downloads.path, name);
    await temporary.copy(target.path);
    return SavedFile(
      place: downloads.path,
      open: () async => (await OpenFilex.open(target.path)).type == ResultType.done,
    );
  } finally {
    // The decrypted copy must not stay behind
    if (await temporary.exists()) await temporary.delete();
  }
}

Future<File> _unusedName(String folder, String name) async {
  final dot = name.lastIndexOf('.');
  final base = dot > 0 ? name.substring(0, dot) : name;
  final extension = dot > 0 ? name.substring(dot) : '';
  var file = File("$folder/$name");
  for (int i = 1; await file.exists(); i++) {
    file = File("$folder/$base ($i)$extension");
  }
  return file;
}
