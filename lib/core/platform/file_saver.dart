import 'dart:typed_data';
import 'file_saver_io.dart' if (dart.library.html) 'file_saver_web.dart' as impl;

class SavedFile {
  /// Where it went, for people.
  final String place;

  /// Opens it in another app. Null where that is not possible.
  final Future<bool> Function()? open;

  const SavedFile({required this.place, this.open});
}

/// Saves [parts] as a file the user can find: in Downloads on a phone, as a
/// normal download in a browser.
Future<SavedFile> saveFile(String name, Stream<Uint8List> parts) => impl.saveFile(safeFileName(name), parts);

/// File names come from Telegram and could contain anything, even "../".
String safeFileName(String name) {
  final safe = name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').replaceAll(RegExp(r'^\.+'), '').trim();
  return safe.isEmpty ? 'file' : safe;
}
